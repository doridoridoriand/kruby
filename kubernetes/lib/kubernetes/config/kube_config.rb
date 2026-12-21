# Copyright 2017 The Kubernetes Authors.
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
require 'yaml'
require 'tempfile'
require 'uri'

require 'kubernetes/api_client'
require 'kubernetes/configuration'
require 'kubernetes/config/error'
require 'kubernetes/config/exec_credential'
require 'kubernetes/utils'

module Kubernetes
  # rubocop:disable ClassLength
  # The KubeConfig class represents configuration based on a YAML
  # representation.
  class KubeConfig
    KUBE_CONFIG_DEFAULT_LOCATION = File.expand_path('~/.kube/config')
    AUTH_KEY = 'authorization'.freeze
    BEARER_TOKEN_KEY = 'BearerToken'.freeze

    class << self
      def list_context_names(config_file = KUBE_CONFIG_DEFAULT_LOCATION)
        config = new(config_file)
        config.list_context_names
      end
    end

    attr_accessor :path
    attr_writer :config

    def initialize(path = nil, config_hash = nil)
      @path = path
      @config = config_hash
    end

    def base_path
      File.dirname(path)
    end

    def resolve_path(file_path)
      return file_path unless file_path
      file_path = file_path.to_s
      return file_path if file_path.start_with?('/')
      File.expand_path(file_path, File.expand_path(base_path))
    end

    def config
      @config ||= File.open(path) do |io|
        ::YAML.safe_load(io.read)
      end
    end

    def configure(configuration, context_name = nil, allow_exec: false)
      context = context_name ? find_context(context_name) : current_context
      return unless context

      user = context['user'] || {}
      cluster = context['cluster'] || {}

      # Check permission before reading plugin-specific cluster data or
      # replacing credentials on a configuration that may already be in use.
      if user['exec']
        provider = ExecCredential.new(resolved_exec_command(user['exec']), allow_exec: allow_exec) do
          exec_cluster_info(cluster, user)
        end
      end

      configuration.tap do |c|
        # Credentials are scoped to the configuration instance: switching
        # contexts or auth styles must not leave a stale provider attached,
        # and a reused configuration must not carry the previous context's
        # bearer header to the newly selected server.
        c.exec_credential = nil
        c.in_cluster_credential = nil
        c.api_key.delete('authorization')
        c.api_key.delete('BearerToken')
        c.api_key_prefix.delete('BearerToken')

        # Apply static TLS settings before installing any exec certificates.
        init_server(cluster, user, c)
        if provider
          provider.configure(c)
        elsif (header_value = user[AUTH_KEY])
          c.install_bearer_header!(header_value)
        end
      end
    end

    private

    # Relative exec plugin paths are resolved against the kubeconfig
    # directory, matching kubectl; bare command names stay on PATH.
    def resolved_exec_command(spec)
      spec = spec.dup
      command = spec['command']
      if @path && command && command.include?(File::SEPARATOR) && !command.start_with?(File::SEPARATOR)
        spec['command'] = File.expand_path(command, File.expand_path(base_path))
      end
      spec
    end

    # Cluster information for KUBERNETES_EXEC_INFO, only provided when the
    # kubeconfig exec spec opts in via provideClusterInfo. Field names follow
    # the clientauthentication API (hyphenated, as serialized by client-go's
    # ExecCredentialSpec; see kubernetes.io/docs/reference/config-api/
    # client-authentication.v1).
    def exec_cluster_info(cluster, user)
      return nil unless user.dig('exec', 'provideClusterInfo')

      cluster_info = {
        'server' => cluster['server'],
        'insecure-skip-tls-verify' => cluster['insecure-skip-tls-verify'] ? true : false
      }
      cluster_info['tls-server-name'] = cluster['tls-server-name'] if cluster['tls-server-name']
      cluster_info['proxy-url'] = cluster['proxy-url'] if cluster['proxy-url']
      if cluster['certificate-authority']
        cluster_info['certificate-authority-data'] = Base64.strict_encode64(File.read(cluster['certificate-authority']))
      end
      extension = cluster['extensions']&.find { |entry| entry['name'] == 'client.authentication.k8s.io/exec' }
      cluster_info['config'] = extension['extension'] if extension
      cluster_info
    end
  public

    def init_server(cluster, user, config)
      return unless (server = cluster['server'])

      server = URI.parse(server)
      config.scheme = server.scheme
      host = "#{server.host}:#{server.port}"
      host = "#{server.userinfo}@#{host}" if server.userinfo
      config.host = host
      config.base_path = server.path

      return unless server.scheme == 'https'

      setup_ssl(cluster, user, config)
    end

    def setup_ssl(cluster, user, config)
      # rubocop:disable DoubleNegation
      config.verify_ssl = !!cluster['verify_ssl']
      config.verify_ssl_host = !!cluster['verify_ssl']
      # rubocop:enable DoubleNegation

      config.ssl_ca_cert = cluster['certificate-authority']
      config.cert_file = user['client-certificate']
      config.key_file = user['client-key']
    end

    def find_cluster(name)
      find_by_name(config['clusters'], 'cluster', name).tap do |cluster|
        Kubernetes.create_temp_file_and_set(cluster, 'certificate-authority')
        cluster['certificate-authority'] = resolve_path(cluster['certificate-authority'])
        cluster['verify_ssl'] = !cluster['insecure-skip-tls-verify']
      end
    end

    def find_user(name)
      find_by_name(config['users'], 'user', name).tap do |user|
        next unless user

        Kubernetes.create_temp_file_and_set(user, 'client-certificate')
        Kubernetes.create_temp_file_and_set(user, 'client-key')
        user['client-certificate'] = resolve_path(user['client-certificate'])
        user['client-key'] = resolve_path(user['client-key'])
        # exec credentials take precedence; static token files and basic
        # credentials are prepared only when no exec plugin is configured,
        # so an unreadable tokenFile cannot break an exec-only user.
        next if user['exec']

        load_token_file(user)
        setup_auth(user)
      end
    end

    def load_token_file(user)
      # If tokenFile is specified, then set token
      return unless !user['token'] && user['tokenFile']

      user['tokenFile'] = resolve_path(user['tokenFile'])
      File.open(user['tokenFile']) do |io|
        user['token'] = io.read.chomp
      end
    end

    # rubocop:disable AbcSize
    def setup_auth(user)
      # Convert token field to http header
      if user['token']
        user['authorization'] = "Bearer #{user['token']}"
      elsif user['username'] && user['password']
        user_pass = "#{user['username']}:#{user['password']}"
        user['authorization'] = "Basic #{Base64.strict_encode64(user_pass)}"
      elsif user['auth-provider'] && user['auth-provider']['name'] == 'azure'
        token = user['auth-provider']['config']['access-token']
        user['authorization'] = "Bearer #{token}"
      end
    end
    # rubocop:enable AbcSize

    def list_context_names
      config['contexts'].map { |e| e['name'] }
    end

    def find_context(name)
      find_by_name(config['contexts'], 'context', name).tap do |context|
        if context['cluster']
          context['cluster'] = find_cluster(context['cluster'])
        end
        if context['user'] && !context['user'].empty?
          context['user'] = find_user(context['user'])
        end
      end
    end

    def current_context
      return unless config

      find_context(config['current-context'])
    end

    protected

    def find_by_name(list, key, name)
      obj = list.find { |item| item['name'] == name }
      raise ConfigError, "#{key}: #{name} not found" unless obj

      obj[key].dup if obj[key]
    end
  end
  # rubocop:enable ClassLength
end
