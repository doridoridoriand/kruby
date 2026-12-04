# Changelog

All notable changes to `kruby` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Release tags use the format `v<version>` (for example `v1.36.0.1`), and the matching `## [<version>]` section in this file is published as the GitHub Release body.
Historical releases published before this file was introduced are summarized as a baseline entry instead of being reconstructed commit-by-commit.

## [1.36.7.1] - 2026-12-04

### Changed

- Verified Kubernetes v1.36.7 compatibility; the upstream OpenAPI spec is byte-identical across v1.36.5, v1.36.6, and v1.36.7 (`api/openapi-spec` shows zero changed files between v1.36.5 and v1.36.7), so the generated client is unchanged.
- Updated the nightly E2E workflow to install `kubectl` v1.36.7.
- Updated release metadata for client version `1.36.7.1`.
- The Kind-backed E2E node image pin stays at v1.36.4 until `kindest/node:v1.36.7` is published by a kind release.

## [1.36.5.3] - 2026-12-04

### Security

- Bumped the development dependency `addressable` from 2.9.1 to 2.10.0 in `kubernetes/Gemfile.lock` to clear 14 Dependabot security alerts (6 medium, 8 low; every advisory range ends at 2.9.2). `addressable` is only reachable through the test-only `webmock` dependency, so the gem's runtime path is unaffected.
- Bumped the transitive dependency `public_suffix` from 7.0.5 to 7.1.0 as a consequence of the `addressable` resolution.

### Changed

- Updated release metadata for client version `1.36.5.3`.

## [1.36.5.2] - 2026-10-17

### Added

- Added Ruby 4.0 support: `logger` is now declared as a runtime dependency, because Ruby 4.0 promoted `logger` from a default gem to a bundled gem, which made `require 'logger'` fail under Bundler on Ruby 4.0.
- Added Ruby 4.0 to the CI test matrix.

### Changed

- Updated release metadata for client version `1.36.5.2`.

## [Unreleased]

- Nothing yet.

## [1.36.5.1] - 2026-10-03

### Changed

- Verified Kubernetes v1.36.5 compatibility; upstream OpenAPI API paths and definitions are unchanged from v1.36.1 (v1.36.0 through v1.36.5 publish byte-identical OpenAPI specs).
- Updated the nightly E2E workflow to install `kubectl` v1.36.5.
- Updated release metadata for client version `1.36.5.1`.
- The Kind-backed E2E node image pin stays at v1.36.4 until `kindest/node:v1.36.5` is published by a kind release.

## [1.36.4.1] - 2026-09-20

### Changed

- Verified Kubernetes v1.36.4 compatibility; upstream OpenAPI API paths and definitions are unchanged from v1.36.1.
- Updated the Kind-backed E2E node image pins to the latest published patch releases for Kubernetes 1.34 (v1.34.11), 1.35 (v1.35.8), and 1.36 (v1.36.4).
- Updated the nightly E2E workflow to install `kubectl` v1.36.4.
- Updated release metadata for client version `1.36.4.1`.

## [1.36.2.1] - 2026-07-22

### Changed

- Verified Kubernetes v1.36.2 compatibility; upstream OpenAPI API paths and definitions are unchanged from v1.36.1.
- Updated release metadata for client version `1.36.2.1`.

## [1.36.1.1] - 2026-06-27

### Changed

- Updated the Kind-backed E2E node image pins to the latest published patch releases for Kubernetes 1.33, 1.34, and 1.35.
- Updated the nightly E2E workflow to install `kubectl` v1.36.2.

### Fixed

- Verified the nightly E2E workflow's `kubectl` download against the published sha256 before installation.
- Hardened the cluster manager E2E spec so custom `kind_bin` overrides are exercised explicitly.

## [1.36.0.4] - 2026-06-22

### Added

- Added configurable retry settings to `Kubernetes::ApiClient` for transient request failures.
- Added example scripts for Deployments, Services, ConfigMaps, Secrets, Events, CronJobs, HorizontalPodAutoscalers, StatefulSets, NetworkPolicies, RBAC, PersistentVolumeClaims, Ingresses, custom objects, dry-run requests, label selectors, and multi-watch flows.

### Changed

- Refined the example suite with cleaner CRUD pacing and more reliable logs/watch walkthroughs.

### Fixed

- Hardened `Kubernetes::Watch` so malformed events are skipped with a warning and callback-raised `JSON::ParserError` exceptions remain visible to callers.
- Made `Kubernetes::Configuration.default`, `Kubernetes::ApiClient.default`, and kubeconfig-backed temporary file caching safer for multi-threaded callers.

## [1.36.0.3] - 2026-06-07

### Added

- Added a RubyGems publish script and Rake tasks to validate, build, package-check, and push release gems with MFA support.
- Added an E2E coverage gate with exclusion policy, a CI coverage integrity gate, and a nightly multi-version Kind E2E matrix.
- Added model serialization smoke coverage for all generated models.
- Expanded Kind-backed E2E coverage for Core, Apps, Batch, ConfigMap delete collection, CustomObjects, networking.k8s.io, and storage.k8s.io resources.
- Added unit coverage for ApiClient, Configuration, Watch, release publish guards, and kubeconfig path handling.

### Changed

- Updated Japanese documentation metadata and release checklist for Kubernetes 1.36/client 1.36.
- Synced E2E coverage inventory and policy data with the expanded Kind coverage set.
- Hardened E2E factories and API discovery support for full-mode Kind runs.

### Fixed

- Honored kubeconfig TLS verification settings when configuring SSL.
- Resolved relative kubeconfig paths for certificate authorities, client certificates, client keys, and token files against the kubeconfig file directory.
- Preserved existing query parameters and percent-encoded resource versions when constructing Watch URLs.
- Kept in-cluster token refresh compatible with `api_key_with_prefix` alias arguments.
- Avoided mutating server URL templates while substituting server variables and accepted string or symbol variable keys.

## [1.36.0.2] - 2026-05-28

### Added

- Added GitHub Actions CI for Ruby 3.3 and 3.4 with gem build verification.
- Added broad Kind-backed E2E coverage across core/v1, apps/v1, RBAC, networking.k8s.io, storage.k8s.io, autoscaling, policy, coordination.k8s.io, and scheduling.k8s.io API resources.
- Added model serialization/deserialization coverage and unit coverage for version, configuration loading, ConfigError, and ApiError behavior.

### Changed

- Expanded the E2E support layer with reusable target registration, factories, execution mapping, resource cleanup, failure artifacts, and validation documentation.
- Hardened release and CI workflows by pinning GitHub Actions and disabling persisted checkout credentials.

### Fixed

- Preserved string messages passed to `Kubernetes::ApiError.new`, so `#message` returns the caller-provided message.

## [1.36.0.1] - 2026-05-25

### Added

- Added support for Kubernetes 1.36 by regenerating the client from Kubernetes OpenAPI `release-1.36`.

### Changed

- Updated kruby package metadata and compatibility checks for release `1.36.0.1`.
- Deduplicated processed OpenAPI operation IDs during generation for Kubernetes 1.36.

## [1.35.0.6] - 2026-04-16

### Changed

- Updated dependency lockfiles in `kubernetes/` to include `addressable` 2.9.0 (and `public_suffix` 7.0.5), pulling in upstream ReDoS remediation.

## [1.35.0.5] - 2026-03-16

### Fixed

- Hardened `Kubernetes::Watch` so malformed watch events are skipped with a warning instead of aborting the stream.
- Preserved caller-visible `JSON::ParserError` exceptions from watch callbacks instead of swallowing them as malformed watch events.

### Changed

- Retried Kind cluster bootstrap when Docker host port allocation collides during multi-version E2E runs.

## [1.35.0.4] - 2026-03-15

### Added

- Introduced changelog-driven release tooling for validating version, tag, and release-note alignment.
- Added automated GitHub Release publication from pushed `v*` tags.

## [1.35.0.3]

### Added

- Established the first tracked changelog baseline for the community-maintained fork.
- Documented support for Ruby 3.3+ and Kind-backed E2E coverage across Kubernetes 1.31 through 1.35.

### Changed

- Continued shipping the client generated from Kubernetes OpenAPI `release-1.35`.
