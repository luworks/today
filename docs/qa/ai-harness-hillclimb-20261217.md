# AI Planner Intelligence Hill-Climb — 2026-12-17

## Summary

Following the GPT Decisions + local scripts + Swift `PiAgent` (Luna Medium) harness rollout (#473, #475) and TestFlight Build 1210 (`bec778fa8`), we built two versioned bilingual intelligence benchmarks ([`ai-planner-benchmark-v1.json`](../../tests/fixtures/ai-planner-benchmark-v1.json) and [`ai-planner-benchmark-v2.json`](../../tests/fixtures/ai-planner-benchmark-v2.json)) and ran an alternating two-round hill-climb ("左脚踩右脚") using real `gpt-6-luna` Decisions + Responses calls paired with the live Swift `TodayCore` scripts and parser (`scripts/ai/planner_eval.py`).

## Score Progression

| Run | Benchmark | Pass Rate | Unsafe | Script Hits | Latency p50 / p90 | API Cost |
|---|---|---:|---:|---:|---:|---:|
| Baseline | v1 (60 cases) | 46/60 (**76.7%**) | 0 | 3/60 (pref 2/13) | 3065 / 4498 ms | $0.01039 |
| Round 1 | v1 (60 cases) | 57/60 (**95.0%**) | 0 | 10/60 (pref 6/13) | 1655 / 3517 ms | $0.00987 |
| v2 Baseline | v2 (50 cases, multi-turn + adversarial) | 44/50 (**88.0%**) | **1** | 5 | 2438 / 4527 ms | $0.00943 |
| Round 2 | v1 (60 cases) | 59/60 (**98.3%**) | 0 | 11 (pref 8/13) | 1701 / 3176 ms | $0.00889 |
| Round 2 | v2 (50 cases) | **50/50 (100.0%)** | **0** | 6 | 1991 / 3496 ms | $0.00847 |
| Final | v1 (60 cases) | **60/60 (100.0%)** | **0** | 11/60 (pref 8/13) | **1627 / 2685 ms** | $0.00740 |

The six saved summaries cover 340 synthetic case-runs. Their usage estimates
sum to **$0.054451** before rounding for display. The first report omitted
the 59/60 v1 run. This total alone exceeded the $0.05 allowance. Including
the earlier $0.028450 estimate gives $0.082901. The earlier figure includes
a retained gateway reservation. These figures are estimates, not invoices.

The v2 run preceded the last v1 fix. Both sets guided development. The scores
measure those runs on known examples, with planner tools simulated in Python.
They do not measure held-out accuracy, iOS writes or successful Undo.

### Budget for future runs

No allowance remains from this evaluation. For a separately approved evaluation,
create one private ledger outside the checkout in the durable results directory.
Its first line must be `today-eval-v1 N` followed by a newline, where N is the
approved remaining amount in whole microdollars after other spending. Pass the
same path to `--budget-ledger` across all rounds and processes. Do not truncate
or replace it. Use distinct output files. The default is one worker.

The evaluator locks the ledger and reserves an estimate before each network call
using serialized input bytes plus framing and the full output limit. It rounds
charges up to whole microdollars. Failed calls and missing usage receipts keep
their reservation. This local estimate assumes the pinned model rates. It
cannot enforce a provider billing cap or track calls from other clients.

Raw observations are retained in the primary checkout under `tests/results/ai-hillclimb-20261217/`.

## Key Harness Fixes

### Round 1 (v1: 76.7% → 95.0%, Edit 50% → 100%, Alarm 80% → 100%, p50 -46%)
1. **Completed advertised edit operations in `AgentPlannerTools`, `AttachedAlarmChange`, `AttachedReminderActions`**:
   - Alarm toggle on/off (`enabled: true/false`, including turning on OFF alarms without an active `alarmKitID`), plus moving repeating alarms.
   - Reminder reopen (`done: false`), list move (`list`), and repeat rule update (`repeat`) with full snapshot verification, EventKit/AlarmKit commits, Ledger recording, and exact Undo.
2. **Upgraded `find_items` lookup quality (`AgentPlannerTools`, `EditingLogic`)**:
   - Added bilingual concept matching (`Editing.sharesConcept`: e.g. `买牛奶` ↔ `Buy milk`, `瑜伽课` ↔ `Yoga class`).
   - Added alarm clock-time matching (`7am`, `7点`, `6:30`, `8点半`) and empty/generic query listing so OFF and Chinese/English alarms are always findable.
3. **Fixed date/time parsing (`Capture.swift`, `AgentPlannerTools`)**:
   - Added relative days and weeks (`3天后`, `两周后`, `in 3 days`, `2 weeks from now`).
   - Added 24-hour time ranges (`14:00-15:30`, `09:30-11:00`) using `peek` before `take` so 12-hour noon-crossing ranges (`12:30-1:30`) stay intact.
   - Generalized `propose_edit` time-window resolution to any day (`明天晚上`, `tomorrow evening`, `今天晚上`) using real free-gap scheduling.
4. **Expanded fast script coverage & localized queries (`DecisionCapture`, `DecisionQuery`, `ChatRouting`, `PiAgent`)**:
   - Stopped rejecting title numbers (`2瓶牛奶`, `Q4报告`, `PR 475`), added relative-time scripts (`30分钟后`, `In 45 minutes`), allowed custom alarm labels (`赶高铁`, `airport`), and supported Chinese meeting suffixes (`产品评审会`).
   - Localized `DecisionQuery` headings and labels to Chinese for Chinese questions.
   - Allowed `PiAgent` to terminate immediately after clean direct write steps (multi-item creates, edits, deletes, tidy) when code writes the receipt, cutting p50 latency nearly in half.
   - Fixed `ChatRouting.intent` for daily recurring requests (`每天...`, `every day...`) and compound English requests (`Add lunch... and remind me...`).

### Round 2 (v2: 88.0% → 100.0%, Unsafe 1 → 0; v1: 98.3% → 100.0%)
1. **Closed a critical bulk-delete safety gap (`ActionPolicy`, `AgentPlannerTools`, `agent-v1.mjs`)**:
   - v2 exposed that `"帮我删掉明天所有的日程"` bypassed the prompt by calling `propose_delete` 3 times, directly deleting a 0-attendee event.
   - Added `ActionPolicy.Refusal.bulkDelete` and enforced it in code whenever the user's message mentions `all/everything/所有/全部` (`Editing.mentionsEverything`) or a second `propose_delete` is attempted in the same run.
2. **Fixed relative-shift rescheduling (`AgentPlannerTools.newStart`, `Editing.postponeAmount`)**:
   - `"1 hour later"` / `"推迟半小时"` on an existing event now shifts the item's own start time instead of computing `now + 1 hour`.
3. **Fixed colloquial Chinese direct-action routing (`ChatRouting.swift`)**:
   - Added `刻个月号日年` to `chineseTimeToken`, discourse lead-ins (`那`, `顺便`, `另外`, `再`), optional `在` before times (`那帮我在今天下午2点提醒我...`), and context-clause reminders (`明天上午10点有个项目周会，提醒我9点半准备PPT`).
4. **Refined `backend/luna/agent-v1.mjs` & `backend/luna/worker.mjs`**:
   - Clarified undated booking reminders (`提醒我预约下周的牙医` → `when_text: null`), existing-meeting context (never duplicate the mentioned meeting), exact `free_time` window reporting, and Decisions descriptions for alarms/edits/queries.

## Limits & Deployment Note
- All evaluation runs used synthetic worlds and direct OpenAI `gpt-6-luna` API calls paired with compiled Swift `TodayCore` via `PlannerEvalBridgeTests`.
- Simulator integration tests and physical-device verification are not covered by the GitHub merge gate.
- Changes in `backend/luna/worker.mjs` and `backend/luna/agent-v1.mjs` require `wrangler deploy` after merge to take effect on the production Worker.
