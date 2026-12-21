# Copyright 2019 The Kubernetes Authors.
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

require 'json'
require 'uri'

# The Kubernetes module encapsulates the Kubernetes client for Ruby
module Kubernetes
  # The Watch class provides the ability to watch a specific resource for
  # updates.
  class Watch
    MAX_RECONNECT_ATTEMPTS = 3
    RECONNECT_BACKOFF_SECONDS = 1.0

    # Carries the request plan captured from a generated list operation:
    # the resource path, query parameters and the response type.
    RequestPlan = Struct.new(:http_method, :path, :query_params, :return_type, keyword_init: true)

    # Raised by the capturing probe client once a generated operation has
    # built its request, before any HTTP traffic happens.
    class RequestCaptured < StandardError
      attr_reader :plan

      def initialize(plan)
        @plan = plan
        super('watch request plan captured')
      end
    end

    def initialize(client)
      @client = client
    end

    def make_url(path, resource_version)
      uri = URI.parse(path)
      query = URI.decode_www_form(uri.query || '').to_h
      query['watch'] = 'true'
      query['resourceVersion'] = resource_version if resource_version
      query_string = query.map { |k, v| "#{URI.encode_www_form_component(k).gsub('+', '%20')}=#{URI.encode_www_form_component(v).gsub('+', '%20')}" }.join('&')
      "#{uri.path}?#{query_string}"
    end

    # Connects to a watch endpoint and yields every event.
    #
    # With resume: false (default) the connection is retried on transport
    # failures and 410 Gone events only, and the final response is returned
    # once the stream ends — the pre-existing behavior.
    #
    # With resume: true the watch reconnects from the last observed
    # resourceVersion (including BOOKMARK events) after clean stream ends and
    # server errors, with exponential backoff. Retry-After hints from the
    # server (header or Status body) are honored as a lower bound on the
    # delay. Consecutive failures are bounded by MAX_RECONNECT_ATTEMPTS; a
    # stream that delivered events resets the failure budget before the limit
    # is enforced, so long-lived watches survive intermittent errors. ERROR
    # events do not count as progress: retryable ones (429/5xx) consume the
    # failure budget and non-retryable ones end the watch with an ApiError.
    # Non-retriable HTTP errors (4xx other than 429) end the watch and return
    # the response.
    #
    # Resumption semantics: the watch resumes from the resourceVersion of the
    # last delivered event. Without an initial list checkpoint, a stream that
    # is interrupted mid initial-snapshot (before the first bookmark or list
    # state) may skip events not yet delivered; for full consistency combine
    # a list call with a watch from the listed resourceVersion (this is what
    # the informer builds on).
    def connect(path, resource_version = nil, resume: false, &_block)
      current_resource_version = resource_version
      failure_attempts = 0

      loop do
        reconnect_requested = false
        error_events = []
        opts = { auth_names: ['BearerToken'] }
        url = make_url(path, current_resource_version)
        request = @client.build_request('GET', url, opts)
        last = ''
        error_chunks = +''
        events_yielded = 0

        # Only dispatch body content for watch streams: error responses
        # (4xx/5xx) carry a Status document that is not an event. Transport
        # failures (code 0) may have delivered real bytes before failing, so
        # their body content is still processed.
        streaming = true
        request.on_headers do |response|
          code = response.code.to_i
          streaming = code.zero? || code.between?(200, 299)
        end

        process_event = lambda do |part|
          return if part.nil? || part.strip.empty?
          return unless streaming

          event = parse_event(part)
          return unless event

          if watch_reset_event?(event)
            current_resource_version = nil
            reconnect_requested = true
            next
          end

          if event['type'] == 'ERROR'
            error_events << event
            yield event
            next
          end

          current_resource_version = extract_resource_version(event) || current_resource_version
          events_yielded += 1
          yield event
        end

        request.on_body do |chunk|
          error_chunks << chunk unless streaming
          last, pieces = split_lines(last, chunk)
          pieces.each { |part| process_event.call(part) }
        end

        request.on_complete do |_response|
          process_event.call(last)
          last = ''
        end

        response = request.run
        reason = reconnect_reason(response, reconnect_requested, resume: resume, error_events: error_events)
        return response unless reason

        # Non-retryable ERROR events (other than the 410 reset above) end the
        # watch immediately instead of entering the retry loop.
        raise_terminal_watch_error(response, reason, error_events) if reason == :terminal_error

        # A stream that delivered real events (not ERROR ones) made progress:
        # reset the failure budget before enforcing the retry limit. The
        # budget reset only applies in resume mode; with resume: false the
        # three-reconnect exhaustion behaves as before.
        failure_attempts = 0 if resume && events_yielded.positive?

        if reason == :resume
          sleep retry_after_seconds(response, reconnect_backoff_seconds(0), error_chunks)
        else
          if failure_attempts >= MAX_RECONNECT_ATTEMPTS
            raise_terminal_watch_error(response, reconnect_requested ? :reset : reason, error_events, error_chunks)
          end

          failure_attempts += 1
          sleep retry_after_seconds(response, reconnect_backoff_seconds(failure_attempts - 1), error_chunks) if reason != :reset
        end
      end
    end

    # Watches a resource using a generated list operation instead of a
    # hand-built path.
    #
    #   watch.stream(CoreV1Api.new(client), :list_namespaced_pod, "default",
    #                label_selector: "app=nginx") do |event|
    #     event["type"]    # ADDED / MODIFIED / DELETED / BOOKMARK / ERROR
    #     event["object"]  # V1Pod with deserialize: true, Hash otherwise
    #   end
    #
    # Options beyond the generated operation's parameters:
    # - resume: auto-resume from the last resourceVersion (default true)
    # - deserialize: build the item model for each event (default false)
    # - watch_resource_version: explicit initial resourceVersion override
    #
    # Bookmarks are requested by default (allowWatchBookmarks=true) so
    # resumption stays anchored while the stream is idle.
    def stream(api, method_name, *args, **opts, &block)
      resume = opts.fetch(:resume, true)
      deserialize = opts.fetch(:deserialize, false)
      watch_resource_version = opts[:watch_resource_version]
      list_opts = opts.except(:resume, :deserialize, :watch_resource_version)

      plan = request_plan(api, method_name, *args, **list_opts)
      unless plan.http_method.to_s.casecmp('GET').zero?
        raise ArgumentError, "watch.stream requires a GET list operation, got #{plan.http_method.inspect}"
      end

      query = plan.query_params.dup
      query[:watch] = true
      query[:allowWatchBookmarks] = true unless query.key?(:allowWatchBookmarks)
      # The initial resourceVersion is passed only through connect's argument
      # so a 410 reset can clear it; leaving it embedded in the URL would
      # request the same expired version on every reset. The delete runs
      # unconditionally before the override so a list operation's
      # resource_version kwarg can never linger next to watch_resource_version.
      initial_resource_version = query.delete(:'resourceVersion')
      initial_resource_version = watch_resource_version if watch_resource_version

      connect(build_watch_url(plan.path, query), initial_resource_version, resume: resume) do |event|
        block.call(present_event(event, plan, deserialize: deserialize))
      end
    end

    def split_lines(last, chunk)
      data = chunk
      data = last + '' + data

      ix = data.rindex("\n")
      return [data, []] unless ix

      complete = data[0..ix]
      last = data[(ix + 1)..data.length]
      [last, complete.split(/\n/)]
    end

    private

    # Runs the generated list operation against a capturing API client to
    # obtain the request plan (resource path, query parameters and response
    # type) without performing any HTTP traffic. A duplicate instance is
    # probed so concurrent operations on the caller's API object are never
    # affected.
    def request_plan(api, method_name, *args, **opts)
      api_instance = api.is_a?(Class) ? api.new(@client) : api.dup
      unless api_instance.respond_to?(:api_client)
        raise ArgumentError, 'watch.stream requires a generated API instance or class'
      end

      api_instance.api_client = self.class.probe_client(api_instance.api_client.config)
      api_instance.public_send(method_name, *args, **opts)
    rescue RequestCaptured => e
      e.plan
    end

    # A subclass of ApiClient whose call_api never performs HTTP traffic; it
    # records the request plan and unwinds via RequestCaptured.
    def self.probe_client(config)
      @probe_client_class ||= Class.new(Kubernetes::ApiClient) do
        def call_api(http_method, path, opts = {})
          raise Kubernetes::Watch::RequestCaptured.new(
            Kubernetes::Watch::RequestPlan.new(
              http_method: http_method,
              path: path,
              query_params: opts[:query_params] || {},
              return_type: opts[:return_type]
            )
          )
        end
      end
      @probe_client_class.new(config)
    end

    def build_watch_url(path, query)
      return path if query.empty?

      "#{path}?#{query.map { |k, v| "#{encode_query_component(k)}=#{encode_query_component(v)}" }.join('&')}"
    end

    def encode_query_component(value)
      encoded = URI.encode_www_form_component(value.is_a?(Array) ? value.join(',') : value.to_s)
      encoded.gsub('+', '%20')
    end

    # Wraps a raw watch event for the stream API. The object is deserialized
    # into the item model of the list operation (e.g. V1PodList -> V1Pod) when
    # requested; ERROR events stay raw Hashes since their object is a Status.
    def present_event(event, plan, deserialize: false)
      object = event['object']
      object = deserialize_event_object(object, plan) if deserialize && event['type'] != 'ERROR'
      { 'type' => event['type'], 'object' => object }
    end

    def deserialize_event_object(object, plan)
      return object unless object.is_a?(Hash)

      item_type = item_type_for(plan)
      return object unless item_type

      fake_response = Struct.new(:body, :headers, :code).new(JSON.generate(object), { 'Content-Type' => 'application/json' }, 200)
      @client.deserialize(fake_response, item_type)
    end

    # Derives the item model type from the list return type, e.g.
    # 'V1PodList' -> 'V1Pod'. Custom objects return 'Object' and stay Hashes.
    def item_type_for(plan)
      return_type = plan.return_type
      return nil unless return_type.is_a?(String) && return_type.end_with?('List')

      item_type = return_type.sub(/List\z/, '')
      return nil unless Kubernetes.const_defined?(item_type) && Kubernetes.const_get(item_type).respond_to?(:build_from_hash)

      item_type
    rescue NameError
      nil
    end

    def parse_event(part)
      JSON.parse(part)
    rescue JSON::ParserError => e
      warn "Failed to parse watch event: #{e.message}. Raw event: #{part.inspect}"
      nil
    end

    def extract_resource_version(event)
      object = event['object']
      return nil unless object.is_a?(Hash)

      metadata = object['metadata']
      return metadata['resourceVersion'] if metadata.is_a?(Hash)

      object['resourceVersion']
    end

    def watch_reset_event?(event)
      event['type'] == 'ERROR' && event.dig('object', 'code').to_i == 410
    end

    def reconnect_reason(response, reconnect_requested, resume:, error_events: [])
      return :reset if reconnect_requested
      return nil unless response

      code = response.code.to_i
      return :transport if response.timed_out? || code.zero?
      return nil unless resume

      if code.between?(200, 299)
        # A receive failure after the headers leaves the response unsuccessful
        # with a 2xx code: treat it as a transport error, not a clean end.
        return :transport unless response.success?

        # A stream can end with ERROR events (e.g. a Status code 500) while
        # the HTTP response itself is 200: classify those accordingly.
        return :terminal_error if terminal_error_event?(error_events)
        return :server_error if retryable_error_event?(error_events)

        return :resume
      end

      return :server_error if code == 429 || code.between?(500, 599)

      nil
    end

    def status_code_of(event)
      event.dig('object', 'code')
    end

    def retryable_error_event?(error_events)
      error_events.any? do |event|
        (code = status_code_of(event)) && (code == 429 || code >= 500)
      end
    end

    def terminal_error_event?(error_events)
      error_events.any? do |event|
        (code = status_code_of(event)) && code != 429 && code < 500
      end
    end

    def retryable_error_events(error_events)
      error_events.find { |event| retryable_error_event?([event]) }
    end

    def terminal_error_events(error_events)
      error_events.find { |event| terminal_error_event?([event]) }
    end

    # Honors server-provided Retry-After hints (header or Status body) as a
    # lower bound on the reconnect delay, mirroring ApiClient#retry_interval_seconds.
    # Typhoeus leaves response.body empty when an on_body callback consumed
    # the stream, so the non-streaming error chunks are passed in for the
    # Status-body hint.
    def retry_after_seconds(response, fallback_seconds, error_body = nil)
      hint = response_retry_after(response, error_body)
      return fallback_seconds unless hint

      [fallback_seconds, hint].max
    end

    def response_retry_after(response, error_body = nil)
      return nil unless response.respond_to?(:headers)

      headers = response.headers || {}
      header_value = headers['Retry-After'] || headers['retry-after']
      hint = header_value.to_s.match?(/\A\d+\z/) ? header_value.to_i : nil
      hint || status_retry_after(response_body_for(response, error_body))
    end

    def response_body_for(response, error_body)
      body = response.respond_to?(:body) ? response.body : nil
      return error_body if (body.nil? || body.empty?) && error_body

      body
    end

    def status_retry_after(body)
      return nil if body.nil? || body.empty?

      status = JSON.parse(body)
      retry_after = status.dig('details', 'retryAfterSeconds') if status.is_a?(Hash)
      retry_after && retry_after.to_s.match?(/\A\d+\z/) ? retry_after.to_i : nil
    rescue JSON::ParserError
      nil
    end

    def reconnect_backoff_seconds(reconnect_attempt)
      RECONNECT_BACKOFF_SECONDS * (2**reconnect_attempt)
    end

    def raise_terminal_watch_error(response, reconnect_reason, error_events = [], error_body = nil)
      if reconnect_reason == :reset
        raise ApiError.new(code: 410, message: 'Watch resource version expired')
      elsif reconnect_reason == :terminal_error
        event = terminal_error_events(error_events)
        raise ApiError.new(code: status_code_of(event), response_body: JSON.generate(event['object']),
                           message: event.dig('object', 'message') || 'Watch received an ERROR event')
      elsif reconnect_reason == :server_error
        if (event = retryable_error_events(error_events))
          raise ApiError.new(code: status_code_of(event), response_body: JSON.generate(event['object']),
                             message: event.dig('object', 'message') || 'Watch received an ERROR event')
        end
        raise ApiError.new(code: response.code, response_headers: response.headers,
                           response_body: response_body_for(response, error_body)), response.status_message
      elsif response.timed_out?
        raise ApiError.new('Watch connection timed out')
      elsif response.code.to_i.zero?
        raise ApiError.new(code: 0, message: response.return_message)
      else
        # Post-header receive failures can retain a 2xx code: raise a
        # transport-style ApiError for the retry budget exhaustion too.
        raise ApiError.new(code: response.code, response_headers: response.headers,
                           response_body: response_body_for(response, error_body)), response.status_message
      end
    end
  end
end
