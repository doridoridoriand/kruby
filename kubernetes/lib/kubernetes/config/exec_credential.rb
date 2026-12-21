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

require 'base64'
require 'json'
require 'open3'
require 'thread'
require 'time'
require 'tmpdir'

require 'kubernetes/config/error'

module Kubernetes
  # Executes the kubeconfig `exec` credential plugin and exposes its
  # ExecCredential status (bearer token or client certificate pair).
  #
  # The plugin binary comes from the kubeconfig, which is user-controlled the
  # same way kubectl treats it. The first execution is announced through the
  # configuration logger so embedding processes can observe it, and
  # `interactiveMode: Always` is rejected because this client cannot provide
  # a TTY.
  #
  # The provider only manages credentials it installed itself: when a refresh
  # stops returning a token (or a certificate pair), previously installed
  # credentials are removed, while static kubeconfig credentials configured
  # next to the plugin are preserved. Executed PEM material is retired when a
  # newer pair replaces it.
  class ExecCredential
    SUPPORTED_API_VERSIONS = %w[
      client.authentication.k8s.io/v1
      client.authentication.k8s.io/v1beta1
    ].freeze
    TOKEN_REFRESH_LEEWAY_SECONDS = 10
    STDERR_PREVIEW_LIMIT = 500
    CERT_DIR_PREFIX = 'kruby-exec-cred'

    attr_reader :spec

    def initialize(spec, env = ENV, cluster_info = nil)
      @spec = spec || {}
      @env = env
      @cluster_info = cluster_info
      @configuration = nil
      @mutex = Mutex.new
      @status = nil
      @expires_at = nil
      @installed_token = false
      @installed_cert_paths = nil
      @cert_dir = nil
    end

    # Runs the plugin (or returns the cached credential) and applies it to the
    # attached configuration when the cached credential is missing or expired.
    def configure(configuration)
      @configuration = configuration
      configuration.exec_credential = self
      credential
      configuration
    end

    # Current ExecCredential status hash; re-runs the plugin and applies the
    # refreshed credential when the cache is missing or expired.
    def credential
      @mutex.synchronize do
        apply_to_configuration(evaluate) if expired?
        @status
      end
    end

    # Re-runs the plugin and updates the configuration when the cached
    # credential is expired. Called before every request via
    # ApiClient#build_request, independent of the request's auth settings.
    def refresh_if_needed!
      @mutex.synchronize do
        return unless expired?

        apply_to_configuration(evaluate)
      end
    end

    # Drops the cached credential when the API server reports 401 so the next
    # request re-executes the plugin (mirrors client-go's exec provider).
    def handle_unauthorized
      @mutex.synchronize do
        @status = nil
        @expires_at = nil
      end
    end

    def expired?
      return true if @status.nil?

      @expires_at && @expires_at <= Time.now + TOKEN_REFRESH_LEEWAY_SECONDS
    end

    private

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

      @expires_at = parse_expiration(status['expirationTimestamp'])
      @status = status
    rescue JSON::ParserError => e
      raise ConfigError, "exec: credential plugin returned invalid JSON: #{e.message}"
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
      return unless configuration

      token = status['token']
      if token && !token.empty?
        configuration.install_bearer_header!("Bearer #{token}")
        @installed_token = true
      elsif @installed_token
        configuration.api_key.delete('BearerToken')
        configuration.api_key.delete('authorization')
        @installed_token = false
      end

      cert = status['clientCertificateData']
      key = status['clientKeyData']
      if cert && !cert.empty? && key && !key.empty?
        install_certificate_pair(cert, key)
      elsif @installed_cert_paths
        configuration.cert_file = nil
        configuration.key_file = nil
        @installed_cert_paths = nil
      end
    end

    # Installs the pair at stable paths inside a provider-private temp dir and
    # refreshes them in place (write to a unique temp name + atomic rename).
    # Requests already built with these paths keep valid files no matter when
    # they run — ApiClient#build_request only captures the paths — and no
    # credential material accumulates across refreshes. Superseded content
    # stays on disk until the process exits, inside a 0700 directory.
    def install_certificate_pair(cert, key)
      ensure_cert_dir
      cert_path = File.join(@cert_dir, 'client.crt')
      key_path = File.join(@cert_dir, 'client.key')
      atomic_write(cert_path, cert)
      atomic_write(key_path, key)
      @configuration.cert_file = cert_path
      @configuration.key_file = key_path
      @installed_cert_paths = [cert_path, key_path]
    end

    def ensure_cert_dir
      @cert_dir ||= Dir.mktmpdir(CERT_DIR_PREFIX)
      File.chmod(0o700, @cert_dir)
    end

    def atomic_write(path, content)
      temp = File.join(@cert_dir, ".#{File.basename(path)}.#{Process.pid}.#{Thread.current.object_id}")
      File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(content) }
      File.rename(temp, path)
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
