# InnoNetwork agent skill

The canonical skill lives in [`innonetwork/`](innonetwork/SKILL.md), alongside
its library. It supports stable **7.0.x** (`>=7.0.0, <7.1.0`), with the published
**7.0.0** release as its validated baseline at
`3b7418fdde13320318568f55f39c7c09133722ff`. It covers Core JSON APIs,
buffered encoded requests, operation ownership, auth, retry, and resource limits.
Other 7.0.x patches use the consumer's resolved version with patch-specific
source checks and consumer tests. The bundled exact 7.0.0 pin is retained for
reproducibility; it is not an application downgrade rule.

A project that stays on 6.1.x, for example because it uses InnoNetwork-Stream
6.1.1 or InnoNetwork-Protobuf 6.1.1, needs the earlier skill for 6.1.x. Copy the
directory from the
[`6.1.1` tag](https://github.com/InnoSquadCorp/InnoNetwork/tree/6.1.1/skills/innonetwork)
instead.

## Install a standalone skill

Copy the **complete** `skills/innonetwork` directory from a selected source
commit into one of these project-local locations. Compare an existing
installation before replacing it, and preserve the references, scripts, assets,
and MIT notice together.

| Host | Destination | Explicit invocation |
| --- | --- | --- |
| Codex | `.agents/skills/innonetwork/` | `$innonetwork` |
| Claude Code | `.claude/skills/innonetwork/` | `/innonetwork` |

Start a new session after installation. The description also allows implicit
selection for relevant InnoNetwork tasks, subject to host settings. Example:

> Use InnoNetwork 7.0.0 to implement a named user endpoint and test its request
> with the public mock transport. Check this project's resolved dependency first.

Adding the Swift package does **not** install the AI skill. The
[central plugin repository](https://github.com/InnoSquadCorp/innosquad-agent-skills)
packages exact library-owned skill snapshots for both hosts; its local pilot
is not a public marketplace release. A plugin installation namespaces invocation
as `$innosquad:innonetwork` or `/innosquad:innonetwork`.

## Maintain and validate

Change API guidance and its consumer fixture here. Central distribution records
this skill's source commit/tree separately from the supported Swift release.
An instruction update does not require a new Swift library release.

```bash
python3 skills/innonetwork/scripts/validate_consumer.py --scratch-path /tmp/innonetwork-skill-validation
```

The helper requires macOS with Swift/Xcode and Python 3, plus network access on
a cold cache. It copies the example outside the skill, verifies all six remote
pins and clean checkouts, checks the active graph including SwiftPM's optional
SwiftSyntax prebuilt selection, and runs strict-concurrency tests. Logs and
`evidence.json` remain under the selected scratch directory.

Read [validation.md](validation.md) for the tested scope and limitations. Host
installation and AI selection/generation evidence belongs in the central plugin
repository. A consumer passing locally is not proof of AI behavior or device
and real-service acceptance.

## Consumer command diagnostics

The validator parses dependency-graph JSON from stdout only. SwiftPM warnings
are retained in `graph.stderr.log`,
linked by each command's `stderr_log` evidence field. Malformed or empty stdout
and nonzero command exits still fail validation. Other commands retain combined
text logs, including Swift Testing summaries written to stderr.
