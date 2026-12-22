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

require 'spec_helper'
require 'config/matchers'
require 'helpers/file_fixtures'

require 'kubernetes/config/incluster_config'

# rubocop:disable Metrics/BlockLength
describe Kubernetes::InClusterConfig do
  context '#configure' do
    let(:incluster_config) do
      Kubernetes::InClusterConfig.new.tap do |c|
        c.instance_variable_set(
          :@env,
          Kubernetes::InClusterConfig::SERVICE_HOST_ENV_NAME => 'localhost',
          Kubernetes::InClusterConfig::SERVICE_PORT_ENV_NAME => '443'
        )
        c.instance_variable_set(
          :@ca_cert,
          Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
        )
        c.instance_variable_set(
          :@token_file,
          Kubernetes::Testing.file_fixture('tokens/token').to_s
        )
        c.instance_variable_set(
          :@token_refresh_period,
          5
        )
      end
    end

    it 'should configure configuration' do
      expected = Kubernetes::Configuration.new do |c|
        c.scheme = 'https'
        c.host = 'localhost:443'
        c.ssl_ca_cert = Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
        c.api_key['authorization'] = 'Bearer token1'
        c.api_key['BearerToken'] = 'Bearer token1'
      end
      actual = Kubernetes::Configuration.new

      incluster_config.configure(actual)
      expect(actual.in_cluster_credential).to equal(incluster_config)

      old_expired_at = incluster_config.token_expires_at
      incluster_config.instance_variable_set(
        :@token_file,
        Kubernetes::Testing.file_fixture('tokens/token2').to_s
      )
      allow(Time).to receive(:now).and_return(Time.now+5)
      Kubernetes::ApiClient.new(actual).build_request(:GET, '/api/v1/pods', auth_names: ['BearerToken'])

      expected.api_key['authorization'] = 'Bearer token2'
      expected.api_key['BearerToken'] = 'Bearer token2'
      expect(actual).to be_same_configuration_as(expected)
      expect(incluster_config.token_expires_at).to be > old_expired_at
    end

    it 'refreshes the token when a request is built after expiry' do
      actual = Kubernetes::Configuration.new
      incluster_config.configure(actual)

      old_expired_at = incluster_config.token_expires_at
      incluster_config.instance_variable_set(
        :@token_file,
        Kubernetes::Testing.file_fixture('tokens/token2').to_s
      )
      allow(Time).to receive(:now).and_return(Time.now + 5)
      Kubernetes::ApiClient.new(actual).build_request(:GET, '/api/v1/pods', auth_names: ['BearerToken'])

      expect(actual.api_key['BearerToken']).to eq('Bearer token2')
      expect(actual.api_key['authorization']).to eq('Bearer token2')
      expect(incluster_config.token_expires_at).to be > old_expired_at
    end

    it 'detaches providers even when token refresh is disabled' do
      actual = Kubernetes::Configuration.new
      actual.exec_credential = Object.new
      actual.in_cluster_credential = Object.new

      incluster_config.configure(actual, try_refresh_token: false)

      expect(actual.exec_credential).to be_nil
      expect(actual.in_cluster_credential).to be_nil
      expect(actual.api_key['authorization']).to eq('Bearer token1')
      expect(actual.api_key['BearerToken']).to eq('Bearer token1')
    end

    it 'applies the shared token to every configuration using the provider' do
      first = Kubernetes::Configuration.new
      second = Kubernetes::Configuration.new
      incluster_config.configure(first)
      incluster_config.configure(second)

      incluster_config.instance_variable_set(
        :@token_file,
        Kubernetes::Testing.file_fixture('tokens/token2').to_s
      )
      allow(Time).to receive(:now).and_return(Time.now + 5)
      Kubernetes::ApiClient.new(first).build_request(:GET, '/api/v1/pods', auth_names: ['BearerToken'])

      expect(first.api_key['BearerToken']).to eq('Bearer token2')
      expect(second.api_key['BearerToken']).to eq('Bearer token1')

      Kubernetes::ApiClient.new(second).build_request(:GET, '/api/v1/pods', auth_names: ['BearerToken'])

      expect(second.api_key['BearerToken']).to eq('Bearer token2')
    end

    it 'does not leak the service-account token into unrelated configurations' do
      incluster = Kubernetes::Configuration.new
      incluster_config.configure(incluster)

      other = Kubernetes::Configuration.new
      other.api_key['authorization'] = 'Bearer kubeconfig-token'
      other.api_key['BearerToken'] = 'Bearer kubeconfig-token'

      incluster_config.instance_variable_set(
        :@token_file,
        Kubernetes::Testing.file_fixture('tokens/token2').to_s
      )
      allow(Time).to receive(:now).and_return(Time.now + 5)
      Kubernetes::ApiClient.new(other).build_request(:GET, '/api/v1/pods', auth_names: ['BearerToken'])

      expect(other.api_key['authorization']).to eq('Bearer kubeconfig-token')
      expect(other.api_key['BearerToken']).to eq('Bearer kubeconfig-token')
    end
  end

  context '#validate' do
    let(:incluster_config) do
      Kubernetes::InClusterConfig.new.tap do |c|
        c.instance_variable_set(
          :@env,
          Kubernetes::InClusterConfig::SERVICE_HOST_ENV_NAME => 'localhost',
          Kubernetes::InClusterConfig::SERVICE_PORT_ENV_NAME => '443'
        )
        c.instance_variable_set(
          :@ca_cert,
          Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
        )
        c.instance_variable_set(
          :@token_file,
          Kubernetes::Testing.file_fixture('tokens/token').to_s
        )
      end
    end

    context 'if valid environment' do
      it 'shold not raise ConfigError' do
        expect { incluster_config.validate }.not_to raise_error
      end
    end

    context 'if SERVICE_HOST_ENV_NAME env variable is not set' do
      it 'should raise ConfigError' do
        env_key = Kubernetes::InClusterConfig::SERVICE_HOST_ENV_NAME
        incluster_config.env[env_key] = nil

        expect { incluster_config.validate }.to raise_error(
          Kubernetes::ConfigError
        )
      end
    end

    context 'if SERVICE_PORT_ENV_NAME env variable is not set' do
      it 'should raise ConfigError' do
        env_key = Kubernetes::InClusterConfig::SERVICE_PORT_ENV_NAME
        incluster_config.env[env_key] = nil

        expect { incluster_config.validate }.to raise_error(
          Kubernetes::ConfigError
        )
      end
    end

    context 'if ca_cert file is not exist' do
      it 'shold raise ConfigError' do
        incluster_config.instance_variable_set(:@ca_cert, 'certs/no_ca.crt')

        expect { incluster_config.validate }.to raise_error(
          Kubernetes::ConfigError
        )
      end
    end

    context 'if token file is not exist' do
      it 'shold raise ConfigError' do
        incluster_config.instance_variable_set(:@token_file, 'tokens/no_token')

        expect { incluster_config.validate }.to raise_error(
          Kubernetes::ConfigError
        )
      end
    end
  end

  context '#ca_cert' do
    let(:incluster_config) { Kubernetes::InClusterConfig.new }

    it 'shold return "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"' do
      expect(incluster_config.ca_cert).to eq(
        '/var/run/secrets/kubernetes.io/serviceaccount/ca.crt'
      )
    end
  end

  context '#token_file' do
    let(:incluster_config) { Kubernetes::InClusterConfig.new }

    it 'shold return "/var/run/secrets/kubernetes.io/serviceaccount/token"' do
      expect(incluster_config.token_file).to eq(
        '/var/run/secrets/kubernetes.io/serviceaccount/token'
      )
    end
  end
end
# rubocop:enable Metrics/BlockLength
