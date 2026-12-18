# Ask capture latency on 2026-12-17

## What the clock measures

The DEBUG integration harness opens a real SwiftUI Ask view on the iOS 27.2
simulator. Each window starts a fresh chat and isolated in-memory SwiftData
store, using a fixed Los Angeles clock and synthetic reminder service. The
shared-chat trial reuses a window for four successive turns. A monotonic
clock starts immediately before submitting text through Ask's Send handler.

* `classification.elapsed_ms` records the verdict on the main actor.
  `script_finished_ms` records the return from local dispatch, including
  persistence for a direct creation. Both use the same Send origin.
* `completed_ms` ends on handler return for synchronous work, or when a main-actor
  observer resumes after the response task. It includes local persistence and
  receipt construction. A busy main thread can delay the observer.
* `reply_appear_ms` is the first SwiftUI appearance callback for the latest
  assistant message. This is a separate measurement and can precede task
  resumption. It cannot certify pixels on glass.
* `send_thread_cpu_ms` records the calling thread's CPU time in the synchronous
  Send handler. This excludes work after the handler returns, including hosted
  responses. It is a diagnostic and does not replace either elapsed time.
* The original `first_card_ms` and `settled_ms` use a polling interval and
  settling window. Neither determines the 50 ms result.

The clock excludes opening the app, voice recording, transcription and the
dispatch of a physical tap. The service double exercises creation and failure
recovery without committing to a person's calendar. There is no physical-device,
EventKit, AlarmKit or microphone latency measurement here. Simulator scheduling,
keyboard startup and concurrent host activity affect the tail.

## Comparison

The reference is `1cd67d95d` plus timing probes. The test used an isolated
account with the deployed Luna Worker for eight of nine turns. Each of those
eight took two model steps. The single-action control already stayed on-device.
Deletion returned HTTP 200 and the session check then returned HTTP 401.
No planner data or recordings from a user were supplied. The six synthetic
Mandarin turns used the same two-action phrase. English, two-clock and control
each have only one old observation. Only the Mandarin samples support a repeated
before/after comparison.

| Scenario | Old samples | Old median to completion | Old median to appearance |
| --- | ---: | ---: | ---: |
| Mandarin with English check-in | 6 | 13,054.91 ms | 13,024.48 ms |
| English | 1 | 4,246.45 ms | 4,201.55 ms |
| Two deadlines | 1 | 9,392.43 ms | 9,195.51 ms |
| Original local control | 1 | 52.27 ms | 65.01 ms |

## Production gateway after #473

The Worker from `511e1eebd` took all production traffic on December 17 at
22:12 UTC. The health response identified one intent question, nine choices
and Medium effort for Responses. An isolated HTTPS run verified that both
model routes reject unsigned requests. A successful decision left the account's
run count at zero. A separate Responses step increased it to one. Sign-out
revoked that session and deletion revoked the second one.

The iOS 27.2 simulator replayed the same nine sends in the same order as the
reference above, without waiting for the keyboard to settle. Both versions
used their respective production gateways. The synthetic calendar, time zone
and frozen clock stayed the same. These were sequential runs with different
network and host conditions. Each count below is per version.

| Send to first SwiftUI receipt | Count | Reference median | #473 median |
| --- | ---: | ---: | ---: |
| Mandarin with English check-in | 6 | 13,024.48 ms | 393.71 ms |
| English | 1 | 4,201.55 ms | 657.51 ms |
| Two deadlines | 1 | 9,195.51 ms | 337.57 ms |
| Original local control | 1 | 65.01 ms | 606.57 ms |

Both versions stored ten correct reminders. Responses steps fell from 16 to
zero. The mixed-language median improved by a factor of 33.08. The old local
control acquired a network round trip. The new median across the nine turns
was 404.34 ms and none met 50 ms. The first turn had no observed decision.
Local fallback saved the item once and the receipt appeared after 2,545.18 ms.
The remaining eight verdicts arrived in a median 309.12 ms. From verdict to
script completion the median was 17.51 ms, with all eight within 50 ms.
Appearance after the verdict took a median 51.27 ms. The end-to-end 50 ms
and 200× targets remain unmet.

The full first run failed its acceptance checks. In the additional cases an
alarm used the local script, but an explicit team meeting with an event score
of 0.99 required two Responses steps. The correct one-hour event appeared in
3,861.63 ms. The test-only three-request allowance then interrupted discussion
and clarification. Neither wrote anything. With per-call accounting in a
separate run, the discussion completed in two steps and a reminder missing
its subject elicited a question in one step despite a score of 0.91. Neither
left a card or a stored item. An explicit calendar command kept the 09:15
start and 90-minute duration without a Responses call.

The next trial used the same deployed Worker and a client that also recognizes
complete, time-bounded meeting commands after an event decision. These checks
use a 650 ms delay before Send. They are separate from the comparison above.

* The Mandarin team meeting returned a 0.99 verdict. The script took 25.55 ms
  after classification and its receipt appeared 896.96 ms after Send. The
  English meeting scored 0.97 and took 7.59 ms and 291.73 ms respectively.
  Both kept the exact requested hour, without a Responses step.
* The six creation requests saved seven items. Discussion and clarification
  each finished in one Medium step with no writes. All eight turns finished.
  The separate requirement that every turn receive a verdict failed on the
  first reminder. Local fallback saved it once in a turn lasting 1,750.02 ms.
  The cause of the missing verdicts is unknown.
* Every created test account was deleted. Each subsequent session request
  returned HTTP 401. The simulated services exercised Today persistence and
  receipts. No real calendar, notification scheduling or physical phone was used.

### Connection setup on the simulator

To isolate transport cost, three new ephemeral sessions each issued two public
`GET /health` requests. The fresh requests took 398, 248 and 197 ms. Their
respective second requests took 97, 148 and 72 ms. URLSession metrics confirmed
HTTP/2 reuse on all three second requests. This small sample cannot establish
why the two Ask turns lacked a verdict.

The follow-up shares one ephemeral gateway session across account operations,
transcription, Decisions and Responses. On its public health probe the first
data request took 781 ms. The next data request and a streamed read took 178
and 118 ms, both reusing the connection. All nine public probes returned 200.
There was no authentication, audio or model traffic in the probes. The signed-in
timings above preceded this connection change. It has no measured effect on
end-to-end model latency yet. No request is sent to warm up a connection.
The shared session has a 45 s resource timeout to accommodate transcription.
Decisions still has a 1.5 s deadline and PiAgent still has 30 s from Send.

## Full Ask with a local Worker and live Decisions

These trials used the four [timed inputs](../../tests/fixtures/ask-capture-latency.json)
in order, four repetitions per input, a new window for each turn and 650 ms
between opening the window and Send. Each send used HostedLunaClient with a
temporary test transport bound to a loopback relay. The relay accepted only the
four fixture texts. It served the candidate Worker in Miniflare with an isolated
D1 database and a synthetic account. The Worker called OpenAI Decisions over
HTTPS. The test transport and relay are absent from the app. A first harness
startup failed before sending anything. The following two runs include every
turn, including the first request and the timeout.

| Run | Decisions received in app | Reminders | Responses steps | Send to appearance median | P95 and max | Within 50 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Before combining database operations | 15/16 | 20 | 0 | 262.84 ms | 3,406.47 ms | 0/16 |
| Combined reservation and rate check | 16/16 | 20 | 0 | 270.78 ms | 2,104.29 ms | 0/16 |

The first run failed the assertion that each turn received a decision. Its
first request timed out on the client. The Worker returned 16 successful
responses. The matching offline path saved that reminder once. Both runs
passed the separate title, deadline, ID, status and count checks. The first
database was discarded with its process. For the second, direct readback found
16 charges totaling USD 0.000588 and zero agent runs. Account deletion returned
200, followed by 401 when reusing that session. These samples do not isolate
the effect of the database change.

| Second run, 16 sends | Median | P95 and max | Over 50 ms |
| --- | ---: | ---: | ---: |
| Worker to provider and back | 187.67 ms | 615.96 ms | 16 |
| Worker request including provider | 222.43 ms | 867.96 ms | 16 |
| Send to decision received | 237.89 ms | 1,572.24 ms | 16 |
| Decision received to local dispatch complete | 10.04 ms | 359.81 ms | 2 |
| Decision received to SwiftUI appearance | 20.54 ms | 532.05 ms | 6 |
| Send to SwiftUI appearance | 270.78 ms | 2,104.29 ms | 16 |
| Send to task observer | 274.21 ms | 2,181.59 ms | 16 |

The timestamps overlap. Percentiles cannot be added. The 1.5 s decision
timeout bounds the request task. Scheduling, cancellation, queueing and main
actor resumption can push measured elapsed time past that limit. The cold
first send took 2,104 ms to appearance. P95 is the maximum at this sample size.

The repeated Mandarin case measured 346.45 ms to appearance in the first
trial and 207.74 ms in the second (four samples per trial). The second value
gives a 62.7× ratio against the original 13,024.48 ms median. The baseline
includes a production Worker round trip. The new measurement uses a local
Worker and live provider. This is a development comparison. A production
comparison requires the candidate Worker and a matching iOS build. Neither
200× nor 50 ms was demonstrated for the online path. The original single-action
control already skipped the model. It now pays for the requested decisions-first
policy when submitted in signed-in Ask. Direct quick-add remains local.

The two trials added 32 classifications at an estimated USD 0.001176.
Including the direct experiments below, the incremental cost was USD 0.016242
against a USD 0.05 cap. Estimates use token receipts and exclude the original
reference run.

## GPT Decisions and Luna effort

The [synthetic routing set](../../tests/fixtures/ask-decision-routing.json) has 24
calibration messages and 40 held-out messages. The development comparison used
direct HTTPS requests from the Mac to OpenAI. We measured elapsed wall time to
the complete answer, including the first request in each process. The samples contained no personal planner data or credentials. No app tools ran
and no planner items were written.

We tried four versions of one fixed [choice question](https://developers.openai.com/api/docs/guides/decisions).
The original and selected versions each ran three times per calibration message.
The other two ran once. The original classified 66/72 correctly with 24 eligible
script candidates. The selected shorter bilingual question classified 63/72
correctly and produced 30 eligible candidates, all with the intended kind. The
three failures per repetition concerned a missing alarm time, a missing reminder
subject and reported speech. All three stayed below 0.90. This tradeoff favors
coverage of clear actions at the existing threshold. Repeating a message adds timing samples without increasing prompt diversity. A candidate must still pass the device
parser, current state and write policy.

| Selected question | Calls | Correct kind | Correct script candidates | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Calibration | 72 | 63 | 30/30 | 172.53 ms | 270.43 ms | 392.43 ms |
| Holdout | 40 | 34 | 16/17 | 155.32 ms | 280.70 ms | 401.29 ms |

All twelve calibration requests for the four timed scenarios cleared the threshold.
The held-out message `h33` gave a reminder time with no subject. Confidence was
0.91. The app now checks the subject both when running the script and when a
model proposes a title. An integration case replays that verdict and an invented
title and checks that neither results in a card or a write. A clear request that
misses the threshold still goes to Luna. The results include no threshold retuning
on the holdout. The [earlier four-question spike](https://github.com/luworks/today/blob/2a16f270f9cc56d4f053c5e3c0b0ce6be8b10740/docs/qa/decisions-api-spike-20261031.md)
measured a different payload.

### Choosing the fallback

Ten synthetic prompts ran twice at each effort with alternating order. The first
step used the Worker's v1 tools, instructions, `store: false`, a fixed Ask context
and the normal output cap. We changed only the effort within each pair. Tools
were never executed. These are first-step times, excluding any additional turns
needed to read the planner or finish a conversation. A delta is the first text
or function argument fragment, which may never be shown to the user.

| Responses transport | Effort | n | First delta median | Complete median | Complete P95 | Tool-bearing steps |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Streaming | low | 20 | 1,014 ms | 1,406 ms | 2,290 ms | 12 |
| Streaming | medium | 20 | 991 ms | 1,199 ms | 1,941 ms | 11 |
| JSON | low | 20 | — | 2,391 ms | 3,523 ms | 11 |
| JSON | medium | 20 | — | 1,328 ms | 3,037 ms | 11 |

All 80 first steps completed. The stream confirmed the requested effort in all
40 terminal events. Both levels correctly kept tomorrow across the morning
alarm, morning meeting and afternoon reminder in all eight mixed requests.
Medium asked for the missing alarm time in 4/4 trials. Low proposed an alarm
in 3/4. Both proposed a reminder when its subject was missing in 4/4 trials.
The Worker pins [GPT-6 Luna](https://developers.openai.com/api/docs/models/gpt-6-luna)
to medium on Responses, the faster choice on these samples. No high or extra-high
requests were sent. Decisions has no Responses reasoning setting. Provider load and
cache state can change rankings.

The 232 direct classifications and 80 direct Responses requests cost an estimated
USD 0.015066 in total at the [published rates](https://developers.openai.com/api/docs/pricing),
rounding each receipt up to whole microdollars. This is separate from the initial
reference run. No production billing settings were changed.

## Immediate decision fixture on the final client

The iOS integration suite exercised 96 sends with an injected classifier.
It returned a reminder verdict immediately through the same async protocol.
Each of the four cases ran 24 times. All 120 expected reminder records were
verified. No network or Responses calls were made. This isolates local work
from provider time. It cannot estimate online speed.

| Interval, ms | Median | P95 | Maximum | Over 50 ms |
| --- | ---: | ---: | ---: | ---: |
| Send to verdict | 23.151 | 276.138 | 550.159 | 34 |
| Verdict to end of script | 6.293 | 16.016 | 23.477 | 0 |
| Send to end of script | 30.025 | 299.615 | 572.981 | 36 |
| Verdict to appearance | 15.956 | 34.568 | 46.068 | 0 |
| Send to appearance | 40.202 | 322.206 | 591.110 | 40 |
| Send to observer | 74.335 | 325.028 | 596.316 | 51 |

Before starting the classifier with `Task.immediate`, an earlier 96-send
trial measured a median of 110.31 ms to observer resumption and 96.94 ms
to appearance. The later measurement starts work inline and yields when
waiting for the verdict. Host scheduling varies across runs. An intermediate
run was invalidated by a source documentation edit while tests ran and is
excluded. The clean rerun is shown above.

## Earlier measurements of the local script in isolation

The simulator ran 51 integration tests across four suites in this revision.
This experiment predates the online Decisions front end and measures only
the device script. It does not include a remote classification round trip.
The integration run included the immediate submission trial.
We also ran the two delayed trials separately, starting the test process
directly on the benchmark each time. Those two runs include the first-ever
capture in a fresh process. The immediate trial followed other Ask tests in
the same process. The 650 ms setup delay is outside the measured interval.
The host was shared and varied in load throughout.

All 288 submissions saved the expected 360 reminders with no model calls.
Each four-case cycle consists of a Mandarin request with English check-in,
an English request, two separately timed reminders and a single-action control
in that order. In the shared chat, position and content vary together.
Cells show median / nearest-rank P95 / maximum. Adjacent counts use the
unrounded 50 ms threshold. All callbacks were observed.

### Immediate submission

| Input | n | Completion, ms | > 50 | Appearance, ms | > 50 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin with English check-in | 24 | 7.565 / 56.333 / 76.901 | 2 | 21.363 / 117.207 / 170.247 | 3 |
| English | 24 | 7.917 / 29.818 / 44.577 | 0 | 21.830 / 54.189 / 90.667 | 3 |
| Two deadlines | 24 | 9.879 / 17.825 / 32.802 | 0 | 28.671 / 63.648 / 78.694 | 3 |
| Single-action control | 24 | 6.280 / 22.276 / 48.016 | 0 | 20.956 / 146.496 / 216.481 | 2 |
| All | 96 | 7.835 / 32.802 / 76.901 | 2 | 23.122 / 90.667 / 216.481 | 11 |

### Fresh window after 650 ms

| Input | n | Completion, ms | > 50 | Appearance, ms | > 50 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin with English check-in | 24 | 23.595 / 224.863 / 454.476 | 6 | 52.553 / 994.276 / 1532.602 | 12 |
| English | 24 | 19.183 / 85.134 / 219.508 | 5 | 38.530 / 554.943 / 799.115 | 11 |
| Two deadlines | 24 | 23.917 / 145.311 / 396.189 | 6 | 62.593 / 291.052 / 1002.859 | 13 |
| Single-action control | 24 | 22.471 / 184.626 / 215.686 | 7 | 64.002 / 422.268 / 502.698 | 13 |
| All | 96 | 21.031 / 215.686 / 454.476 | 24 | 55.966 / 554.943 / 1532.602 | 49 |

### One chat, 650 ms before each Send

| Input | n | Completion, ms | > 50 | Appearance, ms | > 50 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin with English check-in | 24 | 15.001 / 133.108 / 228.570 | 4 | 49.544 / 429.022 / 1076.957 | 12 |
| English | 24 | 20.115 / 59.059 / 264.250 | 3 | 50.022 / 189.765 / 614.974 | 12 |
| Two deadlines | 24 | 18.581 / 172.972 / 319.465 | 5 | 69.699 / 789.174 / 827.950 | 14 |
| Single-action control | 24 | 15.120 / 61.476 / 93.051 | 2 | 45.974 / 348.348 / 361.210 | 12 |
| All | 96 | 15.526 / 133.108 / 319.465 | 14 | 55.429 / 429.022 / 1076.957 | 50 |

### Interpretation

For the offline-only immediate Mandarin case, the ratio of the two medians is
1725.8× to completion and 609.7× to appearance. A single local reminder
contains both actions. The old version used two hosted model steps per
turn. The six old samples include network and model variability. The result
does not predict signed-in speed, mixed operations, transcription or the model.
In a separate 1,000-task trial, the two items were correctly filed
in 41.75 ms to completion.

### Slow turns

A slow turn can spend time outside the synchronous Send handler. The first
column of timings measures thread CPU across each sample. The next group of
timings shows the very first submission in each group, in order of CPU,
completion and appearance. The last column counts turns with a completion
within 50 ms and an appearance after 50 ms.

| Group | Send CPU, median / P95 / max, ms | CPU > 50 | First submission, ms | Late after completion within budget |
| --- | ---: | ---: | ---: | ---: |
| Immediate | 5.38 / 9.20 / 14.08 | 0 | 4.97 / 7.35 / 23.57 | 9 |
| Fresh, delayed | 7.63 / 16.54 / 70.52 | 1 | 70.52 / 224.86 / 1532.60 | 25 |
| Shared, delayed | 6.86 / 16.78 / 61.40 | 1 | 61.40 / 228.57 / 1076.96 | 36 |

Across all three runs, 38 of 40 late completions used at most 50 ms of
Send thread CPU. Another 70 submissions completed within budget but had
a late appearance. These observations include the cold starts above. They
cannot separate SwiftUI layout, other threads, blocking I/O and scheduling
on this host. The 50 ms bound was missed.

## Development runs

The first matched nine-turn replay against an unreachable model endpoint
completed the Mandarin case in 8.70 ms median with the reply mounted in
30.08 ms median. The subsequent simulations used an available scripted
client with zero scripted responses. None of the captures needed a request.

| Revision | Trials | Completion > 50 ms | Appearance > 50 ms | Separate 1,000-task trial |
| --- | ---: | ---: | ---: | ---: |
| First local routing replay | 9 | 1 | 2 | — |
| Integrated capture | 96 | 0 | 11 | 59.90 ms |
| Reused filing tokens and scoped card updates | 96 | 2 | 7 | 61.71 ms |
| Reduced property reads, immediate submission | 96 | 0 | 4 | 46.99 ms |
| Same revision, 650 ms before Send | 96 | 7 | 25 | — |
| Four turns per chat, 650 ms before Send | 96 | 12 | 47 | — |

The last shared-chat run above took 7.56 ms median and 17.77 ms P95 of
synchronous thread CPU time. A separate instrumented first turn took about
8 ms in planning and 47.55 ms in the first creation including its store save.
The final version groups each reply with its cards in one lazy row, omits a
temporary saving message and persists references alongside the final cards.
The per-stage probes have been removed.

Each large-planner trial adds the same two reminders in a fresh store with
1,000 synthetic tasks spread across five lists. The test checks that the new
reminders reach Work and Personal, with no hosted requests. An instrumented
trial took 45.53 ms, including 21.24 ms to fetch, 5.11 ms to group examples,
4.57 ms to tokenize and 6.10 ms to commit. The remaining time includes routing
and recording the receipt. That profile informed a reduction in model property
reads and early exit when all candidate lists have enough examples. The timing
probes for these individual steps were removed after diagnosis.

## Reproduction

Use the [versioned four-case fixture](../../tests/fixtures/ask-capture-latency.json).
The example uses a scripted decision client. No API endpoint or account
configuration is needed. Run the following from the repository root with the
development simulator runtime installed. Choose a new output name for each run.
The example includes the surrounding suites used for immediate submission.
To omit Decisions for the earlier local-only path set `scriptedDecision` to
`False`. For the two delayed local-only trials set `readyMilliseconds` to 650 and select only
`AgentEvalTests/runFrozenEvalSet`. Also set `sharedChat` to `True` to keep all
four submissions in the same window for each repetition. The host's
single P3 configuration file is created exclusively and removed only by the
process that created it.

```sh
python3 - <<'PY'
import json, math, os, statistics, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, "tests/qa")
from journal import Journal

root = Path("/tmp/agent-p3")
root.mkdir(mode=0o700, exist_ok=True)
assert not root.is_symlink() and root.stat().st_uid == os.getuid()
config = root / "run.json"
common = subprocess.check_output(["git", "rev-parse", "--path-format=absolute",
                                  "--git-common-dir"], text=True).strip()
out = Path(common).parent / "tests/results" / f"ask-{time.time_ns()}.jsonl"
out.parent.mkdir(parents=True, exist_ok=True)
data = dict(fixture=str(Path("tests/fixtures/ask-capture-latency.json").resolve()),
            out=str(out), reps=24, settleMilliseconds=90, readyMilliseconds=0,
            sharedChat=False, scriptedDecision=True)
suites = (["AgentEvalTests/runFrozenEvalSet"] if data["readyMilliseconds"] else
          ["AgentEvalTests", "AgentPlannerToolsTests", "AskInteractionTests",
           "AskWriteSnapshotTests"])
if data["scriptedDecision"] and not data["readyMilliseconds"]:
    suites.append("HostedDecisionTests")
f = config.open("x")
try:
    with f:
        json.dump(data, f)
    subprocess.run(["./dev", "test", "integration",
                    *(arg for suite in suites for arg in ("--only", suite))],
                   check=True)
finally:
    config.unlink()
    if out.exists():
        Journal().artifact(out.stem, out)
rows = list(map(json.loads, out.read_text().splitlines()))
assert len(rows) == 96
print(out)
for case in ["all", *sorted(set(r["case"] for r in rows))]:
    sample = [r for r in rows if case == "all" or r["case"] == case]
    keys = ["completed_ms", "reply_appear_ms"]
    if data["scriptedDecision"]:
        for r in sample:
            r["decision_ms"] = r["classification"]["elapsed_ms"]
            r["dispatch_ms"] = r["script_finished_ms"] - r["decision_ms"]
        keys.extend(["decision_ms", "dispatch_ms", "script_finished_ms"])
    for key in keys:
        values = sorted(r[key] for r in sample if r[key] is not None)
        print(case, key, "missing", len(sample) - len(values))
        if values:
            print("median", statistics.median(values),
                  "P95", values[math.ceil(len(values) * .95) - 1],
                  "max", max(values), "over 50 ms", sum(x > 50 for x in values))
PY
```

For the recorded runs we overrode the runner’s iOS 27.0 default in process
with the installed iOS 27.2 runtime. To reproduce on that host, replace
`"./dev"` at the front of the command list with the three arguments below.
This selects the same runner and leaves the repository runtime pin intact.

```py
sys.executable, "-c", (
    "import runpy,sys; from scripts.devtools import xcode_tests; "
    "xcode_tests.RUNTIME='com.apple.CoreSimulator.SimRuntime.iOS-27-2'; "
    "sys.argv[0]='./dev'; runpy.run_path('./dev',run_name='__main__')"
)
```

Each fixture case checks title terms, ordered deadlines, Added status, referenced
records, saved count, absence of timeouts and zero Responses requests.
The immediate decision fixture also checks the verdict and script completion. Compute medians
from all samples and P95 by nearest rank. Keep missing observations and every
value over 50 ms visible. The primary checkout’s QA journal indexes the raw
JSONL under `ai-harness-20261217` and the corresponding logs and completed
result bundles under their individual `./dev` runs.
