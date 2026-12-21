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
#

require 'kubernetes/configuration'
require 'kubernetes/config/error'

module Kubernetes
  # The InClusterConfig class represents configuration for authn/authz in a
  # Kubernetes cluster.
  class InClusterConfig
    # rubocop:disable Metrics/LineLength
    SERVICE_HOST_ENV_NAME = 'KUBERNETES_SERVICE_HOST'.freeze
    SERVICE_PORT_ENV_NAME = 'KUBERNETES_SERVICE_PORT'.freeze
    SERVICE_TOKEN_FILENAME = '/var/run/secrets/kubernetes.io/serviceaccount/token'.freeze
    SERVICE_CA_CERT_FILENAME = '/var/run/secrets/kubernetes.io/serviceaccount/ca.crt'.freeze
    TOKEN_REFRESH_PERIOD = 60 # 1 minute
    # rubocop:enable Metrics/LineLength

    attr_accessor :host
    attr_accessor :port
    attr_accessor :token
    attr_accessor :token_expires_at

    def validate
      unless (self.host = env[SERVICE_HOST_ENV_NAME]) &&
             (self.port = env[SERVICE_PORT_ENV_NAME])
        raise ConfigError, 'Service host/port is not set'
      end

      # rubocop:disable Metrics/LineLength
      raise ConfigError, 'Service token file does not exists' unless File.file?(token_file)
      raise ConfigError, 'Service token file does not exists' unless File.file?(ca_cert)
      # rubocop:enable Metrics/LineLength
    end

    def self.in_cluster?
      File.exist?(SERVICE_TOKEN_FILENAME) &&
        File.exist?(SERVICE_CA_CERT_FILENAME)
    end

    def env
      @env ||= ENV
      @env
    end

    def ca_cert
      @ca_cert ||= SERVICE_CA_CERT_FILENAME
      @ca_cert
    end

    def token_file
      @token_file ||= SERVICE_TOKEN_FILENAME
      @token_file
    end

    def token_refresh_period
      @token_refresh_period ||= TOKEN_REFRESH_PERIOD
      @token_refresh_period
    end

    def load_token
      File.open(token_file) do |io|
        self.token = io.read.chomp
        self.token_expires_at = Time.now + token_refresh_period
      end
    end

    # rubocop:disable Metrics/AbcSize
    def configure(configuration, try_refresh_token: true)
      validate
      load_token
      apply_credentials(configuration)
      configuration.scheme = 'https'
      configuration.host = "#{host}:#{port}"
      configuration.ssl_ca_cert = ca_cert
      # Providers are detached even when refresh is disabled so a reused
      # configuration never keeps a stale provider attached.
      configuration.in_cluster_credential = nil
      configuration.exec_credential = nil
      return unless try_refresh_token

      # Refresh handling is scoped to this configuration instance: a
      # kubeconfig-backed client in the same process must never pick up the
      # service-account token. ApiClient#build_request calls
      # #refresh_credentials before every request.
      configuration.in_cluster_credential = self
    end
    # rubocop:enable Metrics/AbcSize

    # Reloads the service-account token when the cached one expired and
    # applies the current token to the requesting configuration. The token is
    # applied even when it was just refreshed by another configuration
    # sharing this provider, so every attached client carries fresh
    # credentials.
    def refresh_credentials(configuration)
      load_token if token_expires_at <= Time.now

      apply_credentials(configuration)
    end

    private

    def apply_credentials(configuration)
      configuration.install_bearer_header!("Bearer #{token}")
    end
  end
end
