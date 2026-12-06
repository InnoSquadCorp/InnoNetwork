# Benchmark Governance

`InnoNetworkBenchmarks`는 라이브러리의 핵심 hot path를 빠르게 비교하기 위한 내부 benchmark runner입니다.

## Covered Benchmarks

- `encoding/query-encoder-*` — `URLQueryEncoder` hot path (snake-case 변환 포함).
- `events/task-event-*` — `TaskEventHub` fan-out / slow listener isolation.
- `persistence/append-log-*` — Download persistence append/replay/compaction.
- `persistence/download-persistence-restore` — persisted download registry restore cost after app relaunch.
- `websocket/websocket-reconnect-decision` — `WebSocketReconnectCoordinator.reconnectAction` 분기 비용.
- `websocket/websocket-close-disposition-classify` — `WebSocketCloseDisposition.classifyPeerClose` 분류기 비용 (4.0.0).
- `websocket/websocket-ping-context-create` — `WebSocketPingContext` 생성 + `ContinuousClock.now` 읽기 throughput (heartbeat 루프 핫패스). 힙 할당 횟수를 카운트하지 않습니다.
- `websocket/websocket-send-queue-reserve` — send queue backpressure slot 예약/해제 hot path.
- `websocket/websocket-lifecycle-transition-table` — lifecycle state transition table lookup cost.
- `client/request-pipeline` — in-memory `DefaultNetworkClient.request(_:)` dispatch/retry/event/decode path.
- `client/request-coalescing-shared-get` — shared GET request coalescing fan-in overhead.
- `client/decoding-interceptor-chain-{1,3,8}` — passive `DecodingInterceptor`
  chain depth baseline. The per-iteration delta between depths captures the
  combined construction, iteration, and async-dispatch overhead; it does not
  isolate heap allocations. Baseline added so future regressions in the chain
  shape surface here before reaching production.
- `cache/response-cache-*` — response cache lookup and conditional revalidation preparation.
  `response-cache-revalidation`은 만료된 항목의 정책 판단과 Vary 검사이며,
  실제 HTTP 304 왕복 시간은 측정하지 않습니다.
- 별도 JSON lane: `json/parse-preserved`, `decode-mixed`, `encode-mixed`,
  `anyof-all-matches`, `reject-work-limit`. 32개 객체의 거대 정수·지수 표기·
  한글·escape·unknown field를 사용하며 원문 동일성, 8개 분기 전체 일치,
  예산 초과 실패를 assertion으로 확인합니다.

### Preserved JSON source baseline

`run_same_runner_benchmarks.sh`는 기존 23개 측정/14개 guard를 실행한 다음
JSON 5개 guard를 별도 프로세스와 별도 source baseline으로 측정합니다.
기존 `source-revision.txt`와 절대 수치 `default.json`은 바꾸지 않습니다.
JSON의 기준은 `Baselines/json-source-revision.txt`의 `b358692`이며,
이는 JSON 코덱이 포함된 최적화 전 소스입니다. 로컬 최초 측정값을 CI의
절대 수치 기준으로 승격하지 않습니다.

두 lane 모두 같은 runner에서 동일한 후보 harness로 기준/후보를 세 번
교차 측정하고 paired delta 중앙값, 20% threshold를 사용합니다.
중앙값은 한도를 넘었지만 한도 안에 남은 pair가 있는 guard는 판정 불가로 보고,
같은 바이너리로 4쌍을 한 번 더 측정한 뒤 7쌍 전체의 중앙값으로 다시 판정합니다
([판정 불가와 확인 측정](#inconclusive-guards-and-the-confirmation-round)).
JSON guard 목록은 `json-guarded-benchmarks.txt`이며 모든 측정 결과에
해당 항목이 없으면 실패합니다. JSON 변경이 없는 실행도 생략하지 않습니다.
원격 CI에서의 최초 실행과 toolchain별 변동성은 별도 확인이 필요합니다.

```bash
bash Scripts/run_same_runner_benchmarks.sh --scope json --output-dir .build/benchmarks/json
```

기존 workflow/로컬 preflight/release 호출은 자동으로 두 lane을 실행하며
JSON 결과는 기존 출력 디렉터리 아래 `json/`에 저장됩니다. Runtime 비교에
PR base SHA를 지정해도 JSON source baseline은 자동으로 바뀌지 않습니다.
전체 실행 중 어느 lane이든 실패하면 명령이 실패합니다.
PR comment와 scheduled trend에도 두 lane을 따로 남깁니다. Release는
`benchmarks-json-codec.json`을 별도 필수 artifact로 검증·서명·첨부하도록
구성되어 있습니다. 이 구성 변경이 실제 원격 서명/배포 완료를 뜻하지는 않습니다.

새 기준 SHA는 현재 로컬 이력에 있습니다. 공개 후에도 baseline이 clone에서
해결되어야 하며, squash로 해당 이력을 버릴 경우 승인된 공개 기준 SHA를
다시 지정하고 검증해야 합니다. 기준 소스가 없을 때 HEAD로 조용히 대체하지 않습니다.

프로파일링 전용 `--only cache` / `--only coalescing`은 더 긴 표본을 사용합니다.
`--only json`은 `-Xswiftc -DINNO_BENCHMARK_PRESERVED_JSON`으로 빌드한
실행 파일에서만 사용할 수 있습니다. 이 조건부 컴파일은 JSON이 없던 과거
runtime 기준 소스에도 동일 harness를 적용하기 위해 필요합니다.

## Memory Metrics

각 benchmark는 throughput 외에 **resident memory 풋프린트**도 함께
보고합니다. `measure(name:group:iterations:work:)`가 클로저 실행 직전과
직후에 `mach_task_basic_info`를 호출해 다음 두 값을 캡처합니다.

- `peakResidentBytes`: 클로저 종료 직후 프로세스의 high-water resident
  set size (`resident_size_max`, bytes). 이 값은 프로세스 시작 이후의
  peak라서 앞서 실행된 benchmark의 영향을 포함할 수 있습니다.
- `residentDeltaBytes`: 클로저 종료 직후 현재 resident set size에서
  클로저 시작 직전 현재 resident set size를 뺀 값입니다. 양수는 프로세스의
  resident page가 늘었음을, 음수는 완료 시점에 resident page가
  줄었음을 뜻합니다. 이 값은 힙 할당/해제 횟수가 아닙니다.

Resident 메모리는 페이지 단위(Apple Silicon은 16 KiB)로 반올림되므로,
같은 페이지 안에서 끝나는 작은 할당은 0으로 보일 수 있습니다.
이 지표는 **누수·과사용 시그널 감지용**이며 throughput 회귀 가드와 별도로
운영합니다 (4.0.0 기준 메모리 회귀 가드는 추가하지 않습니다 — 하드웨어/OS
사이의 페이지 정책 편차가 커 false positive 위험이 큽니다). 큰 변동이
관찰되면 Instruments Allocations 트레이스로 후속 분석하세요.

JSON 스키마에서 두 필드는 모두 `null`이 될 수 있고, 이전 baseline 리포트
(메모리 메트릭 도입 전)는 두 필드 모두 미포함이라도 그대로 디코드됩니다
(baseline 계약 backwards compatible).

## Output Schema

Runner는 human-readable summary와 JSON summary를 모두 출력합니다. JSON은 다음 형식으로 고정합니다.

```json
{
  "version": 2,
  "generatedAt": "2026-03-19T05:35:45Z",
  "results": [
    {
      "name": "query-encoder-small",
      "group": "encoding",
      "iterations": 2000,
      "elapsedSeconds": 0.024379875,
      "operationsPerSecond": 82034.8750762668,
      "peakResidentBytes": 214777856,
      "residentDeltaBytes": 1441792
    }
  ],
  "baseline": {
    "baselinePath": "Benchmarks/Baselines/default.json",
    "enforceBaseline": true,
    "maxRegressionPercent": 10,
    "deltas": [
      {
        "group": "encoding",
        "name": "query-encoder-small",
        "baselineOperationsPerSecond": 80000,
        "currentOperationsPerSecond": 82034.8750762668,
        "deltaPercent": 2.54,
        "isGuarded": false
      }
    ],
    "guardFailures": []
  }
}
```

## Baseline Policy

- release와 scheduled/manual gate의 baseline 파일은
  [Baselines/default.json](Baselines/default.json)입니다.
- PR gate는 같은 `macos-15` hosted runner에서 base SHA와 head SHA를 각각
  세 번 측정합니다. 실행 순서는 `base/head`, `head/base`, `base/head`이며,
  각 인접 실행의 head/base 변화율을 먼저 구한 뒤 세 변화율의 중앙값을
  비교합니다. 이 pairing은 thermal/scheduling phase가 양쪽 독립 중앙값에
  비대칭으로 섞이는 것을 막습니다. 여섯 측정은 동일한 `--quick` harness와
  multi-second guarded sample을 사용하므로 서로 다른 runner나 과거 정적
  측정치의 편차도 PR 판정에 섞이지 않습니다.
- 정적 baseline 수치는 scheduled/manual GitHub Actions run의 `--quick`
  결과를 기준으로 보정합니다. 로컬 개발 장비에서 더 빠르게 나오거나 느리게
  나오는 diff는 참고용입니다.
- runner는 baseline 대비 diff를 항상 출력합니다.
- `--enforce-baseline`를 주면 guarded benchmark가 지정 threshold보다 느려질 때 non-zero exit로 실패합니다.
- `--guard-benchmark group/name`는 회귀 판정 대상을 고정합니다. 지정하지 않으면 현재 실행된 전체 benchmark를 검사합니다.
- [guarded-benchmarks.txt](guarded-benchmarks.txt)는 PR, scheduled/manual,
  release, 로컬 프리플라이트가 공유하는 보호 대상의 source of truth입니다.
  `Scripts/run_with_guarded_benchmarks.py`가 이 목록을 CLI 인자로 주입하고,
  `Scripts/check_guarded_benchmark_contract.sh`가 모든 실행 경로와 기본
  baseline의 일치를 검증합니다. 새 보호 대상을 추가할 때 workflow의 명령을
  복사해 수정할 필요가 없습니다.
- `--max-regression-percent <Double>`는 허용 가능한 최대 성능 저하 폭을 정합니다.
- `--guard-threshold group/name=<Double>`는 특정 guarded benchmark의
  threshold를 global 값과 다르게 지정합니다.
- `--regression-reason "<text>"` 또는 `INNO_BENCHMARK_REGRESSION_REASON`은
  JSON summary, PR comment, trend log에 사람이 남긴 회귀/기준선 판단 사유를
  싣습니다.
- baseline은 의미 있는 성능 변화가 확인된 경우에만 사람이 갱신합니다.
- baseline을 갱신하는 PR은 [Baselines/CHANGELOG.md](Baselines/CHANGELOG.md)에
  runner, 변경 이유, 검증 결과를 남깁니다.
- baseline 자동 업데이트는 하지 않습니다.

## Updating the Baseline

baseline 갱신은 사람이 명시적으로 수행하는 운영 작업입니다. CI는
회귀를 차단할 뿐 baseline 파일을 자동으로 다시 쓰지 않습니다. 다음
절차를 그대로 따라가면 hosted runner 기준의 reproducible baseline을
얻을 수 있습니다.

1. **재측정 트리거**: `benchmarks` workflow를 `workflow_dispatch`로
   실행합니다 (또는 nightly schedule을 그대로 사용해도 무방). 이 job은
   `macos-15` hosted runner에서 `--quick` runner를 호출해
   `innonetwork-benchmarks` artifact에 JSON summary를 업로드합니다.
   로컬 개발 장비에서 측정한 결과를 직접 commit하지 마세요. CPU 모델/
   thermal/scheduling 차이로 baseline이 비대칭적으로 흔들립니다.
2. **artifact 다운로드 후 `Benchmarks/Baselines/default.json` 교체**:
   ```bash
   gh run download <RUN_ID> --name innonetwork-benchmarks -D /tmp/inb
   jq -S '{version, generatedAt, results}' \
     /tmp/inb/results.json > /tmp/inb/default.json
   cp /tmp/inb/default.json Benchmarks/Baselines/default.json
   ```
   workflow 결과의 `baseline` 비교 메타데이터와 절대 경로는 기준선에
   포함하지 않습니다. 위 정규화 단계는 재사용 가능한 측정값만 보존합니다.
3. **변경 검증**: 같은 commit에서 `swift run -c release InnoNetworkBenchmarks --quick
   --json-path .build/benchmarks/results.json --enforce-baseline
   --max-regression-percent 20` 을 다시 돌려 가드를 통과하는지 확인합니다.
   통과해야 PR을 올립니다.
4. **`Benchmarks/Baselines/CHANGELOG.md`** 갱신:
   - 새로운 entry에 runner 식별자 (예: `macos-15, GitHub Actions
     run #123`), 변경 사유 (의미 있는 회귀가 무엇이었는지 / 의도한
     개선이 무엇이었는지), 그리고 변경된 benchmark의 before/after ops/s
     diff을 한 줄씩 적습니다.
   - 자동 갱신이 아니라는 점을 명시적으로 남기는 추적 채널입니다.
5. **PR 본문**: "왜 baseline을 갱신해야 하는가"를 1-2문장으로 적고
   `--enforce-baseline` 통과 로그 또는 nightly run 링크를 첨부합니다.
   리뷰어는 코드 변경에 대응하는 baseline 변동인지를 확인합니다.

### "의미 있는 성능 변화"의 기준

다음 중 하나에 해당하면 baseline 갱신을 시작합니다.

- guarded benchmark의 ops/s 가 ±10% 이상 지속적으로 변동하고
  (PR smoke 3회 + nightly 1회 이상에서 동일한 방향), 그 원인이
  의도된 코드 변경에 매핑됨.
- 새 guarded benchmark를 추가했고 baseline 파일에 entry가 없음.
- runner 환경 (Xcode major / hosted SDK 등)이 바뀌어 전체 ops/s가
  체계적으로 이동함. 이 경우는 단일 PR에서 모든 baseline을 함께
  재기록하고, `Baselines/CHANGELOG.md`에 환경 변경을 명시합니다.

일시적인 hosted-runner noise (단발 -8%) 는 갱신 사유가 아닙니다.
guarded run은 실패할 때 통과할 때까지 자동 재시도하지 않습니다.
세 쌍의 사전 정의된 표본과 relative spread로 noise를 판단합니다.
CI의 unguarded `benchmark-smoke`는 CLI와 JSON
생성만 한 번 확인하며 기준선 측정으로 사용하지 않습니다.

## Initial Baseline (4.0.0)

`decoding-interceptor-chain-{1,3,8}` baseline numbers from a single
`--quick` run on Apple Silicon (Darwin 25.4 / M-series). Local-only
reference; `Baselines/default.json` is the source of truth for CI.

| Benchmark | Iterations | Elapsed (s) | ops/sec |
| --- | --- | --- | --- |
| `client/decoding-interceptor-chain-1` | 2 000 | 0.0422 | ~47 400 |
| `client/decoding-interceptor-chain-3` | 2 000 | 0.0426 | ~46 900 |
| `client/decoding-interceptor-chain-8` | 2 000 | 0.0436 | ~45 900 |

The marginal cost of an additional passive interceptor is roughly
0.1 µs per request on this hardware, dominated by per-link async
function dispatch.

## CI Policy

- CI와 release workflow의 benchmark 커맨드는 모두 `-c release`로 실행해
  debug 빌드 오버헤드가 throughput 비교에 섞이지 않게 합니다.
- PR CI의 `Benchmark Smoke` job은 `--quick` benchmark를 실행해 CLI 빌드와 JSON
  summary 생성을 확인합니다.
- PR benchmark workflow는 base와 head를 같은 runner에서 각각 세 번,
  교차 순서의 `--quick` profile로 측정하고 paired delta 중앙값을 비교한 뒤 guarded
  benchmark set을 `20%` threshold로 검사합니다. 세 pair가 모두 한도를 넘으면
  바로 실패하고, pair끼리 엇갈리면 확인 측정 4쌍을 추가해 7쌍으로 다시 판정합니다.
  JSON summary에서 Markdown comment를 렌더링해 guarded benchmark delta,
  per-benchmark threshold, regression reason을 PR에 남깁니다.
- `decoding-interceptor-chain-{1,3,8}` guard도 PR에서는 quick profile의
  50,000회 sample을 사용해 짧은 microbenchmark가 scheduling noise에
  과민해지는 것을 막습니다.
- scheduled/manual benchmark workflow는 같은 guard 항목을 `20%` threshold로 검사합니다.
- scheduled/manual benchmark 결과는 `benchmark-trends` branch의
  `trends/benchmark-results.jsonl`에 누적됩니다.
- tag release는 같은 guarded set을 20% threshold로 강제하며,
  baseline 누락·스키마 오류·회귀 중 하나라도 있으면 publish를 시작하지 않습니다.
- 두 workflow 모두 JSON summary artifact를 업로드해 실패 시 수치 비교를 바로 확인할 수 있게 합니다.

Guarded benchmark set:

- `events/task-event-fanout-single`: single-listener admission-to-handler
  delivery baseline. 각 이벤트의 delivery 완료를 기다려 burst backlog나
  hosted-runner scheduling phase를 회귀 신호로 오인하지 않습니다.
  Quick 모드도 300,000회 완료를 관측하며, `--only events --quick`으로
  같은 경로만 프로파일링할 수 있습니다. 표본 분산은 별도로 검토하며
  큰 분산을 20% 회귀 한도 면제 사유로 사용하지 않습니다.
- `persistence/download-persistence-restore`: background download resume/restore 경로 baseline.
  restore는 반복마다 actor hop, flock, 파일 syscall로 CPU를 내놓기 때문에
  짧은 표본이 runner 경합에 민감합니다. 그래서 quick 모드도 4,000회
  restore(hosted runner에서 약 9초)를 관측합니다. 20% 한도는 그대로입니다
  ([Validate Release evidence](#validate-release-evidence-2026-12-06)).
- `persistence/append-log-compaction`: append-log snapshot compaction 경로 baseline.
- `websocket/websocket-close-disposition-classify`: close callback마다 실행되는 분류 hot path.
- `websocket/websocket-ping-context-create`: heartbeat loop context 생성 hot path.
- `websocket/websocket-send-queue-reserve`: send queue backpressure accounting baseline.
- `websocket/websocket-lifecycle-transition-table`: lifecycle transition table lookup baseline.
- `client/request-pipeline`: core request pipeline overhead baseline.
- `client/request-coalescing-shared-get`: request coalescing fan-in baseline.
- `client/decoding-interceptor-chain-1`: single passive decoding interceptor overhead baseline.
- `client/decoding-interceptor-chain-3`: medium passive decoding interceptor chain overhead baseline.
- `client/decoding-interceptor-chain-8`: deeper passive decoding interceptor chain overhead baseline.
- `cache/response-cache-lookup`: cache hit lookup baseline.
- `cache/response-cache-revalidation`: conditional revalidation preparation baseline.


## Inconclusive guards and the confirmation round

Hosted macOS runners add large per-sample noise. Between 2026-10-06 and
2026-11-05, 66 CI comparisons had identical `Sources/`, `Package.swift`,
`Package.resolved` and benchmark harness in base and head, and 10 of them (15%)
still failed the 20% guard. Each of those 16 guard failures had at least one
primary pair inside the limit; most pair spreads were 20-78%.

The comparator therefore gives each guard one of three primary verdicts:

| Primary pairs (3) | Verdict | Effect |
|---|---|---|
| paired median within 20% | `pass` | final |
| every pair beyond 20% | `regression` | final, exit 1 |
| median beyond 20%, some pair within it | `inconclusive` | exit 3 |

Exit 3 is accepted only with this invocation's bound receipt. The runner then
measures exactly four more interleaved pairs (head/base, base/head, head/base,
base/head) with the same binaries and full suite, and re-runs the comparator on
all seven pairs. Only the inconclusive guards are re-judged, by the same 20%
limit applied to the median of all seven pairs, primary pairs included. A
conclusive primary `pass` or `regression` is never revisited, the comparator
rejects a confirmation round when nothing was inconclusive, and the round size
is fixed, so samples cannot be added until a run passes. The JSON lane follows
the same rule. `results.json` records `primaryGuardVerdict`, `guardVerdict`,
every pair delta, `pairCount` and `confirmedGuards`; the receipt binds all seven
input reports.

Replaying the recorded identical-source runs with other runs' pairs standing in
for confirmation reduced false failures from 15.2% to under 1% of runs (0.6-0.7%
across replays). Per guard, detection of a regression injected into the same
recorded pairs moved from 82.5% to 80.4% at 25%, 95.7% to 95.5% at 30%, and
stayed at 100% at 40%. A regression of exactly 20% sits on the limit and is
detected about half the time either way (50.9% to 39.0%). The replay treats
confirmation pairs as independent of the primary run; pairs in the same job
share its run-level noise, so the real false-failure rate can be somewhat
higher. A confirmation round adds about 10 minutes for the
runtime lane (eight full-suite samples) and about 4 minutes for the JSON lane,
only when a guard is inconclusive.

### Validate Release evidence (2026-12-06)

The replay above used Run Benchmarks pull-request comparisons, where base and
head share their sources. From 2026-11-06 to 2026-12-06 that lane failed 0 of
93 jobs. `Release Candidate / Validate Release` compares against the fixed
`a4aaaba` on macOS 27 and failed 5 of 105 jobs (4.8%) on code that could not
reach the measured path. Across both lanes, 33 inconclusive guards were
re-judged in that period and 30 passed; the other 3 are among the Validate
Release failures below.

| Validate Release failure | Guard | Primary pairs (%) | Path |
|---|---|---|---|
| `42696246458` | restore | -0.3, -37.7, -26.4 | 7-pair median -21.9 |
| `42757326319` | restore | -23.3, -28.6, -24.1 | every pair beyond 20% |
| `46372073716` | restore | -30.2, -24.8, -4.0 | 7-pair median -20.6 |
| `47221071393` attempt 2 | `json/parse-preserved` | -35.8, -26.7, -11.4 | 7-pair median -26.7 |
| `47529109998` | restore | -31.7, -25.3, -21.2 | every pair beyond 20% |

`persistence/download-persistence-restore` was the only guard with both of
these conditions:

- Its 151-run median against `a4aaaba` was -1.3%, so it had no headroom.
- Back-to-back samples of one binary varied by about 18%. Its base/head pairs
  varied by about the same amount, so pairing removed little of that noise.

Guards that were as noisy were about 10% faster than `a4aaaba`, and guards
without headroom were about a third quieter.

Confirmation pairs come from the same job, and per-run deltas correlated
across unrelated guards (Pearson +0.3 to +0.5), so a job-wide head/base effect
survives a confirmation round.

Locally, current main ran restore 1.4% faster than `a4aaaba`, with a pair
spread under 2%. While another build loaded the same host, that spread rose to
29-52%.

Quick mode therefore runs 4,000 restores instead of 1,000. The 20% limit, the
pair schedule, the confirmation rule and both baselines are unchanged. The
longer sample is expected to reduce, not remove, restore's false failures.
Hosted runs after the change decide whether it is enough.

## CI sample provenance and bounded diagnostics

The original 20% paired-median guard, three interleaved primary base/head pairs
and 300,000 complete single-listener deliveries are unchanged; only an
inconclusive guard adds the fixed confirmation round described above. The
runner records actual build/sample argv, compiler/Xcode/SDK/OS, source Git objects and measured
file hashes, compiled binary SHA-256, report SHA-256, process-boundary clocks,
child CPU time and context-switch counts under `protocol/`. Observer work is
outside Swift's timed measurement closure; process CPU/wall observations cover
the whole executable, not just one internal benchmark. Identical sources are
not described as identical binaries without binary hash evidence.

Comparisons reject non-finite/non-positive metrics, malformed schemas, duplicate
identifiers/JSON fields, inconsistent throughput and different base/head
iteration counts. A sustained 20.01% throughput regression still fails. A valid
runtime guard failure can retain the independent JSON lane and diagnostics;
compile errors, process failures, cancellation, timeouts and invalid reports
stop measurement rather than being treated as a completed comparison.
The comparator alone emits a receipt after successful validation and writing;
it binds this invocation, source HEAD, all input hashes, output hash and verdict.
Stale output, guard-contract failures and non-finite derived statistics cannot
issue that receipt. Output/serialization failures are execution errors (exit 2).
Cancellation/timeout cleanup signals only the newly created process group and
kills residual descendants after bounded TERM grace even if its leader exited.
A successful leader that leaves descendants is an incomplete execution, not a
completed measurement.

After both primary lane comparisons complete, a predeclared diagnostic schedule
runs 24 event-only samples: three A/A pairs, three B/B pairs and three A/B pairs
in each order. The same compiled binary/hash is used in both roles for A/A or
B/B. Each sample has a 45-second ceiling; the entire diagnostic phase has a
360-second budget with termination grace reserved inside it. Missing/incomplete
controls are recorded and never retried. These diagnostic observations do not
replace the primary guard, select favorable samples, change the 20% budget or
reset baseline source SHAs. The original failed verdict survives collection.

Event-only controls use fresh processes and omit the full suite's predecessor
workloads. They measure same-binary variability and order effects in the new
controlled run, not the precise cause of a past unprofiled host failure. A/A
variation, source equality or a later passing run alone is not proof of noise.
