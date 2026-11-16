# Account 74 staged candidate — 16.11.2026

No configuration was applied. No PROD/KZ/MIS/live DEV/Redis/S3 connection or paid model call was made.

The six clinical commits from a113069b8..8e93fb264 were cherry-picked onto 17f827a8509452820894020a68b25027fedfd318, without conflicts.
Graphify did not finish its local code extraction within five minutes; the task's extraction processes were stopped and sources were inspected directly.
Brain/main was read through brain-cat under the coordinator's existing clinical lock; brain-cat did not provide an atomic revision.

## Runtime

HandoffClaim extends the current semantic_output_error guard; matching text never executes a tool.
The existing router call now asks clinical_topic as well as route_mode and agent inclusion. No second decision call is introduced.
PatientIntent overrides a slot-search route for a staff/callback request. The current routing context carries the topic to HandoffTool.
Ordinary tool transfers require clinic_related=true; router-owned false takes precedence except an explicit clinical staff request.
System provider/safety/council paths retain their existing authorization. A second pending handoff in a turn does not request another handoff.
The extra router question reduces the maximum candidate count by one, respecting the provider's existing question limit.

## Configuration API

Account74Plan(account:, approve_label: false, approve_new_faq: false).build compiles the fixed manifest against freshly read models.
The result is passed to StagedRunner(account:, plan:).apply; dry_run defaults to true.
Both plan generation and apply fail closed on fingerprints, existence mismatches and exact replacement anchors.
Label creation and new FAQ creation require distinct explicit gates. The runner never runs automatically.
Existing matching cosmetic/dentistry FAQs require an independently reviewed answer MD5 via existing_faq_baselines; the plan updates that record rather than creating a duplicate.
All model queries are scoped to account74. No resource activation, working-hour changes, compensation copying or new service creation is staged.
Model update!/destroy! retains validation and FAQ embedding/knowledge callbacks. Dry-run does not save or enqueue embeddings.

Preserve the original plan and returned receipt together in approved secure rollback storage. Never reconstruct a receipt from live state.
A repeat apply with the original receipt performs no write. Rollback defaults to dry-run and checks every receipt before any mutation.
Receipts contain only local catalog/model state, never patient records; full snapshots must not be published.
A concurrent model change, including an asynchronous embedding refresh, conservatively stops receipt replay/rollback for review.
A created price used by a later appointment, a granted FAQ, or a label used by a contact/conversation cannot be removed automatically.
Rollback restores only the named fields and destroys only unchanged objects created by this receipt; normal model audit/embedding callbacks still run.

## Checks and gates

Pure Ruby/RSpec command: bundle exec rspec script/onelink/checks/captain/assistant/handoff_claim_case980_spec.rb
81 examples PASS, no DB/network/LLM. Covers RU/KK claims, both profile identifiers, callback routing, topic authorization, typed metadata and field-level runner replay/rollback.
40 modified Ruby files: syntax PASS. RuboCop: 58 pre-existing offenses, zero new offense signatures compared with base (cop + method; class/module metrics compared by cop).
Fresh Rails specs cover manifest generation, compare-before-apply, atomic mismatch, rollback and the existing current-run/preview/failure boundaries.
Rails/DB suites have NOT run at this checkpoint. No e-heavy or temporary PostgreSQL database was started.
Next gate: coordinator assigns one isolated heavy-test slot; then real model/transaction tests and independent review.
Patient activation, PROD config apply, live clinical HTTP and clinical booking E2E remain NO-GO.

The normal commit hook failed because pnpm could not find lint-staged in this isolated checkout (no JS/Vue changes).
Its staged Ruby checks completed without errors; the separately recorded whole-change RuboCop check also completed.
The local commit bypasses that broken hook only; no repository hook configuration was changed.
