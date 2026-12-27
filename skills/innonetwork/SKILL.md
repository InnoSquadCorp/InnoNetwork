---
name: innonetwork
description: Implement, test, diagnose, or migrate Swift HTTP requests with InnoNetwork when a project uses it or the user requests it. Use for API definitions, encoded payloads, authentication, retry, response limits, and operation cancellation. Do not introduce InnoNetwork for unrelated networking or treat InnoStream and Protobuf companions as bundled Core features.
---

# InnoNetwork

Help the consumer use its resolved InnoNetwork API. This skill supports stable
**7.0.x** releases (`>=7.0.0, <7.1.0`). Its validated baseline is public
**7.0.0**; the reusable example validates Core JSON and buffered encoded requests
on macOS with Swift 6.2. A supported release line does not imply that every patch
has already been tested.

## Establish the consumer version

Read its manifest and applicable `Package.resolved`, then identify the actual
version, revision, linked products, traits, and toolchain. For path dependencies,
inspect that checkout and identify it as local. Do not upgrade, downgrade, or
substitute a local source without the user's task calling for that change.

- For 7.0.0, use the validated baseline in [support.json](references/support.json).
- For another stable 7.0.x patch, retain the consumer's resolved version. Check
  that patch's source and release notes for changes to the APIs, products and
  dependency constraints relevant to the task, then build and test the changed
  consumer. Do not downgrade to 7.0.0 to match the bundled fixture or describe
  the patch as already validated by this skill.
- For 6.x, do not apply these examples as they are. 6.x starts operations through
  `OperationNetworkClient`, and its handles throw `NetworkFailure`; 7.0 removed
  both. Upgrade only when the task calls for it, and follow
  [compatibility-products.md](references/compatibility-products.md).
- InnoNetwork-Stream 6.1.1 and InnoNetwork-Protobuf 6.1.1 require Core 6.1.1
  exactly. A project that uses either package cannot adopt 7.0 until that package
  publishes a release for it.
- For 7.1+, prereleases or unreleased `main`, establish the exact API before
  applying these examples; they are outside the declared stable 7.0.x range.
- For new adoption, check [dependencies and products](references/compatibility-products.md).
  Macro and Crypto version constraints still resolve when `Macros` is disabled.
- Before selecting a new patch for adoption, verify its public tag and release.
  Follow the application's dependency policy; the fixture's exact 7.0.0 pin is
  for reproducible validation.
- Documents inside the 7.0.0 tag retain pre-publication wording. The verified
  public tag and GitHub Release in the support record establish this baseline;
  neither a historical Ready statement nor this record certifies a newer release.

## Choose a workflow

| Task | Read |
| --- | --- |
| Named JSON endpoint, request client, public test doubles | [implementation.md](references/implementation.md) and [example endpoints](assets/consumer/Sources/NetworkSkillExample/Endpoints.swift) |
| Non-Codable payload, binary adapter, codec failure or limits | [encoded-requests.md](references/encoded-requests.md) |
| Operation handle, deadline, cancellation, auth or retry | [operations-resilience.md](references/operations-resilience.md) |
| Upgrade, traits, optional products, Stream or Protobuf | [compatibility-products.md](references/compatibility-products.md) |

Load only the relevant references. Start with `@APIDefinition` on an explicit
struct for named JSON APIs. Use `EncodedAPIDefinition` or `EncodedRequest` for a
custom buffered codec. A companion macro is usable only after separately
verifying that companion's released version and consumer graph.

## Preserve these contracts

- Declare authentication explicitly. Required auth fails before transport;
  weakening it to `.anonymous` is not a fix for configuration failure.
- Keep encoding deferred and inputs immutable/Sendable. One invocation reuses
  its encoded bytes across retries; another invocation encodes again.
- Keep request/response limits bounded. A codec request budget rejects after
  encoding, not before allocation; a response limit can tighten the client cap.
- `request(_:)` and operation handles throw the same `NetworkError`. Store or log
  its payload-free `NetworkErrorSummary` instead of the error itself.
  Cancellation is terminal, and recovery advice does not authorize unlimited retry.
- Use public configuration presets and test helpers. Do not copy package-only
  clocks, `@testable import InnoNetwork`, SPI transport, or compiler-host products
  into an ordinary consumer to make an example compile.

## Verify and report

Build the changed consumer and test behavior relevant to its request, failure,
retry, resource budget, or cancellation change. For this bundled fixture:

```bash
python3 scripts/validate_consumer.py --scratch-path /tmp/innonetwork-skill-validation
```

Run from this skill directory or use the helper's absolute path. It copies the
fixture, checks the complete remote lock/active graph and checkout revisions,
and tests externally with strict concurrency and warnings as errors.
It requires macOS, Python 3, Swift/Xcode, and network access for a cold cache.

Report the resolved version, changes, actual test result and limitations.
Mock transport tests are not live TLS, background restoration, device, companion
integration, AI selection, or public plugin release evidence.
