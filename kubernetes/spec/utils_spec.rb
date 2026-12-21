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
require 'tmpdir'
require 'config/matchers'
require 'fixtures/config/kube_config_hash'
require 'helpers/file_fixtures'

require 'kubernetes/utils'
describe Kubernetes do
  describe '.load_incluster_config' do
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

    it 'should configure client configuration from in-cluster config' do
      allow(Kubernetes::InClusterConfig)
        .to receive(:new)
        .and_return(incluster_config)
      expected = Kubernetes::Configuration.new do |c|
        c.scheme = 'https'
        c.host = 'localhost:443'
        c.ssl_ca_cert = Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
        c.api_key['authorization'] = 'Bearer token1'
        c.api_key['BearerToken'] = 'Bearer token1'
      end
      actual = Kubernetes::Configuration.new

      Kubernetes.load_incluster_config(client_configuration: actual)
      expect(actual).to be_same_configuration_as(expected)
    end
  end

  describe '.load_kube_config' do
    file = Kubernetes::Testing.file_fixture('config/config').to_s
    let(:kube_config) { Kubernetes::KubeConfig.new(file, TEST_KUBE_CONFIG) }

    it 'should configure client configuration from kube_config' do
      kubeconfig_path = 'kubeconfig/path'
      allow(Kubernetes::KubeConfig)
        .to receive(:new)
        .with(kubeconfig_path)
        .and_return(kube_config)
      expected = Kubernetes::Configuration.new do |c|
        c.scheme = 'https'
        c.host = 'test-host:443'
        c.ssl_ca_cert = Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
        c.cert_file = Kubernetes::Testing.file_fixture('certs/client.crt').to_s
        c.key_file = Kubernetes::Testing.file_fixture('certs/client.key').to_s
      end
      actual = Kubernetes::Configuration.new

      Kubernetes.load_kube_config(
        kubeconfig_path,
        context: 'context_ssl',
        client_configuration: actual
      )
      expect(actual).to be_same_configuration_as(expected)
    end
  end

  describe 'kubeconfig exec permission' do
    around do |example|
      Dir.mktmpdir('kruby-exec-permission') do |dir|
        @path = File.join(dir, 'config')
        @marker = File.join(dir, 'runs')
        plugin = File.join(dir, 'plugin')
        File.write(plugin, <<~SCRIPT)
          #!/bin/sh
          echo run >> "#{@marker}"
          echo '{"status":{"token":"approved"}}'
        SCRIPT
        File.chmod(0o700, plugin)
        File.write(@path, <<~YAML)
          clusters:
          - name: cluster
            cluster: {server: https://test-host:443}
          contexts:
          - name: test
            context: {cluster: cluster, user: test}
          current-context: test
          users:
          - name: test
            user:
              exec:
                apiVersion: client.authentication.k8s.io/v1
                command: ./plugin
                allow_exec: true
        YAML
        example.run
      end
    end

    let(:config) { Kubernetes::Configuration.new { |c| c.logger = nil } }

    it 'rejects exec by default on every loader without running the command or changing the client' do
      config.host = 'original'
      config.install_bearer_header!('Bearer original')
      expect(Open3).not_to receive(:capture3)

      expect { Kubernetes.load_kube_config(@path, client_configuration: config) }
        .to raise_error(Kubernetes::ConfigError, /allow_exec: true/)
      expect { Kubernetes.new_client_from_config(@path) }
        .to raise_error(Kubernetes::ConfigError, /allow_exec: true/)
      expect { Kubernetes::Configuration.load_file_config(@path, config) }
        .to raise_error(Kubernetes::ConfigError, /allow_exec: true/)
      expect { Kubernetes::KubeConfig.new(@path).configure(config, allow_exec: 'false') }
        .to raise_error(Kubernetes::ConfigError, /allow_exec: true/)

      expect(File.exist?(@marker)).to be(false)
      expect(config.host).to eq('original')
      expect(config.api_key['BearerToken']).to eq('Bearer original')
      expect(config.exec_credential).to be_nil
    end

    it 'authorizes refreshes for this load without granting permission to later loads' do
      Kubernetes.load_kube_config(@path, client_configuration: config, allow_exec: true)
      expect(config.api_key['BearerToken']).to eq('Bearer approved')
      config.exec_credential.handle_unauthorized
      Kubernetes::ApiClient.new(config).build_request(:get, '/api')
      expect(File.readlines(@marker).size).to eq(2)

      expect { Kubernetes.load_kube_config(@path, client_configuration: config) }
        .to raise_error(Kubernetes::ConfigError, /allow_exec: true/)
      expect(File.readlines(@marker).size).to eq(2)
    end

    it 'accepts explicit opt-in when creating a client' do
      client = Kubernetes.new_client_from_config(@path, allow_exec: true)
      expect(client.config.api_key['BearerToken']).to eq('Bearer approved')
      expect(File.readlines(@marker).size).to eq(1)
    end
  end

  context '#create_temp_file_with_base64content' do
    before do
      Kubernetes.clear_temp_files
    end

    context 'when it is called at first time' do
      it 'should return temp file path' do
        expected_path = 'tempfile-path'
        content = TEST_DATA_BASE64
        io = double('io')
        expect(io).to receive(:path).and_return(expected_path)
        expect(io).to receive(:write).with(TEST_DATA)
        allow(Tempfile).to receive(:open).and_yield(io)

        path = Kubernetes.create_temp_file_with_base64content(content)
        expect(path).to eq(expected_path)
      end
    end

    context 'when it is already called' do
      it 'should return cached value' do
        content = TEST_DATA_BASE64
        expected_path = Kubernetes.create_temp_file_with_base64content(content)

        path = Kubernetes.create_temp_file_with_base64content(content)
        expect(path).to eq(expected_path)
      end
    end

    it 'memoizes temp files safely across concurrent callers' do
      content = TEST_DATA_BASE64
      io = double('io')

      allow(io).to receive(:write).with(TEST_DATA)
      allow(io).to receive(:path).and_return('tempfile-path')
      allow(Tempfile).to receive(:open).and_wrap_original do |_original, *_args, &block|
        sleep 0.01
        block.call(io)
      end

      results = Array.new(8)
      threads = results.each_index.map do |index|
        Thread.new do
          results[index] = Kubernetes.create_temp_file_with_base64content(content)
        end
      end
      threads.each(&:value)

      expect(results.uniq).to eq(['tempfile-path'])
      expect(Tempfile).to have_received(:open).once
    end
  end

  describe '.kubernetes_version_compatible?' do
    it 'accepts supported Kubernetes versions' do
      %w[v1.31.0 1.32.5 1.33.3+build 1.34.0-alpha.1 1.35.0 1.36.0].each do |v|
        expect(Kubernetes.kubernetes_version_compatible?(v)).to be(true)
      end
    end

    it 'rejects unsupported Kubernetes versions' do
      %w[1.30.9 1.37.0 v2.0.0 invalid].each do |v|
        expect(Kubernetes.kubernetes_version_compatible?(v)).to be(false)
      end
    end

    it 'returns nil for invalid version parsing' do
      expect(Kubernetes.normalize_kubernetes_version('invalid')).to be_nil
    end
  end
end
