# Gateway routing: friction and efficiency report

**Audience:** SME responsible for the gateway-router configuration.
**Date:** 2026-10-19
**Author:** routing session (main loop), collated from session telemetry.
**Subject:** observed cost and failure modes of gateway routing on a real task, versus a
single frontier model authoring the same artifact.

---

## 1. Executive summary

A spec-stage refactor was run through a multi-role gateway (one router model dispatching
`architect`, `cross-reviewer`, `builder`, `bulk-reader`, `boilerplate-writer`, with three
PreToolUse gates active). Across roughly eight review rounds and seven spec revisions, the
loop consumed **~340k subagent tokens and ~36 minutes of agent runtime**. The coordinating
session on top of that — the main loop that dispatches roles, adjudicates disagreements and
re-briefs — burned a further **1.05M input / 483k output tokens across 312 turns**, and the
whole exercise spanned **just over three hours of wall-clock**. It suffered **one hard,
total-loss failure** — with **zero lines of the target script changed**. All work so far has
been on the design document.

The loop did produce genuinely valuable output: adversarial cross-model review caught three
real errors, one of them serious (a startup probe that could have issued live AWS calls with
customer credentials). That capability is worth keeping.

**The finding is not that gateway routing fails — it is that it is misapplied here.** Serial
iteration on a single document is the worst case for this topology: it cannot be
parallelised, it maximises context re-transmission, and it puts adjudication load on the
router, which in this configuration is the weakest model in the chain. The
recommendation is not to abandon the gateway but to stop routing *serial document
iteration* through it, while keeping cross-model review as a single gate and keeping the
router for fan-out work.

Four findings are configuration-specific and cheap to fix (§6.1); the rest are inherent to
the topology (§6.2).

> **Post-hoc correction (§7.1).** Recommendations 2 and 3 below were applied to the
> implementation phase that followed this report, and **did not prevent a five-round review
> loop** — because the artifact under review carried a claim that was falsifiable forever.
> The report's diagnosis of *where* the cost falls stands; its proposed stopping rules do
> not. Read §7.1 before acting on §7.

---

## 2. Configuration under review

| Role | Model | Tool grant |
|---|---|---|
| Main loop (router) | `deepseek-flash` | cannot edit code; cannot read files >350 lines |
| `architect` | `claude-opus` | `Read, Grep, Glob, Write, Agent` — **no `Edit`** |
| `cross-reviewer` | `gpt-astra` | `Read, Grep, Glob, Bash` (read-only) |
| `builder` | `deepseek-flash` | `Read, Edit, Write, Grep, Glob, Bash, Agent` |
| `bulk-reader` | `qwen-verda` | `Read, Grep, Glob` |
| `boilerplate-writer` | `qwen-verda` | `Read, Write` |

Gates active: **READ-SIZE GATE** (>350 lines), **MAIN-LOOP EDIT GATE**, **MODEL-PIN GATE**.
Config lives in `.claude/agents/*.md`, `.claude/settings.json`, and `CLAUDE.md`.

Environment: Linux, Python 3.14, boto3 1.43.114 / botocore 1.43.114, urllib3 2.8.0.

---

## 3. The task

`resource-count-aws-v2.py` — a 1652-line standalone AWS resource-counting script, run by
hand by a consultant against customer accounts to produce counts used for billing estimates.
No test suite, no pinned dependencies (deliberate). Agreed scope: improve speed and
reliability, keep output byte-identical.

Task properties relevant to topology choice:

- One large artifact (a spec), iterated serially.
- Count fidelity is critical; silent drift is the worst outcome.
- Correctness depends on the exact behaviour of a third-party library (botocore) that is
  **not pinned**, so the relevant version varies per installation.

---

## 4. Method and limitations

Data is drawn from session telemetry (per-dispatch token counts, tool-call counts, wall-clock
durations) and from the artifacts themselves. Incidents cited below are recorded in the
session transcript with the source evidence used to adjudicate each one.

**Limitations, stated plainly:**

- Single project, single phase, one configuration. This is a case study, not a benchmark.
- **No control condition was run.** No single-model baseline was executed on the same task,
  so the comparison against a frontier model is reasoned, not measured. Token and duration
  figures for the gateway path are exact; the counterfactual is not.
- Wall-clock spans multiple sessions and pauses; only per-dispatch durations are summed. The
  ~3h figure is **attended** wall-clock and therefore includes idle time awaiting human
  input, so it overstates compute.
- The reviewer's own findings were treated as data for *this* report but were independently
  verified before use (see §5.4) — some were wrong.

---

## 5. Observations

### 5.1 Throughput and cost

| Dispatch | Model | Tokens | Tool calls | Duration |
|---|---|---|---|---|
| cross-reviewer rev5 | gpt-astra | 50,934 | 18 | 2m13s |
| architect rev6 — **failed, output cap** | claude-opus | — | — | ~14m wasted |
| architect — dispute reply | claude-opus | 56,392 | 0 | 26s |
| architect rev6 | claude-opus | 90,606 | 5 | 13m37s |
| cross-reviewer rev6 | gpt-astra | 48,208 | 19 | 3m51s |
| architect rev7 | claude-opus | 55,690 | 13 | 13m51s |
| cross-reviewer rev7 | gpt-astra | 38,586 | 16 | 2m13s |

**Measured total: 340,416 tokens, ~36 minutes of agent runtime**, across seven dispatches,
excluding the failed run and the in-flight revision, and excluding all rounds before the
session was compacted.

### 5.1.1 Coordinating session (the router itself)

| Metric | Value |
|---|---|
| Wall-clock span | **3h 2m** (session start 10:19:35, measured 13:21:32 AEDT) |
| Assistant turns | 312 |
| Input tokens (uncached) | 1,049,735 |
| Output tokens | 483,126 |
| Cache reads | 26,614,528 |
| Cache writes | 0 (not reported by this gateway) |

The coordinating session cost **more in output tokens than the entire subagent fleet**
(483k against ~340k) and over 26M cached input reads. It is the most expensive single
component in the topology — and, per §5.4 and §5.8, it is also the component that produced
both recorded factual errors. Its cost is the one most sensitive to loop length, because
every extra review round is re-briefed through it.

**Timeline (anchored on filesystem mtimes):**

| Time (AEDT) | Phase |
|---|---|
| 10:19 | session start |
| 10:24 | root-cause investigation of the hang |
| 11:45 | GPG signing episode; baseline commit and tag |
| 11:47 | spec rev 5 |
| ~11:40–12:00 | architect run lost to the output cap (~14 min, zero output) |
| 12:40 | spec rev 6 + reviews file |
| ~13:05 | spec rev 7 |
| 13:21 | this report drafted; rev 8 still in flight |

Of the 3h 2m, only ~50 minutes is accounted for by agent runtime (~36 min of measured
dispatches plus the failed run). The remainder is the main loop's own generation and tool
calls, the pre-compaction portion of the session, and interactive idle time waiting on the
human — this was an attended session, so wall-clock overstates compute.

Dollar cost is deliberately not estimated: it is not derivable without per-model rates for
this gateway's model set, and a fabricated figure would be worse than none.

Note the shape of the architect runs: 90,606 tokens and 13m37s for **five** tool calls. The
cost is dominated by regenerating a ~40 KB document in full, not by investigation. Each
revision re-emits the entire artifact.

### 5.2 Hard failure: the architect cannot patch

The `architect` grant omits `Edit`, so every revision is a whole-file `Write`. Revision 6
exceeded the 32000-token output ceiling and the agent terminated mid-write.

- The revision was **lost entirely**; it had to be re-dispatched.
- A failed `Write` did not corrupt the file (verified intact at 305 lines), but nothing in
  the topology detects or recovers from this — the only signal is the task notification.
- The workaround (splitting the spec into two files, capping the spec under 350 lines) is
  **artifact-shaping**: the document's structure is now dictated by agent tool limits rather
  than by its content.

This is the single highest-cost avoidable defect found. See §6.1.

### 5.3 State lives in the router's prompts, not in shared memory

There is no shared working memory between roles. Consequences observed:

- Every dispatch restates all settled decisions; the "do not re-litigate" list grows each
  round. That list is a symptom of the missing memory, not a fix for it.
- Three different agents independently read the same library source.
- The router re-verified findings that another role had already checked, four separate times
  in this session, because verdicts carry no provenance.

### 5.4 Verdicts are not self-validating; adjudication is the dominant hidden cost

Every reviewer finding required independent adjudication by the router. Findings were a mix
of excellent and wrong, and **the severity label did not predict which**:

- **Wrong (BLOCKER):** a reviewer blocker asserted that `before-send` handlers cannot access
  request context. False — `AWSPreparedRequest.context` exists (`awsrequest.py:516`) and is
  the same dict object as `request_dict['context']` (confirmed at runtime by identity
  check). The spec needed a one-word fix, not the redesign the blocker implied.
- **Right (MAJOR):** the same reviewer later found that the startup capability probes could
  issue **real AWS requests with the consultant's credentials against a customer account**
  if a botocore version stopped emitting the event the probe injected responses from. The
  probe's "opens no socket" guarantee was circular — it assumed the contract it was testing.
- **Right, and I was wrong:** the architect overturned the router's dismissal of a
  parse-ordering concern with line-level evidence (`_do_get_response` parses at 290–315,
  outside its `try`; `needs-retry` is not emitted until `_needs_retry`, called at 202/218).
  The router had asserted the opposite and was incorrect.
- **Right, and the router was wrong again:** the router told the user that standard retry
  mode "already scales backoff differently for throttling versus transport failures." False
  in the default configuration — `NEW_RETRIES_ENABLED` is `False` on stock installs, so
  `ExponentialBackoff` is built with no throttling detector and the delay is identical for
  both. The distinction exists only behind `AWS_NEW_RETRIES_2026=true`.

**Version ambiguity compounds this.** Both the reviewer and the architect cited
**botocore 1.42.89**; the installed environment is **1.43.114**. Neither stated how it
determined the version, and the script pins none — so two review rounds reasoned about a
version that may not be the one that runs in production. This is a systemic risk: a review
can be internally consistent and still describe the wrong installation.

### 5.5 Strict seriality

The loop is `architect → reviewer → architect`, never parallel. Several dispatches ran
13–14 minutes. There is no work here that could be parallelised, so the topology's main
advantage — fan-out — is unused, while its main cost — re-transmitting context between
roles — is fully paid.

### 5.6 Non-monotonic convergence

Review severity across rounds: 2 blockers → 0 → 2 blockers + 6 majors → 4 majors + 2
minors → 2 majors + 3 minors. Round-to-round variance reflects the reviewer's sampling as
much as the document's quality. There is no defined stopping rule, so the loop terminates
only when someone decides it should — and each round costs a full adjudication cycle.

### 5.7 Gate friction

The gates forced workarounds that are individually trivial but compound:

- READ-SIZE GATE pushed file reads into line-range `sed`/`grep` via Bash rather than the
  Read tool.
- MAIN-LOOP EDIT GATE blocked writing a scratch benchmark script, so measurements were run
  through inline `python3 -c` one-liners.
- MODEL-PIN GATE blocked a `general-purpose` dispatch until `/gateway-router:init` had been
  run.

The gates also constrain the artifact (§5.2), which is the concerning part — process
constraints are leaking into deliverable structure.

### 5.8 Structural inversion: the weakest model adjudicates the strongest

The router runs on `deepseek-flash` while directing and adjudicating `claude-opus` and
`gpt-astra`. The judgment role is held by the least capable model in the chain. This is
visible in the record: both factual errors in §5.4 were the router's, and its adjudications
required re-verification against library source before they could be trusted.

---

## 6. Root causes

### 6.1 Configuration-specific (cheap to fix)

1. **`architect` lacks `Edit`** (§5.2). Every revision is a full regeneration, which causes
   the output-cap failure, inflates token cost, and shapes the artifact.
2. **No version pinning or provenance requirement** (§5.4). Reviewers cite library versions
   without stating how they were determined, and the target script pins nothing.
3. **The router is the weakest model** (§5.8) while holding the adjudication role.
4. **No stopping rule for review rounds** (§5.6).

### 6.2 Inherent to the topology

5. **No shared memory between roles** (§5.3) — settled decisions are re-transmitted in every
   dispatch, and the cost grows with each round.
6. **Verdicts carry no provenance** (§5.4) — adjudication is unavoidable, and it lands on the
   router, which is the slowest and costliest place for it.
7. **Serial document iteration cannot exploit the topology's only real advantage**
   (§5.5) — fan-out.
8. **Whole-artifact regeneration is the natural unit of work** when roles cannot patch a
   shared document.

---

## 7. Recommendations

Prioritised by cost removed per unit of change.

| # | Recommendation | Addresses | Expected effect |
|---|---|---|---|
| 1 | Grant `architect` `Edit`, or an append/patch capability | §5.2, §6.1.1 | Removes the only total-loss failure; cuts per-revision token cost substantially, since revisions become patches rather than 40 KB regenerations |
| 2 | **Review once as a gate, not as a loop.** One review, adjudicate, fix, stop | §5.6, §6.2.6 | Removes ~half the dispatches; eliminates the growing settled-decisions preamble |
| 3 | **Stop at minor-only.** When a round returns no blockers or majors, the artifact is done | §5.6, §6.1.4 | Bounds the loop; this session saw five rounds past the point of diminishing returns |
| 4 | Require every finding to carry `file:line` **and the library version it was read from** | §5.4, §6.1.2 | Makes adjudication a lookup rather than a research task; prevents wrong-version reviews |
| 5 | Pin the dependency set in the repo and have reviewers state the version they resolved | §5.4 | Removes the class of error where a review is correct about the wrong installation |
| 6 | Do not put adjudication on the weakest model — either run the router on a stronger model or let the architect adjudicate reviewer findings directly | §5.8, §6.1.3 | Removes the router's error rate from the critical path |
| 7 | **Use the router for parallelism, not serial iteration.** Fan out implementation tasks; author specs in one model | §5.5, §6.2.7 | Plays to the topology's actual strength |
| 8 | Keep `cross-reviewer` as a single cross-family gate | — | Preserves the one capability that demonstrably paid for itself (§8) |
| 9 | **For any test, oracle or guard, require a mutation that makes it fail** | §7.1 | Twice in this session, an artifact asserted to be correct turned out to be vacuous until a mutation was run against it. Cheap to demand; it is the only thing that distinguishes a real check from a decorative one |

### 7.1 Correction: recommendations 2 and 3 were applied, and were not sufficient

Added after the fact, because the implementation phase tested them and they failed.

Recommendations 2 and 3 above were followed on Task 1 of the implementation phase. They
did **not** prevent a five-round review loop — five review dispatches and five builder
dispatches, before any line of the scanner changed.

The reason generalises, and it is not the one this report originally gave.

The artifact was a test harness whose stated property was "no test can reach the network."
That is a **universal negative over an unbounded API surface**, and it is falsifiable
forever. Each round found a genuinely unguarded path, in sequence: `connect_ex`/`sendto`;
three resolver entry points (`gethostbyname_ex`, `gethostbyaddr`, `getnameinfo`); the C
type `_socket.socket`, whose methods cannot be monkeypatched at all; and a tuple subclass
that stored a non-loopback address while returning loopback from `__getitem__(0)`. Every
finding was true. No stopping rule phrased in terms of finding severity can terminate
this, because the findings never stop being real — and recommendations 2 and 3 are exactly
such rules.

Two things ended it:

1. **Falsification aimed at the claim, not audit aimed at the artifact.** The round that
   broke the loop asked "what would disprove that every byte-emitting path terminates in a
   guarded call?" and answered it by reading `ssl.py` and the `_socket` boundary. The
   preceding rounds asked "are these functions covered?", which guarantees another
   function is always next.
2. **Restating the property at the altitude the threat model requires.** The harness
   defends against a test author's mistake, not an adversary. "The Python `socket` facade
   and any literal address are guarded; direct C-module calls bypass the audit layer by
   design" is the honest claim, and it is settled by a finite number of probes.

The general rule, which this report should have stated first: **a reviewable claim must be
falsifiable in bounded time.** "Is this mechanism sound?" and "no test can reach the
network" look similar and behave completely differently — the first terminates, the second
does not.

One further observation from the same loop. Of five review rounds, the fifth raised a
blocker whose central premise was **false**: it asserted that a native `connect` carrying a
hostname emits no audit event. It does — the event fires with the *unresolved* hostname, so
the guard refuses it by name. This was caught only by executing the code. Three disputes in
this session were settled that way — by running the thing, not by weighing which model
sounded more confident. Reviews produce wrong findings at a nonzero rate, including at
blocker severity, and adjudication should default to execution rather than to argument.
Recommendation 4 should be strengthened accordingly: provenance should be a command that
can be re-run, not a citation that can be believed.

The same lesson applies with more force to test artifacts, and was demonstrated twice.
The offline guard's central claim — "every byte-emitting path terminates in a guarded call"
— was false until a probe tried to reach the network by an unguarded route. Later, the
differential oracle T12 was green and asserted to be sound; three separate mutations
(using the wrong account's credentials, writing to stderr, injecting an unrelated `--help`
line) each left it green, revealing that it could not detect the regressions it existed to
catch. In both cases the artifact was *reported* correct and *was* decorative until someone
tried to break it. Recommendation 9 follows: never accept an assertion that a check works —
require the mutation that makes it fail, and run it.

---

## 8. Counterevidence: where the topology earned its cost

This report would be misleading without these. Adversarial review by a different model
family produced three real catches, one of which matters a great deal:

1. **The probe finding (§5.4)** — startup probes could have issued live AWS calls with the
   consultant's credentials against a customer account. For a tool run by hand against
   customer environments, this is exactly the failure class that matters, and it came from
   cross-family adversarial review.
2. **The router's backoff error** — a false statement about library behaviour that would
   have shipped into the spec had no reviewer examined it. A single model does not review
   itself.
3. **The parse-ordering correction** — line-level evidence that overturned the router's
   dismissal of a reviewer concern.

The pattern is consistent: **multi-model review is good at catching factual errors and poor
at throughput.** It should be aimed at correctness-critical assertions, not used as the
engine for iterating a document.

---

## 9. Bottom line

For iterating a single design document, this topology is a net loss: **~340k subagent
tokens plus 1.05M input / 483k output tokens in the coordinating session**, ~36 minutes of
agent runtime inside a **3h 2m** wall-clock span, one total-loss failure, and an artifact
whose structure is constrained by tool limits — all before any code was written. Its value
is concentrated in cross-family adversarial review and in parallelisable implementation
work, neither of which this phase exercised.

Note which number dominates: the coordinator, not the workers. Any change that shortens the
loop (recommendations 2 and 3) cuts the largest line item, not a marginal one.

Recommended configuration for this class of work: **one frontier model authoring, one
different-family model reviewing once, router held in reserve for fan-out.** Fix
recommendations 1–4 first; they are cheap and remove most of the measured cost.

---

## Appendix A — Evidence index

| Claim | Source |
|---|---|
| Architect tool grant lacks `Edit` | `.claude/agents/architect.md` |
| Output-cap failure on rev 6 | task notification, "exceeded the 32000 output token maximum" |
| Spec intact after failure | `wc -l` = 305, mtime unchanged, file verified coherent |
| `AWSPreparedRequest.context` exists and is identical to `request_dict['context']` | `botocore/awsrequest.py:516`; runtime identity check |
| Parsing precedes `needs-retry` | `botocore/endpoint.py` 290–315 vs `_needs_retry` called at 202/218 |
| Standard mode does not differentiate backoff by default | `botocore/configprovider.py:33-40` (`NEW_RETRIES_ENABLED` False); `retries/standard.py:408-443` |
| Baseline discovery client is unconfigured (legacy retry mode) | `resource-count-aws-v2.py:343` (`boto3.client('sts')`, no config) vs 310/395/475 |
| Baseline collectors reuse one client per region | `resource-count-aws-v2.py:496, 564, 626, 673, 689, 795, 1064, 1157, 1272, 1330` |
| Baseline does not deduplicate input accounts | `resource-count-aws-v2.py:1641` (`for account in accounts`, no set/dedup) |
| Coordinator token usage (312 turns, 1.05M in / 483k out / 26.6M cache reads) | main-session transcript `.jsonl`, aggregated with `jq` over `.message.usage`; not read into context |
| Session wall-clock 3h 2m | transcript birth time `10:19:35` vs `date` at `13:21:32` AEDT |

## Appendix B — Topic ambiguity

"sol" was read as a Sonnet/Opus-class single model. If it denotes a specific other model,
the comparison in §7 is unaffected: the recommendations concern topology and tool grants,
not the identity of the authoring model.
