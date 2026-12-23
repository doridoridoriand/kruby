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
require 'config/matchers'
require 'fileutils'
require 'fixtures/config/kube_config_hash'
require 'helpers/file_fixtures'
require 'spec_helper'
require 'stringio'
require 'tmpdir'

require 'kubernetes/config/kube_config'
require 'kubernetes/loader'

# rubocop:disable BlockLength
describe Kubernetes::KubeConfig do
  file = Kubernetes::Testing.file_fixture('config/config').to_s
  let(:kube_config) { Kubernetes::KubeConfig.new(file, TEST_KUBE_CONFIG) }

  context '#configure' do
    context 'if non user context is given' do
      it 'should configure non user configuration' do
        expected = Kubernetes::Configuration.new do |c|
          c.scheme = 'http'
          c.host = 'test-host:80'
        end
        actual = Kubernetes::Configuration.new

        kube_config.configure(actual, 'no_user')
        expect(actual).to be_same_configuration_as(expected)
      end
    end

    context 'if empty user context is given' do
      it 'should configure non user configuration' do
        expected = Kubernetes::Configuration.new do |c|
          c.scheme = 'http'
          c.host = 'test-host:80'
        end
        actual = Kubernetes::Configuration.new

        kube_config.configure(actual, 'empty_user')
        expect(actual).to be_same_configuration_as(expected)
      end
    end

    context 'if ssl context is given' do
      it 'should configure ssl configuration' do
        expected = Kubernetes::Configuration.new do |c|
          c.scheme = 'https'
          c.host = 'test-host:443'
          c.ssl_ca_cert =
            Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
          c.cert_file =
            Kubernetes::Testing.file_fixture('certs/client.crt').to_s
          c.key_file =
            Kubernetes::Testing.file_fixture('certs/client.key').to_s
          c.verify_ssl = true
        end
        actual = Kubernetes::Configuration.new

        kube_config.configure(actual, 'context_ssl')
        expect(actual).to be_same_configuration_as(expected)
        expect(actual.verify_ssl_host).to be_truthy
        expect(actual.verify_ssl).to be_truthy
      end
    end

    context 'if ssl no-verify context is given' do
      it 'should configure ssl configuration' do
        expected = Kubernetes::Configuration.new do |c|
          c.scheme = 'https'
          c.host = 'test-host:443'
          c.ssl_ca_cert =
            Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
          c.cert_file =
            Kubernetes::Testing.file_fixture('certs/client.crt').to_s
          c.key_file =
            Kubernetes::Testing.file_fixture('certs/client.key').to_s
          c.verify_ssl = false
          c.verify_ssl_host = false
        end
        actual = Kubernetes::Configuration.new

        kube_config.configure(actual, 'context_insecure')
        expect(actual).to be_same_configuration_as(expected)
        expect(actual.verify_ssl_host).to be_falsey
        expect(actual.verify_ssl).to be_falsey
      end
    end

    context 'if simple token context is given' do
      it 'should configure ssl configuration' do
        expected = Kubernetes::Configuration.new do |c|
          c.scheme = 'https'
          c.host = 'test-host:443'
          c.ssl_ca_cert = Kubernetes::Testing.file_fixture('certs/ca.crt').to_s
          c.api_key['authorization'] = "Bearer #{TEST_DATA_BASE64}"
          c.api_key['BearerToken'] = "Bearer #{TEST_DATA_BASE64}"
        end
        actual = Kubernetes::Configuration.new

        kube_config.configure(actual, 'context_token')
        expect(actual).to be_same_configuration_as(expected)
      end
    end
  end

  context '#config' do
    context 'if config hash is not given when it is initialized' do
      file = Kubernetes::Testing.file_fixture('config/empty').to_s
      let(:kube_config) { Kubernetes::KubeConfig.new(file) }
      it 'should load config' do
        expect(kube_config.config).to eq({})
      end
    end

    context 'if config hash is given when it is initialized' do
      let(:given_hash) { { given: 'hash' } }
      file = Kubernetes::Testing.file_fixture('config/empty').to_s
      let(:kube_config) { Kubernetes::KubeConfig.new(file, given_hash) }

      it 'should not load config' do
        expect(kube_config.config).to eq(given_hash)
      end
    end
  end

  context '#find_cluster' do
    context 'if valid name is given' do
      it 'should return cluster' do
        expect(kube_config.find_cluster('default')['server']).to eq(
          TEST_CLUSTER_DEFAULT['cluster']['server']
        )
      end
    end

    context 'if cluster does not have ca file' do
      it 'should create temporary ca file from ca data' do
        cluster = kube_config.find_cluster('ssl-data')
        ca_file = cluster['certificate-authority']
        expect(ca_file).not_to be_nil
        File.open(ca_file) do |io|
          expect(io.read).to eq(TEST_CERTIFICATE_AUTH)
        end
      end
    end

    context 'if insecure-skip-tls-verify is set to true' do
      it 'should return verify_ssl == false' do
        cluster = kube_config.find_cluster('ssl-data-insecure')

        expect(cluster['verify_ssl']).to be_falsey
      end
    end

    context 'if insecure-skip-tls-verify is not set' do
      it 'should return verify_ssl == true' do
        cluster = kube_config.find_cluster('ssl-data')

        expect(cluster['verify_ssl']).to be_truthy
      end
    end
  end

  context '#find_user' do
    context 'if valid name is given' do
      it 'should return user' do
        expect(kube_config.find_user('simple_token')['username']).to eq(
          TEST_USER_SIMPLE_TOKEN['user']['username']
        )
      end
    end

    context 'if user does not have client cert' do
      it 'should create temporary client cert from cert data' do
        user = kube_config.find_user('user_cert_data')
        cert_file = user['client-certificate']
        expect(cert_file).not_to be_nil
        File.open(cert_file) do |io|
          expect(io.read).to eq(TEST_CLIENT_CERT)
        end
      end
    end

    context 'if user does not have client key' do
      it 'should create temporary client key from key data' do
        user = kube_config.find_user('user_cert_data')
        key_file = user['client-key']
        expect(key_file).not_to be_nil
        File.open(key_file) do |io|
          expect(io.read).to eq(TEST_CLIENT_KEY)
        end
      end
    end

    context 'if user does not have token but has tokenFile' do
      it 'should read token from file if given' do
        user = kube_config.find_user('simple_token_file')

        expect(user['authorization']).to eq('Bearer token1')
      end
    end

    context 'if user has username and password' do
      it 'should return basic auth token' do
        user = kube_config.find_user('user_pass')

        expect(user['authorization']).to eq(TEST_BASIC_TOKEN)
      end
    end

    context 'if azure user' do
      it 'should return the access token' do
        user = kube_config.find_user('user_azure')

        expect(user['authorization']).to eq(TEST_AZURE_TOKEN)
      end
    end
  end

  context 'relative path resolution' do
    let(:relative_config_file) do
      Kubernetes::Testing.file_fixture('config/config_relative').to_s
    end
    let(:relative_kube_config) { Kubernetes::KubeConfig.new(relative_config_file) }
    let(:config_dir) { File.dirname(relative_config_file) }

    context '#find_cluster with relative certificate-authority' do
      it 'should resolve relative certificate-authority path' do
        cluster = relative_kube_config.find_cluster('ssl-relative')
        expect(cluster['certificate-authority']).to eq(
          File.expand_path('..', config_dir) + '/certs/ca.crt'
        )
      end

      it 'should leave absolute certificate-authority path unchanged' do
        cluster = relative_kube_config.find_cluster('ssl-absolute')
        expect(cluster['certificate-authority']).to eq('/absolute/path/to/ca.crt')
      end
    end

    context '#find_user with relative client-certificate and client-key' do
      it 'should resolve relative client certificate paths' do
        user = relative_kube_config.find_user('user_relative')
        expect(user['client-certificate']).to eq(
          File.expand_path('..', config_dir) + '/certs/client.crt'
        )
        expect(user['client-key']).to eq(
          File.expand_path('..', config_dir) + '/certs/client.key'
        )
      end

      it 'should leave absolute client certificate paths unchanged' do
        user = relative_kube_config.find_user('user_absolute')
        expect(user['client-certificate']).to eq('/absolute/path/to/client.crt')
        expect(user['client-key']).to eq('/absolute/path/to/client.key')
      end
    end

    context '#load_token_file with relative tokenFile' do
      it 'should resolve relative tokenFile path and read token' do
        user = relative_kube_config.find_user('user_relative')
        expect(user['authorization']).to eq('Bearer token1')
      end
    end

    context '#configure from a different working directory' do
      it 'should resolve file paths relative to kubeconfig location' do
        Dir.mktmpdir do |tmpdir|
          # Run configure from a completely different directory
          Dir.chdir(tmpdir) do
            expected = Kubernetes::Configuration.new do |c|
              c.scheme = 'https'
              c.host = 'test-host:443'
              c.ssl_ca_cert = File.expand_path('..', config_dir) + '/certs/ca.crt'
              c.cert_file = File.expand_path('..', config_dir) + '/certs/client.crt'
              c.key_file = File.expand_path('..', config_dir) + '/certs/client.key'
              c.api_key[Kubernetes::KubeConfig::AUTH_KEY] = 'Bearer token1'
              c.api_key[Kubernetes::KubeConfig::BEARER_TOKEN_KEY] = 'Bearer token1'
            end
            actual = Kubernetes::Configuration.new
            relative_kube_config.configure(actual, 'context_relative')
            expect(actual).to be_same_configuration_as(expected)
          end
        end
      end
    end
  end

  context '#configure with an exec command' do
    it 'resolves path-bearing exec commands against the kubeconfig directory' do
      Dir.mktmpdir('kruby-exec-rel') do |tmpdir|
        plugin = File.join(tmpdir, 'bin', 'plugin.sh')
        FileUtils.mkdir_p(File.dirname(plugin))
        File.write(plugin, <<~SCRIPT)
          #!/bin/sh
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"relative-token"}}'
        SCRIPT
        FileUtils.chmod(0o755, plugin)
        config_file = File.join(tmpdir, 'kubeconfig')
        File.write(config_file, <<~YAML)
          apiVersion: v1
          clusters:
          - cluster:
              server: https://test-host:443
            name: cl
          contexts:
          - context:
              cluster: cl
              user: exec-user
            name: c
          current-context: c
          users:
          - name: exec-user
            user:
              exec:
                apiVersion: client.authentication.k8s.io/v1
                command: bin/plugin.sh
        YAML
        config = Kubernetes::Configuration.new { |c| c.logger = Logger.new(StringIO.new) }

        Kubernetes::KubeConfig.new(config_file).configure(config, 'c', allow_exec: true)

        expect(config.api_key['BearerToken']).to eq('Bearer relative-token')
        expect(config.host).to eq('test-host:443')
      end
    end

    it 'prepares static credentials only when no exec plugin is configured' do
      Dir.mktmpdir('kruby-exec-precedence') do |tmpdir|
        missing_token_file = File.join(tmpdir, 'missing-token')
        user = {
          'exec' => {
            'apiVersion' => 'client.authentication.k8s.io/v1',
            'command' => '/bin/true'
          },
          'tokenFile' => missing_token_file
        }
        kube_config = Kubernetes::KubeConfig.new(nil, {
          'clusters' => [{ 'name' => 'cl', 'cluster' => { 'server' => 'https://test-host:443' } }],
          'users' => [{ 'name' => 'exec-user', 'user' => user }],
          'contexts' => [{ 'name' => 'c', 'context' => { 'cluster' => 'cl', 'user' => 'exec-user' } }],
          'current-context' => 'c'
        })

        # The unreadable tokenFile must not raise: exec takes precedence.
        resolved_user = kube_config.find_user('exec-user')

        expect(resolved_user['token']).to be_nil
      end
    end

    it 'passes hyphenated clientauthentication cluster info when provideClusterInfo is set' do
      Dir.mktmpdir('kruby-exec-cluster') do |tmpdir|
        ca_file = File.join(tmpdir, 'ca.pem')
        File.write(ca_file, "CA-PEM")
        info_path = File.join(tmpdir, 'exec-info.json')
        plugin = File.join(tmpdir, 'plugin.sh')
        File.write(plugin, <<~SCRIPT)
          #!/bin/sh
          echo "$KUBERNETES_EXEC_INFO" > #{info_path}
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"cluster-token"}}'
        SCRIPT
        FileUtils.chmod(0o755, plugin)
        config_file = File.join(tmpdir, 'kubeconfig')
        File.write(config_file, <<~YAML)
          apiVersion: v1
          clusters:
          - cluster:
              server: https://test-host:443
              tls-server-name: k8s.example.test
              proxy-url: http://proxy.example.test:3128
              certificate-authority: #{ca_file}
              extensions:
              - name: other.example.test
                extension: {ignored: true}
              - name: client.authentication.k8s.io/exec
                extension:
                  audience: test-cluster
                  scopes: [read, write]
            name: cl
          contexts:
          - context:
              cluster: cl
              user: exec-user
            name: c
          current-context: c
          users:
          - name: exec-user
            user:
              exec:
                apiVersion: client.authentication.k8s.io/v1
                command: #{plugin}
                provideClusterInfo: true
        YAML
        config = Kubernetes::Configuration.new { |c| c.logger = Logger.new(StringIO.new) }

        Kubernetes::KubeConfig.new(config_file).configure(config, 'c', allow_exec: true)

        cluster = JSON.parse(File.read(info_path)).fetch('spec').fetch('cluster')
        expect(cluster).to include(
          'server' => 'https://test-host:443',
          'insecure-skip-tls-verify' => false,
          'tls-server-name' => 'k8s.example.test',
          'proxy-url' => 'http://proxy.example.test:3128',
          'certificate-authority-data' => Base64.strict_encode64("CA-PEM"),
          'config' => { 'audience' => 'test-cluster', 'scopes' => %w[read write] }
        )

        kube_config = Kubernetes::KubeConfig.new(config_file)
        kube_config.config['users'].first['user']['exec']['provideClusterInfo'] = false
        kube_config.configure(config, 'c', allow_exec: true)
        expect(JSON.parse(File.read(info_path)).fetch('spec')).not_to have_key('cluster')
      end
    end
  end

  context '#configure when reusing a configuration' do
    it 'clears the previous context credentials' do
      config = Kubernetes::Configuration.new { |c| c.logger = Logger.new(StringIO.new) }

      kube_config.configure(config, 'context_token')
      expect(config.api_key['BearerToken']).to be_a(String)

      kube_config.configure(config, 'context_ssl')

      expect(config.api_key).not_to include('BearerToken')
      expect(config.api_key).not_to include('authorization')
      expect(config.api_key).not_to include(Kubernetes::KubeConfig::AUTH_KEY)
    end
  end

  context '#list_context_names' do
    it 'should list context names' do
      # rubocop:disable LineLength
      arr = %w[default no_user empty_user context_ssl context_insecure context_token].sort
      # rubocop:enable LineLength
      expect(kube_config.list_context_names.sort).to eq(arr)
    end
  end

  context '#find_context' do
    context 'if valid name is given' do
      it 'should return context' do
        expect(kube_config.find_context('default')['cluster']['server']).to eq(
          TEST_CLUSTER_DEFAULT['cluster']['server']
        )
        expect(kube_config.find_context('default')['user']['username']).to eq(
          TEST_USER_DEFAULT['user']['username']
        )
      end
    end
  end

  context '#current_context' do
    it 'should return current context' do
      expect(kube_config.current_context['cluster']['server']).to eq(
        TEST_CLUSTER_DEFAULT['cluster']['server']
      )
    end
  end

  context 'load from defaults' do
    around do |example|
      keys = %w[HOME KUBECONFIG KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT]
      saved = ENV.slice(*keys)
      keys.each { |key| ENV.delete(key) }
      example.run
    ensure
      keys.each { |key| ENV[key] = saved[key] }
    end

    before do
      stub_const('Kubernetes::InClusterConfig::SERVICE_TOKEN_FILENAME', '/non/existent/file/token')
      stub_const('Kubernetes::InClusterConfig::SERVICE_CA_CERT_FILENAME', '/non/existent/file/ca.crt')
    end

    it 'should load from KUBECONFIG' do
      ENV['KUBECONFIG'] =
        Kubernetes::Testing.file_fixture('config/config_2').to_s
      ENV['HOME'] = Kubernetes::Testing.file_fixture('config').to_s
      config = Kubernetes::Configuration.default_config

      expect(config.host).to eq('other:8080')
    end

    it 'should load from HOME' do
      ENV['HOME'] = Kubernetes::Testing.file_fixture('config').to_s
      config = Kubernetes::Configuration.default_config

      expect(config.host).to eq('firstconfig:8080')
    end

    it 'should load from cluster' do
      ENV['KUBERNETES_SERVICE_HOST'] = 'kubernetes'
      ENV['KUBERNETES_SERVICE_PORT'] = '8888'

      stub_const('Kubernetes::InClusterConfig::SERVICE_TOKEN_FILENAME', Kubernetes::Testing.file_fixture('config/config').to_s)
      stub_const('Kubernetes::InClusterConfig::SERVICE_CA_CERT_FILENAME', Kubernetes::Testing.file_fixture('certs/ca.crt').to_s)

      config = Kubernetes::Configuration.default_config

      expect(config.host).to eq('kubernetes:8888')
    end

    it 'should default to localhost' do
      config = Kubernetes::Configuration.default_config

      expect(config.host).to eq('localhost:8080')
    end
  end
end
# rubocop:enable BlockLength
