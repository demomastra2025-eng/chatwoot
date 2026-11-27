class Integrations::Medelement::ConflictTracker
  def initialize(sync_run:)
    @sync_run = sync_run
    @resolution_exclusions = Hash.new { |exclusions, key| exclusions[key] = [] }
  end

  def record!(phase:, entity_type:, conflict_type:, entity_key:, **options)
    entity_key_digest = Integrations::Medelement::ErrorSanitizer.digest(entity_key)
    fingerprint = conflict_fingerprint(phase, entity_type, conflict_type, entity_key_digest)
    attributes = {
      phase: phase,
      entity_type: entity_type,
      conflict_type: conflict_type,
      severity: options.fetch(:severity, 'warning'),
      details: options.fetch(:details, {})
    }

    persist_conflict(fingerprint, entity_key_digest, attributes)
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def resolve_absent!(phase, entity_keys: nil)
    scope = conflict_scope.open.where(phase: phase).where.not(last_sync_run_id: sync_run.id)
    if entity_keys
      entity_key_digests = entity_keys.map { |entity_key| Integrations::Medelement::ErrorSanitizer.digest(entity_key) }
      scope = scope.where(entity_key_digest: entity_key_digests)
    end
    apply_resolution_exclusions(scope, phase).find_each(&:resolve_automatically!)
  end

  # Keep a prior conflict open when this snapshot included its entity but the row was not reconciled.
  # Store only a digest; provider identifiers remain transient and are never added to sync-run state.
  def preserve_open_conflict!(phase:, entity_type:, conflict_type:, entity_key:)
    key = [phase.to_s, entity_type.to_s, conflict_type.to_s]
    resolution_exclusions[key] << Integrations::Medelement::ErrorSanitizer.digest(entity_key)
  end

  private

  attr_reader :resolution_exclusions, :sync_run

  def conflict_fingerprint(phase, entity_type, conflict_type, entity_key_digest)
    Integrations::Medelement::ErrorSanitizer.digest(
      [sync_run.account_id, sync_run.hook_id, phase, entity_type, conflict_type, entity_key_digest].join(':')
    )
  end

  def persist_conflict(fingerprint, entity_key_digest, attributes)
    Integrations::Medelement::SyncConflict.transaction(requires_new: true) do
      conflict = conflict_scope.lock.find_or_initialize_by(fingerprint: fingerprint)
      assign_conflict(conflict, entity_key_digest, attributes)
      conflict.save!
      conflict
    end
  end

  def assign_conflict(conflict, entity_key_digest, attributes)
    now = Time.current
    sanitized_details = Integrations::Medelement::ErrorSanitizer.sanitize_details(attributes[:details])
    reopen_ignored = ignored_phone_owner_changed?(conflict, attributes[:conflict_type], sanitized_details)
    conflict.assign_attributes(
      attributes.merge(
        hook: sync_run.hook,
        entity_key_digest: entity_key_digest,
        details: sanitized_details,
        first_sync_run: conflict.first_sync_run || sync_run,
        last_sync_run: sync_run,
        first_seen_at: conflict.first_seen_at || now,
        last_seen_at: now,
        occurrences: conflict.persisted? ? conflict.occurrences + 1 : 1
      )
    )
    reopen_resolved_conflict(conflict, force_reopen: reopen_ignored)
  end

  def reopen_resolved_conflict(conflict, force_reopen: false)
    conflict.status = 'open' if conflict.new_record? || conflict.resolved? || force_reopen
    return unless conflict.open?

    conflict.resolved_at = nil
    conflict.resolved_by = nil
    conflict.resolution_note = nil
  end

  def ignored_phone_owner_changed?(conflict, conflict_type, sanitized_details)
    return false unless conflict_type.to_s == 'phone_owned_by_another_contact' && conflict.ignored?

    previous_conflicting_id = Integer(conflict.details.to_h['conflicting_contact_id'], exception: false)
    current_conflicting_id = Integer(sanitized_details['conflicting_contact_id'], exception: false)
    current_conflicting_id.present? && previous_conflicting_id != current_conflicting_id
  end

  def apply_resolution_exclusions(scope, phase)
    resolution_exclusions.reduce(scope) do |current_scope, ((excluded_phase, entity_type, conflict_type), excluded_key_digests)|
      next current_scope unless excluded_phase == phase.to_s && excluded_key_digests.any?

      conflicts = current_scope.klass.arel_table
      exclusion = conflicts[:entity_type].eq(entity_type)
                                         .and(conflicts[:conflict_type].eq(conflict_type))
                                         .and(conflicts[:entity_key_digest].in(excluded_key_digests.uniq))
      current_scope.where(Arel::Nodes::Not.new(exclusion))
    end
  end

  def conflict_scope
    Integrations::Medelement::SyncConflict.where(account_id: sync_run.account_id, hook_id: sync_run.hook_id)
  end
end
