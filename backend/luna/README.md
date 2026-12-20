# Today Luna API

Phone clients use `https://today-luna-api.1031luy.workers.dev` for hosted AI.
The app includes this public HTTPS URL, never the shared OpenAI key. Settings → AI →
Luna AI provides account creation/sign-in, sign-out and AI-account deletion.
Signing in enables hosted AI and voice transcription. Username/password accounts are
independent of the user's Apple/OpenAI accounts. Password recovery is not implemented;
the initial-rollout screen states this before registration.

The Worker is deployed in the owner's existing Cloudflare account; its dedicated D1
ID is in `wrangler.jsonc`. Existing Workers, account plans, DNS and signing are untouched.
`OPENAI_API_KEY` is a Worker secret uploaded from the authorized local key file using
Wrangler stdin; it is neither a plain-text binding nor a source/config/bundle value.

## Contract

| Route | Method | Authorization / result |
| --- | --- | --- |
| `/health` | GET | Non-secret model, Responses settings and Decisions capabilities |
| `/auth/register` | POST | Username + password ≥12 characters; issues a unique random session |
| `/auth/login` | POST | Valid password; issues a new unique session |
| `/auth/session` | GET | Bearer, username, model, Responses effort, `runsUsed`, `dailyRunLimit: null` |
| `/v1/transcriptions` | POST | Bearer; raw M4A (`audio/mp4`, ≤2 MiB) to JSON `{text}` |
| `/auth/logout` | POST | Revokes this bearer |
| `/auth/account` | DELETE | Deletes this AI user and all their sessions; local planner data remains |
| `/v1/decisions` | POST | Bearer, latest submitted text only, returns `{intent,confidence}` |
| `/v1/responses` | POST | Bearer; agent mode only (below). A body without `tools_version` is refused with `tools_version_required` |

Passwords use per-user random salt + PBKDF2-SHA256 (100,000 iterations). Random
256-bit sessions persist until revocation or account deletion. Only their SHA-256
hashes are stored server-side. Active legacy sessions upgrade on use before expiry.
Mobile sessions use Keychain, WhenUnlockedThisDeviceOnly. A legacy explicit opt-out
requires signing in again. A stale rejection cannot clear a newer login.
Offline sign-out clears local credentials and states that remote revocation is unconfirmed.

The Worker rejects the old client-defined strict JSON and Decisions question formats.
It does not substitute models, follow redirects or automatically retry. D1 stores
credential hashes, counters and accounting metadata. Chat text and planner records stay out of D1.

## Intent classification (`/v1/decisions`)

Send `{"input":"Remind me at 9 to open the travel app and check in"}` once for
an online turn. Only the latest submitted message belongs here. The body limit is
32 KiB, allowing even escaped JSON for 4,096 UTF-16 code units. The Worker trims
the string, requires 1–4,096 units, and rejects other fields, including questions,
history, tools, model, effort and run id, before accessing the rate and budget counters.

The Worker gives classification 600 ms from request receipt, leaving time for
the network within the client's 1.5 s deadline. Authentication, validation,
rate checks and the spending reservation always finish before this fallback.
A slow verdict returns `{"intent":"uncertain","confidence":0}` so the client
can continue with Responses. The Worker finishes accounting in the background
and discards the late verdict. It never starts a second model request itself.

The Worker sends one named `choice` question to the
[OpenAI Decisions API](https://developers.openai.com/api/docs/guides/decisions).
It owns the English instructions and labels. The model is `gpt-6-luna`. Reasoning
effort applies only to Responses. `GET /health` preserves the existing `agent` object
and exposes `decisions.model`, `question`, `type`, `intents` and `max_input_utf16`.

| Intent | Meaning |
| --- | --- |
| `reminder` | One or more tasks, including several actions under one reminder time |
| `event` | Calendar appointment, meeting or time block |
| `alarm` | Ring or wake the user at a stated time or after a delay |
| `edit` | Change an existing planner item |
| `tidy` | Explicitly clean up overdue reminders |
| `followup` | Answer a prior question or supply a pending detail |
| `query` | Ask about the user's own planner data |
| `chat` | Conversation, general questions or discussion without an instruction |
| `uncertain` | Mixed intents, missing required details, corrections, reported speech or ambiguity |

A successful response contains exactly the selected `intent` and the answer's
`confidence` in [0, 1]. The latter can differ from the probability for that label.
The phone checks the intent against its local rules. Only a successful local save
can produce an Added receipt. The Worker never executes planner tools or automatically
starts a Responses run. A refusal, unexpected model, malformed answer, invalid usage
or upstream failure returns a sanitized 502 without provider text. The Worker caps
upstream Decisions bodies at 64 KiB.

## Agent mode (`/v1/responses` with `tools_version`)

Phase P0 of `docs/engineering/ai-agent-architecture.md`. A body containing
`tools_version` is an agent step; any other body is refused (P4).

- Body: exactly `{input, tools_version, run_id, stream?}`, at most 256 KB. `input` is 1–256
  replayed items: `message` (roles `user`/`assistant`, text parts only), `function_call`
  (name must be a v1 tool), `function_call_output` and `reasoning`, passed upstream verbatim
  (ids, `phase` and `encrypted_content` included). `system`/`developer` roles,
  `instructions`, client `tools`/`tool_choice`, images/files, other item types and any other
  key (model, reasoning, store, text, service_tier, previous_response_id…) are rejected
  with 400 before any quota or budget is touched.
- The Worker injects the versioned prompt and the 12 strict tools from `agent-v1.mjs`
  (§1.3 table plus a nullable `why` on write tools, §3 O4) and fixes `gpt-6-luna`,
  `reasoning.effort: medium`, `store: false`, `include: [reasoning.encrypted_content]`,
  `parallel_tool_calls: true`, `tool_choice: auto` and 4096 output tokens. No `text.format`:
  the final reply is plain text and proposals come only from tool calls.
  `agent-v1.mjs` is the cacheable prefix; a change to the tools or their arguments needs a new
  `tools_version`. Tone-only prompt lines (the head-butler `persona`) are edited in place.
- `run_id` (8–64 of `[A-Za-z0-9_-]`, one per user message) is counted in the D1 `runs`
  table. Each run belongs to its creator (409) and has at most 6 steps
  (`run_step_limit`). There is no daily run limit.
- Upstream timeout is 30 s per step; the abort signal is meant to cover a streamed body too (fetch spec behavior, not exercised offline). Responses up to 4 MB.
- `stream: true` passes the upstream SSE through unchanged. The Worker reads the upstream
  stream to its end inside `ctx.waitUntil` even if the phone disconnects or stalls, then
  settles the ledger from the `response.completed`/`incomplete`/`failed` usage; a stream
  without a usage receipt keeps its reservation as `unknown`.
- An upstream 400 (OpenAI rejected the request before generating) releases the
  reservation and returns `upstream_rejected` with OpenAI's code/param/message.

## Quotas and evaluation budget

Atomic D1 counters enforce 6 Responses steps per run, 20 combined Decisions and
Responses requests per minute per user and 10 voice requests per minute per user.
Classification uses the existing `agent-minute:` counter and reservation ledger.
It never creates a row in `runs`, consumes a Responses step or increases `runsUsed`.
Voice requests use the shared reservation ledger and
OpenAI `gpt-transcribe` at USD0.0045/minute. A missing duration receipt keeps the
reservation. Audio and transcripts are never written to D1. The phone records up
to 90 seconds and returns an editable draft. Only sending it starts an Ask turn. Signup is limited to 100 active accounts and 3 registrations/day/IP; login is rate
limited per IP and username. Account deletion does not refund global model spending.
Per-minute counters live in the `buckets` table as `login:`, `account-login:` and
`agent-minute:` and `voice-minute:` keys ending in `:<minute>`. A daily Cron Trigger (`17 4 * * *` UTC,
`scheduled()` → `expireBuckets`) deletes those older than 10 minutes in batches of 500
(at most 20 batches per run). `signup:<ip>` rows enforce the registration limit and are
never expired.

The global table started with the exact prior conservative evaluation spend
USD0.023951 and a USD0.50 cumulative ceiling. On 2026-10-31 the owner approved raising
the ceiling to **USD5.00** (architecture doc §4.7): one `UPDATE budget SET ceiling=5000000`,
from used 312805 / ceiling 500000 to used 312805 / ceiling 5000000 (micro-dollars);
`used` was not touched. The pending call and its USD0.01 reservation share one
D1 transaction. For Decisions that batch also enforces the shared per-minute
quota. A successful Decisions response can return while `waitUntil`
settles the charge. The reservation stays in force until settlement completes.
A valid usage receipt replaces that reservation with the cost rounded up once to
whole microdollars, even when a valid receipt accompanies a refused classification.
The [standard Luna rates](https://developers.openai.com/api/docs/pricing) per million
tokens are USD0.10 for ordinary input, USD0.01 for cache reads and USD0.125 for
30-minute writes. The [usage details](https://developers.openai.com/api/docs/guides/prompt-caching)
include both reads and writes in `input_tokens`, so subtract them before pricing ordinary
input. Responses also reports any 12-hour writes (USD0.25/M) and charges USD0.50/M
for output including reasoning. [Decisions](https://developers.openai.com/api/docs/guides/decisions#pricing-and-availability)
supports 30-minute writes only and has no output charge. An upstream HTTP 400 releases
the reservation. Unknown charges retain the reservation across restarts.
Denied calls never reach OpenAI. Never reset the table, recreate the
database or raise the ceiling beyond an explicit owner budget decision.

## Verification and operations

`npm ci && npm test && npm audit --audit-level=high` runs offline workerd/D1 tests
with no paid API calls. The production module has no npm runtime dependencies.
Pinned dev dependencies and security overrides are in package-lock.json. The local
Miniflare test compatibility date is 2026-07-30 (its stable runtime); deployed Worker
compatibility is 2026-10-29. No date-specific Worker feature is used.

`python3 smoke.py --output <fresh-private-results>/https-e2e.json` is the one live
end-to-end check: register and log in a synthetic account, send one paid agent step
(`tools_version: v1`, a fresh `run_id`), verify `runsUsed` is 1, log out, delete the
account and confirm both sessions are rejected. It always attempts deletion of its
synthetic account, refuses to overwrite a receipt and never prints passwords/tokens.
Each run uses one of the 3 registrations/day/IP. Requests identify the client honestly as
TodayAPISmoke; the default Python-urllib user agent is rejected by Cloudflare 1010.
The receipt records the actual health response, model and reasoning effort returned
by Responses and checks them against the advertised settings and the account session.
Add `--decision` to send one additional paid synthetic classification. This checks the
two-field answer and verifies that `runsUsed` is still zero before the Responses step.
The app uses Today-iOS as its client identifier. No Cloudflare security setting was widened.

Deployment uses the existing authorized Wrangler profile, `wrangler d1 execute DB
--remote --file schema.sql` and `wrangler deploy`. Schema is additive/idempotent;
its INSERT OR IGNORE never resets existing accounting. Upload secret values through
private stdin, never command-line literals or committed files. Reapply no schema or
secret unless required by a reviewed change.

Evidence of the deployed agent mode is in the dated QA reports
`docs/qa/agent-p0-20261031.md` and `docs/qa/agent-p4-20261101.md`.

For a bounded capture check, append `--capture text` or `--capture voice` to
the smoke command. Both modes send five synthetic Mandarin requests to the live
agent. Voice mode also generates five short M4A files locally with macOS speech
synthesis and sends them through the authenticated transcription route. The
first clip runs independently of the agent probe. Inspect the saved transcripts
and item times. Automated checks cover the first tool selection and item kinds
only. No planner tools run and no calendar, reminders or alarms are written.
