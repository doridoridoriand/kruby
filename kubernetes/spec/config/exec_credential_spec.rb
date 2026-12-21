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

  def token_plugin(name, token_expr, expiry: nil)
    expiry_field = expiry ? %(\\"expirationTimestamp\\":\\"#{expiry}\\",) : ""
    script = <<~SCRIPT
      #!/bin/sh
      printf '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{#{expiry_field}\\"token\\":\\"#{token_expr}\\"}}\\n'
    SCRIPT
    write_plugin(name, script)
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
      script = <<~SCRIPT
        #!/bin/sh
        printf '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"clientCertificateData":"CERT-PEM","clientKeyData":"KEY-PEM"}}\\n'
      SCRIPT
      plugin = write_plugin("cert", script)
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
      script = <<~SCRIPT
        #!/bin/sh
        printf '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"%s"}}\\n' "$KRUBY_EXEC_CREDENTIAL_SPEC_PARENT-$KUBECFG_ENV"
      SCRIPT
      plugin = write_plugin("envplugin", script)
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
      expiry_field = expiry ? '\\"expirationTimestamp\\":\\"' + expiry + '\\",' : ""
      script = <<~SCRIPT
        #!/bin/sh
        if [ -f #{marker_a} ]; then
          TOKEN=tok-2
          touch #{marker_b}
        else
          TOKEN=tok-1
          touch #{marker_a}
        fi
        printf '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{#{expiry_field}\\"token\\":\\"%s\\"}}\\n' "$TOKEN"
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

    it "refreshes through the configuration hook before building a request" do
      expired = (Time.now - 60).utc.iso8601
      marker_a = File.join(tmpdir, "marker-a3")
      marker_b = File.join(tmpdir, "marker-b3")
      plugin = counting_plugin("hook", marker_a, marker_b, expiry: expired)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      expect(configuration.api_key_with_prefix("BearerToken")).to eq("Bearer tok-2")
    end

    it "propagates plugin failures during refresh" do
      expired = (Time.now - 60).utc.iso8601
      ran_once = File.join(tmpdir, "ran-once")
      script = <<~SCRIPT
        #!/bin/sh
        if [ -f #{ran_once} ]; then
          echo 'refresh failed' >&2
          exit 9
        fi
        touch #{ran_once}
        printf '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"expirationTimestamp":"#{expired}","token":"tok-1"}}\\n'
      SCRIPT
      plugin = write_plugin("once-then-fail", script)
      provider = described_class.new(spec_for(plugin))
      provider.configure(configuration)

      expect do
        provider.refresh_if_needed!
      end.to raise_error(Kubernetes::ConfigError, /exited with status 9/)
    end
  end
end
