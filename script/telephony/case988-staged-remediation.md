# Case 988: staged remediation, 16.11.2026

Status: STAGED ONLY. No remote calls or live mutations performed by this change.
Scope: selected, independently identified OneLink-provisioned SIP trunk endpoints;
plus the Wazo outcall congestion branch. No user endpoints, registrations, auth,
contacts, routes, trust flags, database rows or historical calls are changed.
An independent review and explicit owner approval are required before KZ/PROD apply.

## 1. Trunk Caller ID

Deploy the application fix first, otherwise provisioning reinstalls the bad option.
The upsert now omits endpoint `callerid` on creation and removes the managed key
from existing options on update. `trust_id_inbound=yes` and outbound per-route
`caller_id` remain. Operator provisioning has no callerid override; the API client
sends PUT JSON without merging options locally. No second trunk writer was found.

Use `Telephony::Wazo::TrunkCallerIdRemediation` with an already scoped Confd client.
Stage one endpoint at a time, using explicit endpoint UUID, exact expected name,
trunk ID and tenant UUID from an owner-reviewed inventory. Never select by prefix
alone. Do not auto-discover across tenants. The plan verifies the actual trunk
association and endpoint tenant before reading the options.

`plan(...)` is read-only. Save its complete return value before apply in an
operator-owned file with mode 0600, outside Git and outside this repository.
Do not log it: runtime options can contain tenant information. Save hashes of
that artifact in the operational receipt, without endpoint names or credentials.
The only delta must be deletion of every exact `['callerid', '<unknown>']` pair.
Other callerid values, repeated keys, order and all unrelated options survive.
The plan is the exact rollback artifact; do not regenerate it after applying.

`apply(plan)` and `rollback(plan)` default to dry-run and make no PUT or reload.
Real transitions require `dry_run: false`. They recheck tenant, association, name
and the complete options array, then PUT only `endpoint_section_options`.
The complete array must equal either the saved before or after array. Any other
state stops, including drift before rollback. Confd has no CAS/ETag in this
client: hold the provisioning/configuration maintenance lock throughout the
read/PUT/verification window. Without that lock do not apply.

Supply a mandatory runtime verifier callable `(plan, target_side)`; no permissive
default exists. Before execution its implementation must receive independent review.
It must check Confd health, the generated PJSIP endpoint section, and the loaded
endpoint. Check that Confd's normal config regeneration/reload has completed.
If runtime is stale, use a separately approved `asterisk -rx 'pjsip reload'`,
then repeat checks; never restart Asterisk, Wazo, registrations or containers.
Return true only when the generated section matches the target options and the
endpoint remains available with its prior trust, transport and routing settings.
`pjsip show endpoint` alone is insufficient: it can show default `unknown` even
without an explicit callerid directive. Check the generated section itself.

After PUT the service GETs Confd and invokes the verifier even on an unchanged
replay. Any failed check raises and stops the batch. An HTTP timeout can mean the
write succeeded: retain the artifact, reread and use the same plan; never blindly
retry a whole batch. No automatic compensating writes occur. Approved rollback
uses the saved before array through the same checks and verifier, restoring even
the original pair ordering. Endpoint/trunk deletion, rebinding or drift stops it.
Token revocation belongs in the operator's ensure block via `client.revoke_token!`.

## 2. False outbound answer: selected remedy is the dialplan

Source inspection: CallLogSyncService clears answer evidence for `answered=false`
and maps unanswered outbound CDRs to no_answer. However, its answered-group guard
skips an unanswered CDR when a browser leg already has answered_at.
WebphoneService submits Janus/SIP events; ingestion treats their answered timestamp
as answer evidence. Generic reconciliation handles stale/open calls; it does not
correct this completed terminal session from authoritative external-leg evidence.
Therefore changing only CDR normalization would not repair this case.

Do not add a duration threshold: a genuine subsecond answer also rounds to 0.
Do not blindly downgrade answered groups: a different routing hop may be unanswered.
Historical corrections require separately scoped physical-call evidence and approval.

The exact staged source delta is:

```diff
-Playback(congestion-call)
+Playback(congestion-call,noanswer)
```

Apply only in the reviewed outbound redial/congestion exhaustion branch, with
its existing subsequent Hangup unchanged. Do not change Dial(), Answer(), bridge
handling, participants or answered timestamps. `noanswer` suppresses Playback's
implicit Answer; it does not undo an already answered channel.

Stage via `Telephony::Wazo::CongestionNoanswerRemediation.plan(source,
expected_sha256: ...)`. The service works on strings only; it cannot read or write
live files, reload a server or execute commands. It requires an exact SHA256 and
exactly one old Playback occurrence. `render(current, plan)` computes the apply
bytes; `render(current, plan, rollback: true)` computes exact original bytes.
Both reject unexpected drift and tampered deltas; both permit unchanged replay.

Pinned source (coordinator RO evidence, independently hash-checked here):
`/usr/share/wazo-asterisk-config/dialplan/extensions_lib_outcall.conf`.
Before SHA256: `88f309f72c7d493757f34ce476e4b89099c876e01208107a966b4b08ec1c3331`.
After SHA256: `06458976643f7774d42f3794a304566b4ee7ff30ea11c16926817dbcfca4bd75`.
The read-only check computed the after hash in memory; it did not write the source.
Line 69 starts `redial`; line 70 tests the next trunk; line 71 is the Playback;
line 72 is the unchanged Hangup. Both CONGESTION and CHANUNAVAIL route to redial.
BUSY has its separate `Playback(busy-call)` and is OUTSIDE this delta; it may
produce a similar implicit answer and requires its own evidence/approval.
The same applies to `Playback(user-invalid)`: leave it unchanged in this scope.
Do not claim this narrowly scoped fix handles every source of false answers.

Before live approval, record owner/mode, package owner, include order and any
Confd generator ownership in the private runtime manifest. Confirm the loaded
`outcall,redial` branch using `asterisk -rx 'dialplan show outcall'`.
The pinned /usr/share source is package-managed: preserve a private before copy
and retain this delta as an upgrade check. If a generator also owns the file,
patch its authoritative template through the approved persistent mechanism.
Require both exact hashes above; any package update/source drift stops this plan.

With the configuration lock held, save exact original bytes and metadata outside
Git, compare the source to staged before, atomically install rendered after bytes
preserving metadata, then use separately approved `asterisk -rx 'dialplan reload'`.
Verify `dialplan show outcall` resolves the congestion branch to
`Playback(congestion-call,noanswer)`, with unchanged priorities and Hangup.
On failure stop; compare current source to staged after before restoring saved
before bytes and metadata, reload dialplan, and verify the original branch.
Never overwrite concurrent edits; never reload/restart unrelated services.
A package update can replace the template: add this exact delta to upgrade checks.

## 3. Acceptance gate (not executed here)

Use an isolated Asterisk/Wazo lab before proposing live approval:

| Case | Required result |
| --- | --- |
| From-only inbound, both selected lines | Real synthetic caller survives endpoint, CEL, CDR and browser |
| Trusted PAI inbound | Supplied identity survives; trust flag unchanged |
| Offline missed inbound | Known caller creates one missed call after CDR poll |
| Exhausted outbound, no callee answer | No ANSWER/200 OK from congestion Playback; CDR false/null; OneLink no_answer |
| Real answer then hangup after 200 ms | CDR true/non-null; OneLink completed with 0 rounded seconds |
| Real longer answer | Existing completed behavior and audio remain |
| Busy/unavailable/cancel | No new answered event; terminal reason stays consistent |
| Reapply / rollback | No extra PUT on replay; exact original arrays/bytes restored |

Transport-safe early media audio can differ by carrier/client. Do not add
Progress(), fake answers or extra routing without a separate evidenced need.
Existing false completed records remain unchanged by this staged remedy.

Asterisk documents the implicit answer and the `noanswer` option:
https://docs.asterisk.org/Latest_API/API_Documentation/Dialplan_Applications/Playback/

## Local verification

Pure RSpec covers creation/upsert, exact bad-pair deletion, custom callerid,
repeated options, dry-run, replay, rollback, tenant/trunk/name guards, drift,
tampered plans, Confd readback and required runtime verification.
Dialplan specs cover exact bytes, stale hashes, ambiguous source, drift and rollback.
Two Rails CDR regressions cover true subsecond answer and authoritative non-answer;
they require the separately granted heavy-test slot. No frontend changed.
Graphify was requested; it produced no usable result in this session. Source
inspection, not graph output, supports the findings above.

Pre-heavy checkpoint: pure RSpec 14/14 PASS; webphone CallEnd Vitest 5/5 PASS;
Ruby syntax PASS; RuboCop 0 new offenses (16 current, 19 on exact base, normalized
by cop/message with numeric measurement changes accounted for). Existing class
length decreased by one; new remediation services/specs have no offenses.
The Vitest jsdom media warnings did not fail tests. Rails CDR specs are NOT run.
At this checkpoint: no e-heavy invocation, Rails boot, DB creation or paid LLM call.
Subsequently the coordinator authorized the isolated heavy slot and supplied the
live dialplan source; one SSH read-only hash computation confirmed both hashes.
Graphify was blocked on its shared file lock; the local waiting query was cancelled.

## V2: browser CANCEL and anonymous identities

The dashboard FloatingCallWidget uses the existing useCallSession composable;
its visual component, public controls, status presentation and layout stay intact.
Design-system surface: dashboard; behavior recipe: preserve the existing widget,
reuse its terminal/dismiss flow (catalogue existing-element behavior exception).
Source example: app/javascript/dashboard/components/widgets/FloatingCallWidget.vue.
No new visual pattern, strings or controls are introduced.

A scoped pending-incoming entry records Janus disconnect while the incoming POST
is pending. After its canonical reference arrives, the existing terminal flow sends
release and clears the store instead of adding a stale ringing card. The pending
entry is removed in finally, and a different registration cannot cancel this call.
The current API calls this release endpoint `/webphone/reject`, not `/hangup`.
No parallel termination endpoint was added.

On a validated new Wazo INVITE, the account-user transaction closes only unclaimed,
unanswered ringing sessions on that exact operator profile with a different
nonempty Janus reference. The session row lock fences concurrent answer updates.
Connecting/answered calls, other profiles, providers and same-reference retries
remain protected. An answered operator returns OPERATOR_BUSY; the client preserves its active SIP
device for this error while retaining stale-registration cleanup for other 409s. Normal event ingestion
records the old call as missed with superseded_browser_sip_invite, including timeline
updates. Raw Janus release resolves only a unique Wazo inbound session of the
authenticated operator's enabled browser profiles, then uses its canonical reference.

Contact creation now uses one CallContactIdentity normalizer for both incoming and
outgoing recovery. Invalid/hidden numbers never become Contact.phone_number.
Anonymous ContactInbox source IDs derive from inbox and call reference,
so retry is idempotent and separate anonymous calls do not become one patient.
The contact phone and identifier stay nil, preserving the existing unknown-caller
label instead of showing an internal hash in the conversation header.
Valid E.164 identity and outbound alias lookup retain their existing behavior.
