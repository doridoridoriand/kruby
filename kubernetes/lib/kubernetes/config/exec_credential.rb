# Copyright 2026 The Kubernetes Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require 'json'
require 'open3'
require 'tempfile'
require 'thread'
require 'time'

require 'kubernetes/config/error'

module Kubernetes
  # Executes the kubeconfig `exec` credential plugin and exposes its
  # ExecCredential status (bearer token or client certificate pair).
  #
  # Only the caller can authorize the command and its subsequent refreshes.
  # The kubeconfig controls the executable, arguments and environment.
  #
  # The provider only manages credentials it installed itself: when a refresh
  # stops returning a token (or a certificate pair), previously installed
  # credentials are removed, while static kubeconfig credentials configured
  # next to the plugin are preserved. Each request holds its original PEM
  # files until it completes, even if the plugin refreshes in the meantime.
  class ExecCredential
    SUPPORTED_API_VERSIONS = %w[
      client.authentication.k8s.io/v1
      client.authentication.k8s.io/v1beta1
    ].freeze
    TOKEN_REFRESH_LEEWAY_SECONDS = 10
    STDERR_PREVIEW_LIMIT = 500

    # The provider and each outstanding request own one reference. All
    # changes to the count run under the provider mutex. Tempfile also unlinks
    # files on GC or normal exit if a request or provider is abandoned.
    class CertificatePair
      attr_reader :cert, :key

      def initialize(cert, key)
        @pid = Process.pid
        @references = 1
        @cert = Tempfile.new(['kruby-exec-cred', '.crt'])
        @key = Tempfile.new(['kruby-exec-cred', '.key'])
        @cert.write(cert)
        @key.write(key)
        @cert.close
        @key.close
      rescue StandardError
        @cert&.close!
        @key&.close!
        raise
      end

      def retain
        @references += 1
      end

      def release
        @references -= 1
        return unless @references.zero? && Process.pid == @pid

        @cert.unlink
        @key.unlink
      end
    end
    private_constant :CertificatePair

    attr_reader :spec

    def initialize(spec, env = ENV, cluster_info = nil, allow_exec: false)
      unless allow_exec.equal?(true)
        raise ConfigError, 'exec credential plugins are disabled by default. Pass allow_exec: true only for a trusted kubeconfig.'
      end

      @spec = spec || {}
      @env = env
      @cluster_info = block_given? ? yield : cluster_info
      @configuration = nil
      @mutex = Mutex.new
      @status = nil
      @expires_at = nil
      @installed_token = false
      @certificate_pair = nil
    end

    # Runs the plugin (or returns the cached credential) and applies it to the
    # attached configuration when the cached credential is missing or expired.
    def configure(configuration)
      @mutex.synchronize do
        # A provider manages the token and PEM files of a single configuration.
        # Check ownership before the setter can detach another provider.
        if @configuration && !@configuration.equal?(configuration)
          raise ConfigError, 'exec: credential provider is already attached to another configuration'
        end

        configuration.exec_credential = self
        @configuration = configuration
        expired? ? refresh : apply_to_configuration(@status)
      end
      configuration
    end

    # A configuration may be reused for a different cluster or auth method.
    def detach
      @mutex.synchronize do
        apply_to_configuration({}) if @configuration
        @configuration = nil
        clear_cache
      end
    end

    # Current ExecCredential status hash; re-runs the plugin and applies the
    # refreshed credential when the cache is missing or expired.
    def credential
      @mutex.synchronize do
        refresh if expired?
        @status
      end
    end

    def refresh_if_needed!
      @mutex.synchronize { refresh if expired? }
    end

    # Snapshot the header and both paths while refresh is excluded. Only
    # request construction runs under the lock, never the network operation.
    def with_request_credentials
      @mutex.synchronize do
        refresh if expired?
        request = yield
        track_request(request, @status, @certificate_pair)
        request
      end
    end

    # Drops the cached credential when the API server reports 401 so the next
    # request re-executes the plugin (mirrors client-go's exec provider).
    def handle_unauthorized
      @mutex.synchronize { clear_cache }
    end

    def expired?
      return true if @status.nil?

      @expires_at && @expires_at <= Time.now + TOKEN_REFRESH_LEEWAY_SECONDS
    end

    private

    # This callback also runs for watches and requests queued directly with
    # Typhoeus. A delayed 401 must not invalidate a newer plugin result.
    def track_request(request, status, pair)
      pair&.retain
      complete = proc do |response|
        @mutex.synchronize do
          # Typhoeus keeps the request on the response. Drop our callback so
          # a saved response cannot retain the provider and its credentials.
          next unless request.on_complete.delete(complete)

          pair&.release
          clear_cache if response.code.to_i == 401 && @status.equal?(status)
        end
      end
      request.on_complete(&complete)
    end

    def clear_cache
      @status = nil
      @expires_at = nil
    end

    def refresh
      status = evaluate
      expires_at = parse_expiration(status['expirationTimestamp'])
      apply_to_configuration(status) if @configuration
      @expires_at = expires_at
      @status = status
    end

    def evaluate
      validate_spec!

      plugin = @spec['command']
      announce(plugin)

      stdout, stderr, process_status = run_plugin(plugin)
      unless process_status.success?
        raise ConfigError, failure_message(
          "exec: credential plugin #{plugin.inspect} exited with status #{process_status.exitstatus}", stderr
        )
      end

      parse_output(stdout)
    rescue Errno::ENOENT
      raise ConfigError, failure_message("exec: credential plugin #{plugin.inspect} not found", nil)
    rescue SystemCallError => e
      raise ConfigError, failure_message(
        "exec: credential plugin #{plugin.inspect} could not be launched (#{e.class.name.split('::').last}: #{e.message})", nil
      )
    end

    def validate_spec!
      api_version = @spec['apiVersion']
      unless SUPPORTED_API_VERSIONS.include?(api_version)
        raise ConfigError,
              "exec: unsupported apiVersion #{api_version.inspect}; expected one of #{SUPPORTED_API_VERSIONS.join(', ')}"
      end

      if @spec['interactiveMode'] == 'Always'
        raise ConfigError,
              "exec: interactiveMode 'Always' is not supported; this client cannot allocate a TTY (use 'Never' or 'IfAvailable')"
      end

      return unless @spec['command'].nil? || @spec['command'].empty?

      raise ConfigError, 'exec: command is required'
    end

    def announce(plugin)
      logger = @configuration&.logger
      return unless logger

      logger.info("Executing Kubernetes exec credential plugin: #{plugin}")
    end

    def run_plugin(plugin)
      env = @env.to_h.merge(plugin_env)
      env['KUBERNETES_EXEC_INFO'] = JSON.generate(exec_info)
      args = Array(@spec['args'])
      # Array form: the plugin path is never shell-interpreted, so paths with
      # spaces or shell metacharacters keep their literal meaning.
      Open3.capture3(env, [plugin, plugin], *args)
    end

    # Mirrors client-go's ExecCredential request object passed through the
    # KUBERNETES_EXEC_INFO environment variable.
    def exec_info
      spec_info = { 'interactive' => false }
      spec_info['cluster'] = @cluster_info if @cluster_info
      {
        'apiVersion' => @spec['apiVersion'],
        'kind' => 'ExecCredential',
        'spec' => spec_info
      }
    end

    def plugin_env
      spec_env = @spec['env']
      return {} unless spec_env.is_a?(Array)

      spec_env.each_with_object({}) do |entry, env|
        next unless entry.is_a?(Hash) && entry['name']

        env[entry['name']] = entry['value'].to_s
      end
    end

    def parse_output(output)
      payload = JSON.parse(output)
      status = payload.is_a?(Hash) ? payload['status'] : nil
      status = {} unless status.is_a?(Hash)

      token = status['token']
      cert = status['clientCertificateData']
      key = status['clientKeyData']
      if token.to_s.empty? && (cert.to_s.empty? || key.to_s.empty?)
        raise ConfigError, 'exec: credential plugin returned no token and no client certificate pair'
      end

      status
    rescue JSON::ParserError
      # The parser exception can contain credentials from the rejected input.
      raise ConfigError, 'exec: credential plugin returned invalid JSON', cause: nil
    end

    def parse_expiration(value)
      return nil if value.nil? || value.empty?

      Time.parse(value)
    rescue ArgumentError
      nil
    end

    # Applies the plugin result to the configuration. Only credentials this
    # provider installed are cleared when absent from a newer result, so
    # static kubeconfig credentials stay intact.
    def apply_to_configuration(status)
      configuration = @configuration
      cert = status['clientCertificateData']
      key = status['clientKeyData']
      if cert && !cert.empty? && key && !key.empty?
        replace_certificate_pair(CertificatePair.new(cert, key))
      elsif @certificate_pair
        replace_certificate_pair(nil)
      end

      token = status['token']
      if token && !token.empty?
        configuration.install_bearer_header!("Bearer #{token}")
        @installed_token = true
      elsif @installed_token
        configuration.api_key.delete('BearerToken')
        configuration.api_key.delete('authorization')
        @installed_token = false
      end
    end

    def replace_certificate_pair(pair)
      previous = @certificate_pair
      @certificate_pair = pair
      @configuration.cert_file = pair&.cert&.path
      @configuration.key_file = pair&.key&.path
      previous&.release
    end

    def failure_message(prefix, stderr)
      message = prefix
      hint = @spec['installHint']
      message += "; installHint: #{hint}" if hint && !hint.empty?
      return message if stderr.nil?

      preview = stderr.strip[0, STDERR_PREVIEW_LIMIT]
      message += "; stderr: #{preview}" unless preview.empty?
      message
    end
  end
end
