# frozen_string_literal: true

require "spec_helper"
require "kubernetes/watch"

RSpec.describe Kubernetes::Watch do
  FakeResponse = Struct.new(:success_value, :timed_out_value, :code, :return_message, :status_message, :headers, :body,
                            keyword_init: true) do
    def success?
      success_value
    end

    def timed_out?
      timed_out_value
    end
  end

  class FakeWatchRequest
    def initialize(chunks:, response:)
      @chunks = chunks
      @response = response
    end

    def on_body(&block)
      @on_body = block
    end

    def on_headers(&block)
      @on_headers = block
    end

    def on_complete(&block)
      @on_complete = block
    end

    def run
      @on_headers.call(@response) if @on_headers
      @chunks.each { |chunk| @on_body.call(chunk) if @on_body }
      @on_complete.call(@response) if @on_complete
      @response
    end
  end

  let(:client) { instance_double(Kubernetes::ApiClient) }
  let(:watch) { described_class.new(client) }

  before do
    allow(client).to receive(:notify_response_status)
  end

  it "reconnects after a transport failure using the latest resourceVersion" do
    request_one = FakeWatchRequest.new(
      chunks: ["{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"resourceVersion\":\"10\"}}}\n"],
      response: FakeResponse.new(success_value: false, timed_out_value: false, code: 0, return_message: "Connection reset by peer")
    )
    request_two = FakeWatchRequest.new(
      chunks: ["{\"type\":\"MODIFIED\",\"object\":{\"metadata\":{\"resourceVersion\":\"11\"}}}\n"],
      response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
    )

    expect(client).to receive(:build_request)
      .with("GET", "/api/v1/pods?watch=true", auth_names: ["BearerToken"])
      .ordered
      .and_return(request_one)
    expect(watch).to receive(:sleep).with(1.0).ordered
    expect(client).to receive(:build_request)
      .with("GET", "/api/v1/pods?watch=true&resourceVersion=10", auth_names: ["BearerToken"])
      .ordered
      .and_return(request_two)

    seen_versions = []
    response = watch.connect("/api/v1/pods") do |event|
      seen_versions << event.dig("object", "metadata", "resourceVersion")
    end

    expect(response.code).to eq(200)
    expect(seen_versions).to eq(%w[10 11])
  end

  it "reconnects when the watch stream emits a 410 reset event" do
    request_one = FakeWatchRequest.new(
      chunks: [
        "{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"resourceVersion\":\"25\"}}}\n" \
        "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"
      ],
      response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
    )
    request_two = FakeWatchRequest.new(
      chunks: ["{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"resourceVersion\":\"26\"}}}\n"],
      response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
    )

    expect(client).to receive(:build_request)
      .with("GET", "/api/v1/pods?watch=true", auth_names: ["BearerToken"])
      .ordered
      .and_return(request_one)
    expect(client).to receive(:build_request)
      .with("GET", "/api/v1/pods?watch=true", auth_names: ["BearerToken"])
      .ordered
      .and_return(request_two)
    expect(watch).not_to receive(:sleep)

    seen_versions = []
    response = watch.connect("/api/v1/pods") do |event|
      seen_versions << event.dig("object", "metadata", "resourceVersion")
    end

    expect(response.code).to eq(200)
    expect(seen_versions).to eq(%w[25 26])
  end

  it "skips blank lines and flushes a final event without a trailing newline" do
    request = FakeWatchRequest.new(
      chunks: ["\n{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"resourceVersion\":\"1\"}}}\n", "{\"type\":\"MODIFIED\",\"object\":{\"metadata\":{\"resourceVersion\":\"2\"}}}"],
      response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
    )

    allow(client).to receive(:build_request).and_return(request)

    seen_versions = []
    expect do
      watch.connect("/api/v1/pods") do |event|
        seen_versions << event.dig("object", "metadata", "resourceVersion")
      end
    end.not_to output.to_stderr

    expect(seen_versions).to eq(%w[1 2])
  end

  it "assembles a watch event that arrives across multiple chunks" do
    request = FakeWatchRequest.new(
      chunks: [
        "{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"resourceVersion\":\"7\"}",
        "}}\n"
      ],
      response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
    )

    allow(client).to receive(:build_request).and_return(request)

    result = []
    watch.connect("/api/v1/pods") { |event| result << event }

    expect(result.length).to eq(1)
    expect(result.first.dig("object", "metadata", "resourceVersion")).to eq("7")
  end

  it "raises ApiError after exhausting reconnect attempts on repeated timeouts" do
    allow(client).to receive(:build_request).and_return(
      FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: true, code: 0, return_message: "timeout")),
      FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: true, code: 0, return_message: "timeout")),
      FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: true, code: 0, return_message: "timeout")),
      FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: true, code: 0, return_message: "timeout"))
    )

    expect(watch).to receive(:sleep).with(1.0).ordered
    expect(watch).to receive(:sleep).with(2.0).ordered
    expect(watch).to receive(:sleep).with(4.0).ordered

    expect do
      watch.connect("/api/v1/pods") { |_event| nil }
    end.to raise_error(Kubernetes::ApiError, /Watch connection timed out/)
  end

  it "raises ApiError after exhausting reconnect attempts on repeated 410 reset events" do
    allow(client).to receive(:build_request).and_return(
      FakeWatchRequest.new(
        chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      ),
      FakeWatchRequest.new(
        chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      ),
      FakeWatchRequest.new(
        chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      ),
      FakeWatchRequest.new(
        chunks: ["{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":410,\"message\":\"too old resource version\"}}\n"],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
    )

    expect(watch).not_to receive(:sleep)

    expect do
      watch.connect("/api/v1/pods") { |_event| nil }
    end.to raise_error(Kubernetes::ApiError) do |error|
      expect(error.code).to eq(410)
      expect(error.message).to include("Watch resource version expired")
    end
  end

  describe "resume: true" do
    def event_chunk(type, resource_version, name)
      "{\"type\":\"#{type}\",\"object\":{\"kind\":\"Pod\",\"metadata\":{\"name\":\"#{name}\",\"resourceVersion\":\"#{resource_version}\"}}}\n"
    end

    it "resumes from the last resourceVersion after a clean stream end" do
      request_one = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "10", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("MODIFIED", "11", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )

      expect(client).to receive(:build_request)
        .with("GET", "/api/v1/pods?watch=true", hash_including(auth_names: ["BearerToken"]))
        .ordered
        .and_return(request_one)
      expect(watch).to receive(:sleep).with(1.0).ordered
      expect(client).to receive(:build_request)
        .with("GET", "/api/v1/pods?watch=true&resourceVersion=10", hash_including(auth_names: ["BearerToken"]))
        .ordered
        .and_return(request_two)

      seen_versions = []
      expect do
        watch.connect("/api/v1/pods", nil, resume: true) do |event|
          seen_versions << event.dig("object", "metadata", "resourceVersion")
          raise "stop-watch" if seen_versions.length >= 2
        end
      end.to raise_error("stop-watch")

      expect(seen_versions).to eq(%w[10 11])
    end

    it "resumes from the last resourceVersion after a server error with backoff" do
      request_one = FakeWatchRequest.new(
        chunks: [],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil,
                                   status_message: "Service Unavailable")
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )

      expect(client).to receive(:build_request)
        .with("GET", "/api/v1/pods?watch=true&resourceVersion=40", hash_including(auth_names: ["BearerToken"]))
        .ordered
        .and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(1.0).ordered

      seen_versions = []
      expect do
        watch.connect("/api/v1/pods", "40", resume: true) do |event|
          seen_versions << event.dig("object", "metadata", "resourceVersion")
          raise "stop-watch"
        end
      end.to raise_error("stop-watch")

      expect(seen_versions).to eq(%w[42])
    end

    it "resets the failure budget after a stream that delivered events" do
      responses = [
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [event_chunk("ADDED", "1", "pod-1")], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [event_chunk("ADDED", "2", "pod-2")], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [event_chunk("ADDED", "3", "pod-3")], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [event_chunk("ADDED", "4", "pod-4")], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil))
      ]
      allow(client).to receive(:build_request).and_return(*responses)
      allow(watch).to receive(:sleep)

      seen_names = []
      expect do
        watch.connect("/api/v1/pods", nil, resume: true) do |event|
          seen_names << event.dig("object", "metadata", "name")
          raise "stop-watch" if seen_names.length >= 4
        end
      end.to raise_error("stop-watch")

      expect(seen_names).to eq(%w[pod-1 pod-2 pod-3 pod-4])
    end

    it "raises ApiError after MAX_RECONNECT_ATTEMPTS consecutive server errors" do
      allow(client).to receive(:build_request).and_return(
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil)),
        FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil))
      )
      expect(watch).to receive(:sleep).with(1.0).ordered
      expect(watch).to receive(:sleep).with(2.0).ordered
      expect(watch).to receive(:sleep).with(4.0).ordered

      expect do
        watch.connect("/api/v1/pods", nil, resume: true) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) do |error|
        expect(error.code).to eq(503)
      end
    end

    it "returns the response for non-retriable HTTP errors" do
      request = FakeWatchRequest.new(
        chunks: [],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 404, return_message: nil,
                                   status_message: "Not Found")
      )
      allow(client).to receive(:build_request).and_return(request)
      expect(watch).not_to receive(:sleep)

      response = watch.connect("/api/v1/pods", nil, resume: true) { |_event| nil }

      expect(response.code).to eq(404)
    end

    it "still returns the response after a clean end when resume is disabled" do
      request_one = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "10", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one)
      expect(watch).not_to receive(:sleep)

      seen = []
      response = watch.connect("/api/v1/pods", nil) do |event|
        seen << event.dig("object", "metadata", "resourceVersion")
      end

      expect(response.code).to eq(200)
      expect(seen).to eq(%w[10])
    end

    it "does not dispatch error-response bodies as watch events and resumes" do
      request_one = FakeWatchRequest.new(
        chunks: ["{\"kind\":\"Status\",\"code\":503,\"message\":\"temporarily unavailable\"}\n"],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil,
                                   status_message: "Service Unavailable")
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(1.0).ordered

      events = []
      expect do
        watch.connect("/api/v1/pods", "40", resume: true) do |_event|
          raise "stop-watch"
        end
      end.to raise_error("stop-watch")

      expect(events).to eq([])
    end

    it "honors the Retry-After header as a lower bound for the reconnect delay" do
      request_one = FakeWatchRequest.new(
        chunks: [],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 429, return_message: nil,
                                          status_message: "Too Many Requests", headers: { "Retry-After" => "30" })
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(30).ordered

      expect do
        watch.connect("/api/v1/pods", "40", resume: true) { |_event| raise "stop-watch" }
      end.to raise_error("stop-watch")
    end

    it "honors Retry-After seconds from the Status body" do
      request_one = FakeWatchRequest.new(
        chunks: [],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil,
                                          status_message: "Service Unavailable",
                                          body: "{\"kind\":\"Status\",\"details\":{\"retryAfterSeconds\":17}}")
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(17).ordered

      expect do
        watch.connect("/api/v1/pods", "40", resume: true) { |_event| raise "stop-watch" }
      end.to raise_error("stop-watch")
    end

    it "treats retryable ERROR events as server errors that consume the failure budget" do
      error_500_chunk = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":500,\"message\":\"watch error\"}}\n"
      allow(client).to receive(:build_request).and_return(
        FakeWatchRequest.new(chunks: [error_500_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [error_500_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [error_500_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)),
        FakeWatchRequest.new(chunks: [error_500_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil))
      )
      expect(watch).to receive(:sleep).with(1.0).ordered
      expect(watch).to receive(:sleep).with(2.0).ordered
      expect(watch).to receive(:sleep).with(4.0).ordered

      expect do
        watch.connect("/api/v1/pods", nil, resume: true) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) do |error|
        expect(error.code).to eq(500)
        expect(error.message).to include("watch error")
      end
    end

    it "raises ApiError for non-retryable ERROR events in resume mode" do
      error_403_chunk = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":403,\"message\":\"forbidden\"}}\n"
      allow(client).to receive(:build_request).and_return(
        FakeWatchRequest.new(chunks: [error_403_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil))
      )

      expect do
        watch.connect("/api/v1/pods", nil, resume: true) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) do |error|
        expect(error.code).to eq(403)
        expect(error.message).to include("forbidden")
      end
    end

    it "still yields ERROR events in non-resume mode" do
      error_403_chunk = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":403,\"message\":\"forbidden\"}}\n"
      allow(client).to receive(:build_request).and_return(
        FakeWatchRequest.new(chunks: [error_403_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil))
      )

      events = []
      response = watch.connect("/api/v1/pods", nil) do |event|
        events << event
      end

      expect(response.code).to eq(200)
      expect(events.dig(0, "object", "code")).to eq(403)
    end

    it "treats a post-header receive failure as a transport error in resume mode" do
      request_one = FakeWatchRequest.new(
        chunks: [],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 200, return_message: nil)
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(1.0).ordered

      expect do
        watch.connect("/api/v1/pods", "40", resume: true) { |_event| raise "stop-watch" }
      end.to raise_error("stop-watch")
    end

    it "raises immediately for non-retryable ERROR events without retrying" do
      error_403_chunk = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":403,\"message\":\"forbidden\"}}\n"
      build_calls = 0
      allow(client).to receive(:build_request) do
        build_calls += 1
        FakeWatchRequest.new(chunks: [error_403_chunk], response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil))
      end
      expect(watch).not_to receive(:sleep)

      expect do
        watch.connect("/api/v1/pods", nil, resume: true) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) do |error|
        expect(error.code).to eq(403)
        expect(build_calls).to eq(1)
      end
    end

    it "keeps the resume: false reconnect budget when streams deliver events" do
      chunks = [event_chunk("ADDED", "10", "pod-1")]
      allow(client).to receive(:build_request).and_return(
        *(4.times.map do
          FakeWatchRequest.new(chunks: chunks, response: FakeResponse.new(success_value: true, timed_out_value: false, code: 0, return_message: "connection reset"))
        end)
      )
      expect(watch).to receive(:sleep).with(1.0).ordered
      expect(watch).to receive(:sleep).with(2.0).ordered
      expect(watch).to receive(:sleep).with(4.0).ordered

      expect do
        watch.connect("/api/v1/pods", nil) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) { |error| expect(error.code).to eq(0) }
    end

    it "resets the resume failure budget when a stream delivers real events before an ERROR" do
      error_500_chunk = "{\"type\":\"ERROR\",\"object\":{\"kind\":\"Status\",\"code\":500,\"message\":\"watch error\"}}\n"
      allow(client).to receive(:build_request).and_return(
        *(4.times.map do
          FakeWatchRequest.new(
            chunks: [event_chunk("ADDED", "10", "pod-1"), error_500_chunk],
            response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
          )
        end + [FakeWatchRequest.new(
          chunks: [event_chunk("ADDED", "11", "pod-1")],
          response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
        )])
      )
      expect(watch).to receive(:sleep).with(1.0).exactly(4).times.ordered

      expect do
        watch.connect("/api/v1/pods", nil, resume: true) do |event|
          next if event["type"] == "ERROR"

          raise "stop-watch" if event.dig("object", "metadata", "resourceVersion") == "11"
        end
      end.to raise_error("stop-watch")
    end

    it "reads the Retry-After hint from the captured error body when the stream was consumed" do
      request_one = FakeWatchRequest.new(
        chunks: ["{\"kind\":\"Status\",\"details\":{\"retryAfterSeconds\":17}}\n"],
        response: FakeResponse.new(success_value: false, timed_out_value: false, code: 503, return_message: nil,
                                   status_message: "Service Unavailable")
      )
      request_two = FakeWatchRequest.new(
        chunks: [event_chunk("ADDED", "42", "pod-1")],
        response: FakeResponse.new(success_value: true, timed_out_value: false, code: 200, return_message: nil)
      )
      allow(client).to receive(:build_request).and_return(request_one, request_two)
      expect(watch).to receive(:sleep).with(17).ordered

      expect do
        watch.connect("/api/v1/pods", "40", resume: true) { |_event| raise "stop-watch" }
      end.to raise_error("stop-watch")
    end

    it "raises ApiError when a post-header failure exhausts the resume retry budget" do
      allow(client).to receive(:build_request).and_return(
        *(4.times.map do
          FakeWatchRequest.new(chunks: [], response: FakeResponse.new(success_value: false, timed_out_value: false, code: 200, return_message: nil))
        end)
      )
      expect(watch).to receive(:sleep).with(1.0).ordered
      expect(watch).to receive(:sleep).with(2.0).ordered
      expect(watch).to receive(:sleep).with(4.0).ordered

      expect do
        watch.connect("/api/v1/pods", "40", resume: true) { |_event| nil }
      end.to raise_error(Kubernetes::ApiError) { |error| expect(error.code).to eq(200) }
    end
  end
end
