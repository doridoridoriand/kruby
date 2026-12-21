# frozen_string_literal: true

require "spec_helper"

RSpec.describe Kubernetes::ApiClient, "patch Content-Type selection" do
  let(:config) { Kubernetes::Configuration.new }
  let(:api_client) { Kubernetes::ApiClient.new(config) }

  describe "#select_header_content_type" do
    it "prefers strategic merge patch for typed resource operations" do
      expect(api_client.select_header_content_type([
        "application/json-patch+json",
        "application/merge-patch+json",
        "application/strategic-merge-patch+json",
        "application/apply-patch+yaml",
        "application/apply-patch+cbor"
      ])).to eq("application/strategic-merge-patch+json")
    end

    it "falls back to merge patch for custom objects without schema knowledge" do
      expect(api_client.select_header_content_type([
        "application/json-patch+json",
        "application/merge-patch+json"
      ])).to eq("application/merge-patch+json")
    end

    it "keeps non-patch JSON selection unchanged" do
      expect(api_client.select_header_content_type(["application/json"])).to eq("application/json")
      expect(api_client.select_header_content_type(["application/yaml", "application/json"])).to eq("application/json")
    end

    it "returns application/json for empty or nil lists" do
      expect(api_client.select_header_content_type([])).to eq("application/json")
      expect(api_client.select_header_content_type(nil)).to eq("application/json")
    end
  end

  describe "#build_request patch reconciliation" do
    let(:typed_patch_content_types) do
      [
        "application/json-patch+json",
        "application/merge-patch+json",
        "application/strategic-merge-patch+json",
        "application/apply-patch+yaml",
        "application/apply-patch+cbor"
      ]
    end
    let(:custom_patch_content_types) { ["application/json-patch+json", "application/merge-patch+json"] }

    def build_patch_request(content_types, body, extra_opts = {})
      opts = {
        header_params: {
          "Accept" => "application/json",
          "Content-Type" => api_client.select_header_content_type(content_types)
        },
        body: api_client.object_to_http_body(body),
        auth_names: ["BearerToken"]
      }.merge(extra_opts)
      api_client.build_request(:patch, "/api/v1/namespaces/default/pods/nginx", opts)
    end

    it "sends a partial object as strategic merge patch (kubectl semantics)" do
      request = build_patch_request(typed_patch_content_types, { spec: { restartPolicy: "Always" } })

      expect(request.options[:headers]["Content-Type"]).to eq("application/strategic-merge-patch+json")
    end

    it "sends a JSON patch document as application/json-patch+json" do
      request = build_patch_request(typed_patch_content_types, [{ op: "replace", path: "/spec/restartPolicy", value: "Always" }])

      expect(request.options[:headers]["Content-Type"]).to eq("application/json-patch+json")
    end

    it "sends custom object patches as merge patch by default" do
      request = build_patch_request(custom_patch_content_types, { spec: { replicas: 3 } })

      expect(request.options[:headers]["Content-Type"]).to eq("application/merge-patch+json")
    end

    it "honors an explicit :content_type option for server-side apply" do
      request = build_patch_request(
        typed_patch_content_types,
        { spec: { containers: [{ name: "nginx", image: "nginx:1.16" }] } },
        content_type: "application/apply-patch+yaml"
      )

      expect(request.options[:headers]["Content-Type"]).to eq("application/apply-patch+yaml")
    end

    it "honors an explicit :content_type option over body reconciliation" do
      request = build_patch_request(
        typed_patch_content_types,
        [{ op: "replace", path: "/spec/restartPolicy", value: "Always" }],
        content_type: "application/merge-patch+json"
      )

      expect(request.options[:headers]["Content-Type"]).to eq("application/merge-patch+json")
    end

    it "falls back to body reconciliation when :content_type is nil" do
      request = build_patch_request(
        typed_patch_content_types,
        [{ op: "replace", path: "/spec/restartPolicy", value: "Always" }],
        content_type: nil
      )

      expect(request.options[:headers]["Content-Type"]).to eq("application/json-patch+json")
    end

    it "treats a JSON patch string with leading whitespace as a JSON patch document" do
      request = api_client.build_request(
        :patch,
        "/api/v1/namespaces/default/pods/nginx",
        header_params: {
          "Accept" => "application/json",
          "Content-Type" => api_client.select_header_content_type(typed_patch_content_types)
        },
        body: "\n  [{\"op\":\"remove\",\"path\":\"/metadata/labels/x\"}]",
        auth_names: ["BearerToken"]
      )

      expect(request.options[:headers]["Content-Type"]).to eq("application/json-patch+json")
    end

    it "treats a raw Array body as a JSON patch document" do
      request = api_client.build_request(
        :patch,
        "/api/v1/namespaces/default/pods/nginx",
        header_params: {
          "Accept" => "application/json",
          "Content-Type" => api_client.select_header_content_type(typed_patch_content_types)
        },
        body: [{ "op" => "remove", "path" => "/metadata/labels/x" }],
        auth_names: ["BearerToken"]
      )

      expect(request.options[:headers]["Content-Type"]).to eq("application/json-patch+json")
      expect(request.options[:body]).to eq([{ "op" => "remove", "path" => "/metadata/labels/x" }].to_json)
    end

    it "leaves non-patch requests untouched" do
      opts = {
        header_params: { "Content-Type" => "application/json" },
        body: api_client.object_to_http_body({ metadata: { name: "nginx" } }),
        auth_names: ["BearerToken"]
      }
      request = api_client.build_request(:post, "/api/v1/namespaces/default/pods", opts)

      expect(request.options[:headers]["Content-Type"]).to eq("application/json")
    end
  end

  describe "generated patch operations" do
    before do
      require "kubernetes"
    end

    let(:api) { Kubernetes::CoreV1Api.new(Kubernetes::ApiClient.new(config)) }

    def stub_run_and_capture
      requests = []
      response = instance_double(Typhoeus::Response,
                                 success?: true,
                                 code: 200,
                                 headers: { "Content-Type" => "application/json" },
                                 body: "{}")
      request = instance_double(Typhoeus::Request, run: response)
      allow(Typhoeus::Request).to receive(:new).and_wrap_original do |_original, *args|
        requests << args[1]
        request
      end
      requests
    end

    it "defaults to strategic merge patch for a partial object" do
      requests = stub_run_and_capture

      api.patch_namespaced_pod("nginx", "default", { "spec" => { "restartPolicy" => "Always" } })

      expect(requests).not_to be_empty
      expect(requests.last[:headers]["Content-Type"]).to eq("application/strategic-merge-patch+json")
    end

    it "uses JSON patch for RFC 6902 documents" do
      requests = stub_run_and_capture

      api.patch_namespaced_pod("nginx", "default", [{ "op" => "replace", "path" => "/spec/restartPolicy", "value" => "Always" }])

      expect(requests.last[:headers]["Content-Type"]).to eq("application/json-patch+json")
    end

    it "supports server-side apply via :content_type" do
      requests = stub_run_and_capture

      api.patch_namespaced_pod(
        "nginx",
        "default",
        { "spec" => { "containers" => [{ "name" => "nginx", "image" => "nginx:1.16" }] } },
        field_manager: "kruby-ssa",
        content_type: "application/apply-patch+yaml"
      )

      expect(requests.last[:headers]["Content-Type"]).to eq("application/apply-patch+yaml")
    end
  end
end
