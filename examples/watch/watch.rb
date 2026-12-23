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

require "kruby"
require "pp"

config = Kubernetes::Configuration.default_config
Kubernetes.load_kube_config(ENV["KUBECONFIG"], client_configuration: config)
client = Kubernetes::ApiClient.new(config)

core_api = Kubernetes::CoreV1Api.new(client)
watch = Kubernetes::Watch.new(client)

Signal.trap("INT") { exit!(0) }
Signal.trap("TERM") { exit!(0) }

puts "Watching pods in the default namespace. Press Ctrl+C to stop."

# Watch a resource through a generated list operation: the resource path,
# query parameters (label selectors etc.) and bookmarks are handled for you.
# - resume: true (default) reconnects from the last resourceVersion on any
#   connection loss, including BOOKMARK events.
# - deserialize: true builds the item model (V1Pod) for each event; ERROR
#   events keep their raw Status Hash (they carry no Pod payload).
watch.stream(core_api, :list_namespaced_pod, "default", deserialize: true) do |event|
  if event["type"] == "ERROR"
    puts "ERROR #{event['object'].inspect}"
    next
  end

  puts "#{event['type']} #{event['object'].metadata.name}"
end

# For advanced cases the raw-path API is still available:
#
#   watch.connect("/api/v1/namespaces?timeoutSeconds=10") do |obj|
#     pp obj
#   end
