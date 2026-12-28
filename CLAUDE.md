# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Developer Guidelines

### Language Policy
- Developer is Korean.
- Respond in Korean unless explicitly requested otherwise.
- PR description always in Korean.

### Project Context
- This is a network library, not a UI framework.
- Focus on async/await patterns, thread safety, and type safety.
- Avoid UI-related considerations (main thread for UI updates, etc.).

### Root Cause First Approach
- Value fundamental problem solving.
- When addressing an issue, identify root cause before proposing changes.
- Consider network-specific issues: connectivity, timeouts, SSL, response parsing.

### Code Quality Standards
- **Type Safety**: Never use `as any`, `@ts-ignore`, or similar type suppression
- **Error Handling**: No empty catch blocks
- **Concurrency**: Use actors for shared state, make types Sendable where appropriate
- **Testing**: Write tests using Swift Testing framework

### Coding Style
- Swift 6.2 API Design Guidelines
- 4-space indentation
- Public APIs documented with `///`
- Actor-based thread safety for shared mutable state
- Protocol-based design for flexibility

### Git and Version Control
- Branch name in English
- Commit message in English
- PR description in Korean
- Run `swift test` before submitting PR
- DO NOT git add unstaged changes unless specified
- Keep commits focused and logically grouped

## Project Overview

InnoNetwork is a type-safe Swift network library with **9 runtime products** and
the compiler-host-only **InnoNetworkMacroSupport** product (published 7.0.0).
The former HLS products live in the sibling InnoNetwork-Stream package.

The repository also contains independent Android and Web/React 1.0.0
release-candidate packages under `Platforms/`. They align only the core native
session, cancellation, bounded buffering, HTTP-status, typed-client, and JSON
validation contracts. Android keeps OkHttp and optional KSP; Web keeps Fetch and
TypeScript structural typing. Do not port the full Swift surface by name or
claim remote registry publication from local package evidence.

**InnoNetwork (Core):**
- Async/await + `typed throws` (`async throws(NetworkError)`)
- Type-safe request/response via generics + `APIDefinition`
- Content types: JSON, Form URL-encoded, Multipart/Form-data, custom
- Interceptors (request/response), single-flight refresh token with explicit `SessionAuthentication`
- RFC 9110 idempotency-aware retry, circuit breaker, request coalescing
- RFC 9111 cache adapter (`rfc9111Compliant(wrapping:)`)
- Phantom-typed HTTP headers, observability/metrics/logger with redaction

**InnoNetworkAuthAWS:**
- AWS Signature Version 4 request interception
- Bounded credential and service-region configuration

**InnoNetworkDownload:**
- Background `URLSession` with restoration barrier
- Pause/resume + atomic file move + inactivity watchdog
- AsyncSequence event streams + actor-based persistence

**Sibling InnoNetwork-Stream / InnoNetworkHLS:**
- Bounded HLS playlist resolution + deterministic variant selection
- Browser-free VOD segment download and TS/fMP4 assembly
- AsyncSequence progress, completion, failure, and cancellation events

**Sibling InnoNetwork-Stream / InnoNetworkHLSLive:**
- Blocking and delta live-playlist reloads with bounded snapshot delivery
- Deterministic multivariant selection, Content Steering recovery, and DVR capture

**Sibling InnoNetwork-Stream / InnoNetworkHLSAVFoundation:**
- System-managed asset downloads, playback configuration, and metrics
- Interstitial observation and application-owned FairPlay workflows

**Sibling InnoNetwork-Stream / InnoNetworkHLSAudio:**
- Xcode 27 / Swift 6.4 decoded-PCM delivery and paced sample consumption
- Optional full-mix processing tap on supported version 27 platforms

**InnoNetworkWebSocket:**
- Lifecycle reducer state machine + heartbeat + reconnect with jitter
- RFC 6455 close-code disposition + handshake error classification

**InnoNetworkPersistentCache:**
- On-disk RFC 9111-aware cache with HMAC key normalizer
- LRU + size budgets + data protection class

**InnoNetworkOpenAPI:**
- Adapter for `swift-openapi-generator` output

**InnoNetworkTrust:**
- Public Key Pinning (SPKI/DER) — opt-in product so non-pinning apps don't pay binary cost

**InnoNetworkTestSupport:**
- Public consumer helpers: `MockURLSession`, `StubNetworkClient`, `VCRURLSession`, `WebSocketEventRecorder`
- `FaultInjection` and `TestClock` are `package`-scoped: they serve this repository's own test targets and are not part of the shipped consumer surface

**Platform:**
- Swift 6.2+ (package enforces `swiftLanguageMode(.v6)`)
- iOS 16.0+ / macOS 14.0+ / tvOS 16.0+ / watchOS 9.0+ / visionOS 1.0+
- Apple-only (intentional). Full Sendable compliance, no `@unchecked Sendable` in the runtime modules (the only occurrences live in `InnoNetworkTestSupport`'s package-scoped lock-backed test fakes)

## Development Commands

```bash
# Build
swift build

# Test
swift test --parallel

# Test with coverage (the CI coverage lane is intentionally serial)
swift test --no-parallel --enable-code-coverage

# List tests
swift test --list-tests

# Android/Web release-candidate gate
Scripts/check_cross_platform.sh

# Breaking changes against the last release must be in Scripts/api-breaks/
# (also part of Scripts/run_local_release_preflight.sh)
bash Scripts/check_api_breaking_changes.sh
```

## Module decisions and examples

Consult the [module map](docs/ContributorPatterns.md#architecture) for ownership and
the [checked examples](docs/ContributorPatterns.md#common-patterns) for endpoint macros,
client creation, downloads and interceptors. Preserve cancellation, resource
limits, trust checks, redaction and retry semantics at the affected boundary.
Keep package-scoped helpers out of consumer code.

## Testing Guidelines

- Use Swift Testing framework (`@Suite`, `@Test`)
- Tests are async-compatible
- Mock URLSession for network tests
- Test error cases and success cases
- Download tests verify state transitions
