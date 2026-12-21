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
    # server errors, with exponential backoff. Consecutive failures are
    # bounded by MAX_RECONNECT_ATTEMPTS; a stream that delivered events resets
    # the failure budget, so long-lived watches survive intermittent errors.
    # Non-retriable HTTP errors (4xx other than 429) end the watch and return
    # the response.
    def connect(path, resource_version = nil, resume: false, &_block)
      current_resource_version = resource_version
      failure_attempts = 0

      loop do
        reconnect_requested = false
        opts = { auth_names: ['BearerToken'] }
        url = make_url(path, current_resource_version)
        request = @client.build_request('GET', url, opts)
        last = ''
        events_yielded = 0

        process_event = lambda do |part|
          return if part.nil? || part.strip.empty?

          event = parse_event(part)
          return unless event

          if watch_reset_event?(event)
            current_resource_version = nil
            reconnect_requested = true
            next
          end

          current_resource_version = extract_resource_version(event) || current_resource_version
          events_yielded += 1
          yield event
        end

        request.on_body do |chunk|
          last, pieces = split_lines(last, chunk)
          pieces.each { |part| process_event.call(part) }
        end

        request.on_complete do |_response|
          process_event.call(last)
          last = ''
        end

        response = request.run
        reason = reconnect_reason(response, reconnect_requested, resume: resume)
        return response unless reason

        if reason == :resume
          sleep reconnect_backoff_seconds(0)
        else
          if failure_attempts >= MAX_RECONNECT_ATTEMPTS
            raise_terminal_watch_error(response, reconnect_requested ? :reset : reason)
          end

          failure_attempts += 1
          sleep reconnect_backoff_seconds(failure_attempts - 1) if reason != :reset
        end

        failure_attempts = 0 if resume && response && response.code.to_i.between?(200, 299) && events_yielded.positive?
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

    def reconnect_reason(response, reconnect_requested, resume:)
      return :reset if reconnect_requested
      return nil unless response

      code = response.code.to_i
      return :transport if response.timed_out? || code.zero?
      return nil unless resume

      if code.between?(500, 599) || code == 429
        :server_error
      elsif code.between?(200, 299)
        :resume
      end
    end

    def reconnect_backoff_seconds(reconnect_attempt)
      RECONNECT_BACKOFF_SECONDS * (2**reconnect_attempt)
    end

    def raise_terminal_watch_error(response, reconnect_reason)
      if reconnect_reason == :reset
        raise ApiError.new(code: 410, message: 'Watch resource version expired')
      elsif reconnect_reason == :server_error
        raise ApiError.new(code: response.code, response_headers: response.headers,
                           response_body: response.body), response.status_message
      elsif response&.timed_out?
        raise ApiError.new('Watch connection timed out')
      elsif response && response.code.to_i.zero?
        raise ApiError.new(code: 0, message: response.return_message)
      end
    end
  end
end
