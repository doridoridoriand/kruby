# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "kubernetes/config/exec_credential"

RSpec.describe Kubernetes::ExecCredential do
  let(:tmpdir) { Dir.mktmpdir("kruby-exec-credential") }
  let(:log_buffer) { StringIO.new }
  let(:configuration) do
    Kubernetes::Configuration.new.tap do |c|
      c.temp_folder_path = tmpdir
      c.logger = Logger.new(log_buffer)
    end
  end

  around do |example|
    example.run
  ensure
    FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir)
  end

  def write_plugin(name, script)
    path = File.join(tmpdir, name)
    File.write(path, script)
    FileUtils.chmod(0o755, path)
    path
  end

  def token_plugin(name, token)
    write_plugin(name, <<~SCRIPT)
      #!/bin/sh
      echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"#{token}"}}'
    SCRIPT
  end

  def spec_for(command, args: nil, api_version: "client.authentication.k8s.io/v1", env: nil, interactive: nil)
    spec = { "apiVersion" => api_version, "command" => command }
    spec["args"] = args if args
    spec["env"] = env if env
    spec["interactiveMode"] = interactive if interactive
    spec
  end

  describe "#configure" do
    it "runs the plugin and installs a Bearer token on both auth keys" do
      plugin = token_plugin("token", "tok-1")
      provider = described_class.new(spec_for(plugin))

      provider.configure(configuration)

      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-1")
      expect(configuration.api_key["authorization"]).to eq("Bearer tok-1")
      expect(configuration.exec_credential).to equal(provider)
    end

    it "logs the plugin execution" do
      plugin = token_plugin("logged", "tok-1")
      provider = described_class.new(spec_for(plugin))

      provider.configure(configuration)

      expect(log_buffer.string).to match(/Executing Kubernetes exec credential plugin: .+/)
    end

    it "installs a client certificate pair from PEM content" do
      plugin = write_plugin("cert", <<~SCRIPT)
        #!/bin/sh
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"clientCertificateData":"CERT-PEM","clientKeyData":"KEY-PEM"}}'
      SCRIPT
      provider = described_class.new(spec_for(plugin))

      provider.configure(configuration)

      expect(configuration.api_key).not_to include("BearerToken")
      expect(File.read(configuration.cert_file)).to eq("CERT-PEM")
      expect(File.read(configuration.key_file)).to eq("KEY-PEM")
    end

    it "raises a ConfigError when the plugin is missing and includes installHint" do
      provider = described_class.new(
        "apiVersion" => "client.authentication.k8s.io/v1",
        "command" => "kruby-definitely-missing-plugin",
        "installHint" => "install kruby-definitely-missing-plugin"
      )

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /kruby-definitely-missing-plugin.*installHint: install kruby-definitely-missing-plugin/m)
    end

    it "raises a ConfigError for unsupported apiVersion" do
      provider = described_class.new("apiVersion" => "client.authentication.k8s.io/v2", "command" => "/bin/true")

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /unsupported apiVersion/)
    end

    it "raises a ConfigError when interactiveMode is Always" do
      plugin = write_plugin("interactive", "#!/bin/sh\necho '{}'")
      provider = described_class.new(spec_for(plugin, interactive: "Always"))

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /interactiveMode 'Always' is not supported/)
    end

    it "raises a ConfigError when the plugin returns no credential" do
      plugin = write_plugin("empty", "#!/bin/sh\necho '{}'")
      provider = described_class.new(spec_for(plugin))

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /returned no token and no client certificate pair/)
    end

    it "raises a ConfigError with stderr when the plugin exits non-zero" do
      plugin = write_plugin("failing", "#!/bin/sh\necho 'boom' >&2; exit 3")
      provider = described_class.new(spec_for(plugin))

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /exited with status 3.*stderr: boom/m)
    end

    it "raises a ConfigError when the plugin emits invalid JSON" do
      plugin = write_plugin("garbage", "#!/bin/sh\necho 'not-json'")
      provider = described_class.new(spec_for(plugin))

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /invalid JSON/)
    end
  end

  describe "env handling" do
    it "passes env entries and inherits the parent environment" do
      ENV["KRUBY_EXEC_CREDENTIAL_SPEC_PARENT"] = "parent"
      plugin = write_plugin("envplugin", <<~SCRIPT)
        #!/bin/sh
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"'"$KRUBY_EXEC_CREDENTIAL_SPEC_PARENT-$KUBECFG_ENV"'"}}'
      SCRIPT
      spec = spec_for(plugin, env: [{ "name" => "KUBECFG_ENV", "value" => "env-value" }])

      begin
        described_class.new(spec).configure(configuration)
      ensure
        ENV.delete("KRUBY_EXEC_CREDENTIAL_SPEC_PARENT")
      end

      expect(configuration.api_key["BearerToken"]).to eq("Bearer parent-env-value")
    end
  end

  describe "#credential and refresh" do
    def counting_plugin(name, marker_a, marker_b, expiry: nil)
      expiry_field = expiry ? "\"expirationTimestamp\":\"#{expiry}\"," : ""
      script = <<~SCRIPT
        #!/bin/sh
        if [ -f #{marker_a} ]; then
          TOKEN=tok-2
          touch #{marker_b}
        else
          TOKEN=tok-1
          touch #{marker_a}
        fi
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{#{expiry_field}"token":"'"$TOKEN"'"}}'
      SCRIPT
      write_plugin(name, script)
    end

    it "reuses the cached credential until it expires" do
      marker_a = File.join(tmpdir, "marker-a")
      marker_b = File.join(tmpdir, "marker-b")
      plugin = counting_plugin("counter", marker_a, marker_b)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      expect(provider.credential["token"]).to eq("tok-1")
      expect(provider.credential["token"]).to eq("tok-1")
      expect(File.exist?(marker_a)).to be(true)
      expect(File.exist?(marker_b)).to be(false)
    end

    it "re-runs the plugin when the credential expired" do
      expired = (Time.now - 60).utc.iso8601
      marker_a = File.join(tmpdir, "marker-a2")
      marker_b = File.join(tmpdir, "marker-b2")
      plugin = counting_plugin("expired", marker_a, marker_b, expiry: expired)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)
      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-1")

      provider.refresh_if_needed!

      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-2")
      expect(configuration.api_key["authorization"]).to eq("Bearer tok-2")
    end

    it "refreshes through the api client before building a request" do
      expired = (Time.now - 60).utc.iso8601
      marker_a = File.join(tmpdir, "marker-a3")
      marker_b = File.join(tmpdir, "marker-b3")
      plugin = counting_plugin("hook", marker_a, marker_b, expiry: expired)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      Kubernetes::ApiClient.new(configuration).build_request(:GET, "/api/v1/pods", auth_names: ["BearerToken"])

      expect(configuration.api_key_with_prefix("BearerToken")).to eq("Bearer tok-2")
    end

    it "refreshes on requests built without auth_names" do
      expired = (Time.now - 60).utc.iso8601
      marker_a = File.join(tmpdir, "marker-a4")
      marker_b = File.join(tmpdir, "marker-b4")
      plugin = counting_plugin("hook-noauth", marker_a, marker_b, expiry: expired)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      Kubernetes::ApiClient.new(configuration).build_request(:GET, "/api/v1/pods")

      expect(File.exist?(marker_b)).to be(true)
      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-2")
    end

    it "converts non-executable plugin launch failures into ConfigError" do
      plugin = token_plugin("not-executable", "tok-1")
      FileUtils.chmod(0o644, plugin)
      provider = described_class.new(spec_for(plugin))

      expect do
        provider.configure(configuration)
      end.to raise_error(Kubernetes::ConfigError, /could not be launched/)
    end

    it "passes the KUBERNETES_EXEC_INFO request object to the plugin" do
      info_path = File.join(tmpdir, "exec-info.json")
      plugin = write_plugin("exec-info", <<~SCRIPT)
        #!/bin/sh
        echo "$KUBERNETES_EXEC_INFO" > #{info_path}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"tok-1"}}'
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      info = JSON.parse(File.read(info_path))
      expect(info["apiVersion"]).to eq("client.authentication.k8s.io/v1")
      expect(info["kind"]).to eq("ExecCredential")
      expect(info["spec"]).to eq("interactive" => false)
    end

    it "includes cluster information only when provideClusterInfo is set" do
      info_path = File.join(tmpdir, "exec-info-cluster.json")
      plugin = write_plugin("exec-info-cluster", <<~SCRIPT)
        #!/bin/sh
        echo "$KUBERNETES_EXEC_INFO" > #{info_path}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"tok-1"}}'
      SCRIPT
      spec = spec_for(plugin)
      spec["provideClusterInfo"] = true
      described_class.new(spec, ENV, { "server" => "https://example.invalid" }).configure(configuration)

      info = JSON.parse(File.read(info_path))
      expect(info["spec"]).to eq("interactive" => false, "cluster" => { "server" => "https://example.invalid" })
    end

    it "applies a refreshed credential when #credential is called directly" do
      expired = (Time.now - 60).utc.iso8601
      plugin = token_plugin("cred-apply", "tok-1")
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      provider.handle_unauthorized
      provider.credential

      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-1")
    end

    it "refreshes the certificate pair in place at stable paths" do
      expired = (Time.now - 60).utc.iso8601
      counter = File.join(tmpdir, "cert-rotation-count")
      plugin = write_plugin("cert-rotation", <<~SCRIPT)
        #!/bin/sh
        n=$(cat #{counter} 2>/dev/null || echo 0)
        n=$(( n + 1 ))
        echo "$n" > #{counter}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","clientCertificateData":"CERT-'"$n"'","clientKeyData":"KEY-'"$n"'"}}'
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)
      first_cert = configuration.cert_file

      provider.refresh_if_needed!

      # The path stays stable and the content is replaced atomically, so
      # requests built before the refresh keep a valid file to read.
      expect(configuration.cert_file).to eq(first_cert)
      expect(File.read(configuration.cert_file)).to eq("CERT-2")
      expect(File.read(configuration.key_file)).to eq("KEY-2")
      expect(File.exist?(File.join(tmpdir, "cert-rotation-count"))).to be(true)

      provider.refresh_if_needed!

      expect(File.read(configuration.cert_file)).to eq("CERT-3")
      expect(File.exist?(first_cert)).to be(true)
      expect(Dir.children(File.dirname(first_cert)).sort).to eq(["client.crt", "client.key"])
    end

    it "propagates plugin failures during refresh" do
      expired = (Time.now - 60).utc.iso8601
      ran_once = File.join(tmpdir, "ran-once")
      plugin = write_plugin("once-then-fail", <<~SCRIPT)
        #!/bin/sh
        if [ -f #{ran_once} ]; then
          echo 'refresh failed' >&2
          exit 9
        fi
        touch #{ran_once}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","token":"tok-1"}}'
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      expect do
        provider.refresh_if_needed!
      end.to raise_error(Kubernetes::ConfigError, /exited with status 9/)
    end

    it "clears an installed token when the refresh returns only certificates" do
      expired = (Time.now - 60).utc.iso8601
      plugin = write_plugin("token-then-cert", <<~SCRIPT)
        #!/bin/sh
        if [ -f #{tmpdir}/phase2 ]; then
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"clientCertificateData":"CERT-2","clientKeyData":"KEY-2"}}'
        else
          touch #{tmpdir}/phase2
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","token":"tok-1"}}'
        fi
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)
      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-1")

      provider.refresh_if_needed!

      expect(configuration.api_key).not_to include("BearerToken")
      expect(configuration.api_key).not_to include("authorization")
      expect(File.read(configuration.cert_file)).to eq("CERT-2")
      expect(File.read(configuration.key_file)).to eq("KEY-2")
    end

    it "retires installed certificate files and clears the token when the refresh is token-only" do
      expired = (Time.now - 60).utc.iso8601
      plugin = write_plugin("cert-then-token", <<~SCRIPT)
        #!/bin/sh
        if [ -f #{tmpdir}/phase3 ]; then
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","token":"tok-2"}}'
        else
          touch #{tmpdir}/phase3
          echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","clientCertificateData":"CERT-1","clientKeyData":"KEY-1"}}'
        fi
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)
      old_cert = configuration.cert_file
      old_key = configuration.key_file

      provider.refresh_if_needed!

      expect(configuration.cert_file).to be_nil
      expect(configuration.key_file).to be_nil
      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-2")
      # The provider-private files stay on disk until the process exits; the
      # configuration simply stops referencing them.
      expect(File.exist?(old_cert)).to be(true)

      provider.refresh_if_needed!

      expect(configuration.cert_file).to be_nil
      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-2")
    end

    it "preserves static kubeconfig certificates when the plugin only provides a token" do
      configuration.cert_file = File.join(tmpdir, "static-client.crt")
      configuration.key_file = File.join(tmpdir, "static-client.key")
      File.write(configuration.cert_file, "STATIC-CERT")
      File.write(configuration.key_file, "STATIC-KEY")

      token_plugin("static-keep", "tok-1")
      plugin = File.join(tmpdir, "static-keep")
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      expect(configuration.api_key["BearerToken"]).to eq("Bearer tok-1")
      expect(configuration.cert_file).to eq(File.join(tmpdir, "static-client.crt"))
      expect(File.read(configuration.cert_file)).to eq("STATIC-CERT")
    end

    it "drops the cached credential on 401 so the next request re-executes the plugin" do
      counter = File.join(tmpdir, "runs-401")
      plugin = write_plugin("on-401", <<~SCRIPT)
        #!/bin/sh
        n=$(cat #{counter} 2>/dev/null || echo 0)
        n=$(( n + 1 ))
        echo "$n" > #{counter}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"run-'"$n"'"}}'
      SCRIPT
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)
      expect(configuration.api_key["BearerToken"]).to eq("Bearer run-1")

      provider.handle_unauthorized
      provider.refresh_if_needed!

      expect(configuration.api_key["BearerToken"]).to eq("Bearer run-2")
      expect(File.read(counter).to_i).to eq(2)
    end
  end

  describe "ApiClient response hooks" do
    FakeStatus = Struct.new(:code)

    it "invalidates the exec credential provider when a request completes with 401" do
      provider = instance_double(Kubernetes::ExecCredential)
      expect(provider).to receive(:handle_unauthorized)
      configuration.exec_credential = provider
      client = Kubernetes::ApiClient.new(configuration)

      client.notify_response_status(FakeStatus.new(401))
    end

    it "does not invalidate the provider for other status codes" do
      provider = instance_double(Kubernetes::ExecCredential)
      expect(provider).not_to receive(:handle_unauthorized)
      configuration.exec_credential = provider
      client = Kubernetes::ApiClient.new(configuration)

      client.notify_response_status(FakeStatus.new(500))
    end

    it "re-executes the plugin on the next request after a 401 response" do
      counter = File.join(tmpdir, "runs-call-401")
      plugin = write_plugin("call-401", <<~SCRIPT)
        #!/bin/sh
        n=$(cat #{counter} 2>/dev/null || echo 0)
        n=$(( n + 1 ))
        echo "$n" > #{counter}
        echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"run-'"$n"'"}}'
      SCRIPT
      described_class.new(spec_for(plugin)).configure(configuration)
      configuration.scheme = "http"
      configuration.host = "k8s.example.com:8080"
      client = Kubernetes::ApiClient.new(configuration)

      stub_request(:get, "http://k8s.example.com:8080/api/v1/pods")
        .to_return(status: 401, body: { kind: "Status", code: 401 }.to_json,
                  headers: { "Content-Type" => "application/json" })
      expect do
        client.call_api(:GET, "/api/v1/pods", auth_names: ["BearerToken"])
      end.to raise_error(Kubernetes::ApiError)
      expect(File.read(counter).to_i).to eq(1)

      stub_request(:get, "http://k8s.example.com:8080/api/v1/pods")
        .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })
      client.call_api(:GET, "/api/v1/pods", auth_names: ["BearerToken"])

      expect(File.read(counter).to_i).to eq(2)
    end
  end
end
