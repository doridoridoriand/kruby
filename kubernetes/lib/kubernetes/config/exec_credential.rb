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
require 'tempfile'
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
  class ExecCredential
    SUPPORTED_API_VERSIONS = %w[
      client.authentication.k8s.io/v1
      client.authentication.k8s.io/v1beta1
    ].freeze
    TOKEN_REFRESH_LEEWAY_SECONDS = 10
    STDERR_PREVIEW_LIMIT = 500

    attr_reader :spec

    def initialize(spec, env = ENV)
      @spec = spec || {}
      @env = env
      @configuration = nil
      @mutex = Mutex.new
      @status = nil
      @expires_at = nil
    end

    # Runs the plugin (or returns the cached credential) and applies it to the
    # given Kubernetes::Configuration.
    def configure(configuration)
      @configuration = configuration
      @configuration.exec_credential = self
      apply_to_configuration(credential)
      self.class.install_refresh_hook!
      configuration
    end

    # Current ExecCredential status hash; re-runs the plugin when the cached
    # credential is missing or expired.
    def credential
      @mutex.synchronize do
        evaluate if expired?
        @status
      end
    end

    # Re-runs the plugin and updates the configuration when the cached
    # credential is expired. Called before every request through
    # Configuration#api_key_with_prefix.
    def refresh_if_needed!
      @mutex.synchronize do
        return unless expired?

        apply_to_configuration(evaluate)
      end
    end

    def expired?
      return true if @status.nil?

      @expires_at && @expires_at <= Time.now + TOKEN_REFRESH_LEEWAY_SECONDS
    end

    class << self
      # Prepends a single refresh hook onto Kubernetes::Configuration so any
      # configuration carrying an exec credential provider refreshes its
      # token before building requests.
      def install_refresh_hook!
        @refresh_hook_mutex ||= Mutex.new
        @refresh_hook_mutex.synchronize do
          return if @refresh_hook_installed

          Kubernetes::Configuration.prepend(REFRESH_HOOK)
          @refresh_hook_installed = true
        end
      end
    end

    REFRESH_HOOK = Module.new do
      def api_key_with_prefix(identifier, param_alias = nil)
        instance_variable_get(:@exec_credential)&.refresh_if_needed!
        super identifier, param_alias
      end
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
      args = Array(@spec['args'])
      Open3.capture3(env, plugin, *args)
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

    def apply_to_configuration(status)
      configuration = @configuration
      return unless configuration

      token = status['token']
      if token && !token.empty?
        header_value = "Bearer #{token}"
        configuration.api_key['BearerToken'] = header_value
        configuration.api_key['authorization'] = header_value
      end

      cert = status['clientCertificateData']
      key = status['clientKeyData']
      if cert && !cert.empty? && key && !key.empty?
        configuration.cert_file = write_pem_temp_file(cert, 'exec-cert')
        configuration.key_file = write_pem_temp_file(key, 'exec-key')
      else
        configuration.cert_file = nil
        configuration.key_file = nil
      end
    end

    def write_pem_temp_file(content, prefix)
      tempfile = Tempfile.create("#{prefix}-#{Process.pid}", @configuration.temp_folder_path || Dir.tmpdir)
      tempfile.write(content)
      tempfile.close
      tempfile.path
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
