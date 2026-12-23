# frozen_string_literal: true

require "spec_helper"
require "kubernetes/watch"

RSpec.describe Kubernetes::Watch, "#stream" do
  let(:config) do
    Kubernetes::Configuration.new.tap do |c|
      c.scheme = "https"
      c.host = "k8s.example.com:443"
    end
  end
  let(:client) { Kubernetes::ApiClient.new(config) }
  let(:watch) { described_class.new(client) }
  let(:core_api) { Kubernetes::CoreV1Api.new(client) }

  before do
    allow(watch).to receive(:sleep)
  end

  module Fakes
    FakeResponse = Struct.new(:code, keyword_init: true) do
      def success? = true

      def timed_out? = false
    end

    FakeWatchRequest = Struct.new(:chunks, :response, keyword_init: true) do
      def on_body(&block)
        @on_body = block
        self
      end

      def on_headers(&block)
        @on_headers = block
        self
      end

      def on_complete(&block)
        @on_complete = block
        self
      end

      def run
        @on_headers&.call(response)
        chunks.each { |chunk| @on_body.call(chunk) }
        @on_complete&.call(response)
        response
      end
    end
  end

  def pod_event(type, name, resource_version)
    "{\"type\":\"#{type}\",\"object\":{\"kind\":\"Pod\",\"apiVersion\":\"v1\"," \
      "\"metadata\":{\"name\":\"#{name}\",\"namespace\":\"default\",\"resourceVersion\":\"#{resource_version}\"}}}\n"
  end

  def bookmark_event(resource_version)
    "{\"type\":\"BOOKMARK\",\"object\":{\"kind\":\"Pod\",\"apiVersion\":\"v1\"," \
      "\"metadata\":{\"resourceVersion\":\"#{resource_version}\"}}}\n"
  end

  def query_of(url)
    URI.decode_www_form(URI.parse(url).query || "").to_h
  end

  def stub_watch_requests(*requests)
    captured = []
    allow(client).to receive(:build_request).and_wrap_original do |_original, *args|
      captured << args[1]
      requests.shift
    end
    captured
  end

  it "builds the watch URL from a generated list operation" do
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 200))
    )

    watch.stream(core_api, :list_namespaced_pod, "default", label_selector: "app=nginx", resume: false) { |_e| nil }

    url = captured.first
    expect(url).to start_with("/api/v1/namespaces/default/pods?")
    expect(query_of(url)).to include(
      "watch" => "true",
      "allowWatchBookmarks" => "true",
      "labelSelector" => "app=nginx"
    )
  end

  it "sends per-call impersonation headers with client credentials on every connection" do
    config.api_key["BearerToken"] = "Bearer test-token"
    headers = { "Impersonate-User" => "tenant-a", "Impersonate-Group" => "readers" }
    request = stub_request(:get, "https://k8s.example.com/api/v1/namespaces/default/pods")
              .with(query: { "watch" => "true", "allowWatchBookmarks" => "true" },
                    headers: headers.merge("Accept" => "application/json", "Authorization" => "Bearer test-token"))
              .to_return({ status: 503, body: "" }, { status: 403, body: "" })

    response = watch.stream(core_api, :list_namespaced_pod, "default", header_params: headers) { |_e| nil }

    expect(response.code).to eq(403)
    expect(request).to have_been_requested.twice
    expect(headers.keys).to contain_exactly("Impersonate-User", "Impersonate-Group")
    expect(client.default_headers).not_to have_key("Impersonate-User")
  end

  it "clears a string-keyed version on 410 while preserving disabled bookmarks and selectors" do
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [JSON.generate(type: "ERROR", object: { code: 410 })],
                                  response: Fakes::FakeResponse.new(code: 200)),
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 403))
    )
    query = { "resourceVersion" => "42", "allowWatchBookmarks" => false, "labelSelector" => "app=web" }

    watch.stream(core_api, :list_namespaced_pod, "default", query_params: query) { |_e| nil }

    expected = { "watch" => "true", "allowWatchBookmarks" => "false", "labelSelector" => "app=web" }
    expect(captured.map { |url| query_of(url) }).to eq([expected.merge("resourceVersion" => "42"), expected])
  end

  it "applies generated options to copies of caller-supplied parameters" do
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 403))
    )
    query = { "resourceVersion" => "42", "allowWatchBookmarks" => true }.freeze
    headers = { "Impersonate-User" => "tenant-a" }.freeze

    watch.stream(core_api, :list_namespaced_pod, "default", header_params: headers, query_params: query,
                 allow_watch_bookmarks: false, resource_version: "57", watch_resource_version: "63") { |_e| nil }

    expect(query_of(captured.first)).to include("resourceVersion" => "63", "allowWatchBookmarks" => "false")
  end

  it "yields raw Hash events by default and keeps streaming until the block stops" do
    stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [pod_event("ADDED", "nginx", "10")], response: Fakes::FakeResponse.new(code: 200))
    )

    events = []
    expect do
      watch.stream(core_api, :list_namespaced_pod, "default") do |event|
        events << event
        raise "stop-stream"
      end
    end.to raise_error("stop-stream")

    expect(events.length).to eq(1)
    expect(events.first["type"]).to eq("ADDED")
    expect(events.first["object"]).to be_a(Hash)
    expect(events.first.dig("object", "metadata", "name")).to eq("nginx")
  end

  it "deserializes events into the list item model when deserialize: true" do
    stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [pod_event("ADDED", "nginx", "10"), bookmark_event("11")], response: Fakes::FakeResponse.new(code: 200))
    )

    events = []
    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", deserialize: true) do |event|
        events << event
        raise "stop-stream" if events.length >= 2
      end
    end.to raise_error("stop-stream")

    expect(events[0]["object"]).to be_a(Kubernetes::V1Pod)
    expect(events[0]["object"].metadata.name).to eq("nginx")
    expect(events[0]["object"].metadata.resource_version).to eq("10")
    expect(events[1]["type"]).to eq("BOOKMARK")
    expect(events[1]["object"]).to be_a(Kubernetes::V1Pod)
  end

  it "leaves ERROR events as raw Hashes even with deserialize: true" do
    error_event = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":404,\"message\":\"gone\"}}\n"
    stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [error_event], response: Fakes::FakeResponse.new(code: 200))
    )

    events = []
    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", deserialize: true) do |event|
        events << event
        raise "stop-stream"
      end
    end.to raise_error("stop-stream")

    expect(events.first["type"]).to eq("ERROR")
    expect(events.first["object"]).to be_a(Hash)
    expect(events.first.dig("object", "code")).to eq(404)
  end

  it "honors watch_resource_version as the initial resourceVersion" do
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 200))
    )

    watch.stream(core_api, :list_namespaced_pod, "default", watch_resource_version: "42", resume: false) { |_e| nil }

    expect(query_of(captured.first)["resourceVersion"]).to eq("42")
  end

  it "clears the initial resourceVersion from the URL after a 410 reset" do
    request_one = Fakes::FakeWatchRequest.new(
      chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
      response: Fakes::FakeResponse.new(code: 200)
    )
    request_two = Fakes::FakeWatchRequest.new(
      chunks: [pod_event("ADDED", "nginx", "10")],
      response: Fakes::FakeResponse.new(code: 200)
    )
    captured = stub_watch_requests(request_one, request_two)

    events = []
    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", watch_resource_version: "42") do |event|
        events << event
        raise "stop-stream" if events.length >= 1
      end
    end.to raise_error("stop-stream")

    expect(query_of(captured[0])["resourceVersion"]).to eq("42")
    expect(query_of(captured[1])).not_to include("resourceVersion")
  end

  it "uses a list operation's resource_version only as the initial watch version" do
    request_one = Fakes::FakeWatchRequest.new(
      chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
      response: Fakes::FakeResponse.new(code: 200)
    )
    request_two = Fakes::FakeWatchRequest.new(
      chunks: [pod_event("ADDED", "nginx", "10")],
      response: Fakes::FakeResponse.new(code: 200)
    )
    captured = stub_watch_requests(request_one, request_two)

    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", resource_version: "7") do |_event|
        raise "stop-stream"
      end
    end.to raise_error("stop-stream")

    expect(query_of(captured[0])["resourceVersion"]).to eq("7")
    expect(query_of(captured[1])).not_to include("resourceVersion")
  end

  it "prefers watch_resource_version and still clears the list operation's version after a reset" do
    request_one = Fakes::FakeWatchRequest.new(
      chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
      response: Fakes::FakeResponse.new(code: 200)
    )
    request_two = Fakes::FakeWatchRequest.new(
      chunks: [pod_event("ADDED", "nginx", "10")],
      response: Fakes::FakeResponse.new(code: 200)
    )
    captured = stub_watch_requests(request_one, request_two)

    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", resource_version: "7", watch_resource_version: "42") do |_event|
        raise "stop-stream"
      end
    end.to raise_error("stop-stream")

    expect(query_of(captured[0])["resourceVersion"]).to eq("42")
    expect(query_of(captured[1])).not_to include("resourceVersion")
  end

  it "probes a duplicate API instance and leaves the caller's api_client untouched" do
    original_client = core_api.api_client
    stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 200))
    )

    watch.stream(core_api, :list_namespaced_pod, "default", resume: false) { |_e| nil }

    expect(core_api.api_client).to equal(original_client)
  end

  it "raises ArgumentError for objects that are not generated API instances" do
    expect do
      watch.stream(Object.new, :some_method)
    end.to raise_error(ArgumentError, /requires a generated API instance or class/)
  end

  it "resumes from the last event resourceVersion when starting from a list checkpoint" do
    first = Fakes::FakeWatchRequest.new(chunks: [pod_event("ADDED", "nginx", "10")], response: Fakes::FakeResponse.new(code: 200))
    second = Fakes::FakeWatchRequest.new(chunks: [pod_event("MODIFIED", "nginx", "11")], response: Fakes::FakeResponse.new(code: 200))
    captured = stub_watch_requests(first, second)

    events = []
    expect do
      watch.stream(core_api, :list_namespaced_pod, "default", resource_version: "9") do |event|
        events << event.dig("object", "metadata", "resourceVersion")
        raise "stop-stream" if events.length >= 2
      end
    end.to raise_error("stop-stream")

    expect(query_of(captured[1])["resourceVersion"]).to eq("10")
    expect(events).to eq(%w[10 11])
  end

  it "accepts an API class instead of an instance" do
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 200))
    )

    watch.stream(Kubernetes::CoreV1Api, :list_namespaced_pod, "default", resume: false) { |_e| nil }

    expect(captured.first).to start_with("/api/v1/namespaces/default/pods?")
  end

  it "rejects non-GET operations" do
    expect do
      watch.stream(core_api, :create_namespaced_pod, "default", { metadata: { name: "nginx" } })
    end.to raise_error(ArgumentError, /requires a GET list operation/)
  end

  it "raises ArgumentError before any HTTP request when required parameters are missing" do
    expect do
      watch.stream(core_api, :list_namespaced_pod)
    end.to raise_error(ArgumentError, /arguments|namespace/)
  end

  it "works with CustomObjectsApi (Object return type stays a Hash)" do
    custom_api = Kubernetes::CustomObjectsApi.new(client)
    stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [pod_event("ADDED", "cron-task", "7")], response: Fakes::FakeResponse.new(code: 200))
    )

    events = []
    expect do
      watch.stream(custom_api, :list_cluster_custom_object, "example.com", "v1", "crontasks") do |event|
        events << event
        raise "stop-stream"
      end
    end.to raise_error("stop-stream")

    expect(events.first["object"]).to be_a(Hash)
    expect(events.first.dig("object", "metadata", "name")).to eq("cron-task")
  end

  it "supports custom object paths with namespaces" do
    custom_api = Kubernetes::CustomObjectsApi.new(client)
    captured = stub_watch_requests(
      Fakes::FakeWatchRequest.new(chunks: [], response: Fakes::FakeResponse.new(code: 200))
    )

    watch.stream(custom_api, :list_namespaced_custom_object, "example.com", "v1", "default", "crontasks", resume: false) { |_e| nil }

    expect(captured.first).to start_with("/apis/example.com/v1/namespaces/default/crontasks?")
    expect(query_of(captured.first)).to include("watch" => "true", "allowWatchBookmarks" => "true")
  end
end
