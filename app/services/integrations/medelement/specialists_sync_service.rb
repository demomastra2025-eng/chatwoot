class Integrations::Medelement::SpecialistsSyncService
  attr_reader :returned_codes

  LAST_SEEN_AT_KEY = 'medelement_last_seen_at'.freeze
  SPECIALIST_CODE_KEY = 'medelement_specialist_code'.freeze
  MISSING_GRACE_PERIOD = 7.days

  def initialize(account:, client:, configuration:, **options)
    @account = account
    @client = client
    @configuration = configuration
    source = options[:source]
    @specialists = source&.fetch(:specialists, nil)
    @source_cabinets = Array(source&.fetch(:cabinets, nil))
    @now = options.fetch(:now, Time.current)
    @conflict_tracker = options[:conflict_tracker]
  end

  def perform
    @deadline = Integrations::Medelement::RequestRetryPolicy.current_near_deadline
    @deadline&.remaining_db_ms!
    rows = specialists || Integrations::Medelement::SpecialistsSnapshotService.new(client: client).perform
    normalized_rows = Array(rows).map { |payload| normalized_payload(payload) }
    if normalized_rows.empty?
      raise Integrations::Medelement::SpecialistsSnapshotService::IncompleteSnapshotError,
            'Medelement specialists snapshot is empty'
    end

    @cabinet_resolver = Integrations::Medelement::RequestDeadline.with_db_transaction(Scheduling::Resource, @deadline) do
      Integrations::Medelement::CabinetSnapshotResolver.new(
        account: account, source_cabinets: source_cabinets, specialist_rows: normalized_rows, conflict_tracker: conflict_tracker
      )
    end
    sync_inventory(normalized_rows)
  ensure
    @deadline = nil
  end

  private

  attr_reader :account, :cabinet_resolver, :client, :configuration, :conflict_tracker, :now, :source_cabinets,
              :specialists

  def sync_inventory(normalized_rows)
    provider_codes = normalized_rows.filter_map { |payload| payload['specialistCode'].to_s.presence }.uniq
    imported_codes = normalized_rows.filter_map { |payload| sync_specialist!(payload) }
    @returned_codes = imported_codes
    not_returned_count, unlinked_count = Integrations::Medelement::RequestDeadline.with_db_transaction(Scheduling::Resource, @deadline) do |refresh|
      missing = record_not_returned_specialists!(provider_codes, refresh)
      deactivate_missing_specialists!(provider_codes, refresh)
      refresh.call
      [missing, local_unlinked_count]
    end

    {
      provider_count: normalized_rows.size, imported_count: imported_codes.size,
      skipped_count: normalized_rows.size - imported_codes.size,
      not_returned_count: not_returned_count, local_unlinked_count: unlinked_count
    }
  end

  def sync_specialist!(payload)
    specialist_code = payload['specialistCode'].to_s
    specialist_name = payload['userName'].presence || payload['fullName'].presence
    return log_skipped_specialist('missing_specialist_code', payload: payload) if specialist_code.blank?
    return log_skipped_specialist('missing_name', specialist_code, payload: payload) if specialist_name.blank?

    Integrations::Medelement::RequestDeadline.with_db_transaction(Scheduling::Resource, @deadline, always_tx: true) do |refresh|
      resource = find_resource(specialist_code) || account.scheduling_resources.new(inherit_working_hours_from_account: false)
      resource.assign_attributes(specialist_attributes(resource, payload, specialist_code, specialist_name))
      refresh.call
      resource.save!
      refresh.call
      work_rules_sync_service.perform(resource)
    end
    specialist_code
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ArgumentError => e
    log_skipped_specialist(e.class.name, specialist_code, payload: payload)
  end

  def specialist_attributes(resource, payload, specialist_code, specialist_name)
    attributes = {
      account: resource.account || account,
      name: specialist_name,
      timezone: payload['timezone'].presence || configuration.time_zone,
      slot_duration_min: slot_duration(payload, resource),
      active: resource.deleted_from_scheduling? ? false : specialist_active?(payload),
      custom_attributes: resource.custom_attributes.merge(resource_custom_attributes(resource, payload, specialist_code))
    }
    attributes[:specialty] = payload['specialty'] if payload['specialty'].present?
    attributes
  end

  def find_resource(specialist_code)
    account.scheduling_resources.find_by("custom_attributes ->> '#{SPECIALIST_CODE_KEY}' = ?", specialist_code.to_s)
  end

  def resource_custom_attributes(resource, payload, specialist_code)
    {
      'medelement_cabinets' => cabinet_resolver.cabinets_for(resource, payload),
      LAST_SEEN_AT_KEY => now.iso8601,
      'medelement_reception_time' => payload['receptionTime'],
      'medelement_schedule_published' => schedule_published_value(payload),
      SPECIALIST_CODE_KEY => specialist_code
    }
  end

  def deactivate_missing_specialists!(seen_codes, refresh = nil)
    refresh&.call
    medelement_resources.active.find_each do |resource|
      next if seen_codes.include?(resource.custom_attributes[SPECIALIST_CODE_KEY].to_s)

      refresh&.call
      resource.update!(active: false)
    end
  end

  def record_not_returned_specialists!(seen_codes, refresh = nil)
    not_returned = medelement_resources.available_for_scheduling
    not_returned = not_returned.where("custom_attributes ->> '#{SPECIALIST_CODE_KEY}' NOT IN (?)", seen_codes) if seen_codes.present?
    not_returned.find_each do |resource|
      refresh&.call if conflict_tracker
      specialist_code = resource.custom_attributes[SPECIALIST_CODE_KEY]
      conflict_tracker&.record!(
        phase: 'specialists', entity_type: 'specialist', conflict_type: 'specialist_not_returned',
        entity_key: specialist_code, severity: 'warning', details: not_returned_details(resource, specialist_code)
      )
    end
    refresh&.call
    not_returned.count
  end

  def local_unlinked_count
    account.scheduling_resources.available_for_scheduling
           .where("NULLIF(custom_attributes ->> '#{SPECIALIST_CODE_KEY}', '') IS NULL").count
  end

  def not_returned_details(resource, specialist_code)
    {
      reason: 'Specialist linked in One Link was not returned by the Medelement timetable API',
      resource_id: resource.id,
      specialist_code: specialist_code,
      specialist_name: resource.name,
      last_seen_at: resource.custom_attributes[LAST_SEEN_AT_KEY]
    }.compact
  end

  def log_skipped_specialist(reason, specialist_code = nil, payload: {})
    entity_key = specialist_code.presence || "missing:#{reason}"
    conflict_tracker&.record!(
      phase: 'specialists',
      entity_type: 'specialist',
      conflict_type: 'invalid_specialist',
      entity_key: entity_key,
      severity: 'error',
      details: {
        reason: reason,
        specialist_code: specialist_code,
        specialist_name: payload['userName'].presence || payload['fullName'].presence,
        specialty: payload['specialty'].presence
      }.compact
    )
    Rails.logger.warn(
      "[MEDELEMENT::SPECIALISTS_SYNC] Skipping specialist for account=#{account.id} " \
      "entity_digest=#{Integrations::Medelement::ErrorSanitizer.digest(entity_key)} reason=#{reason}"
    )
    nil
  end

  def medelement_resources
    account.scheduling_resources.where("NULLIF(custom_attributes ->> '#{SPECIALIST_CODE_KEY}', '') IS NOT NULL")
  end

  def normalized_payload(payload)
    row = payload.to_h.with_indifferent_access
    row['specialistCode'] = row['specialistCode'].to_s if row.key?('specialistCode')
    row
  end

  def schedule_published_value(payload)
    key = %w[isSchedulePublished schedulePublished active].find { |candidate| payload.key?(candidate) }
    payload[key] if key
  end

  def slot_duration(payload, resource)
    value = payload['slotDurationMin'].presence || payload['receptionTime'].presence || resource.slot_duration_min
    value.to_i.clamp(Scheduling::Constants::MIN_DURATION_MINUTES, Scheduling::Constants::MAX_DURATION_MINUTES)
  end

  def specialist_active?(payload)
    value = schedule_published_value(payload)
    return true if value.nil?

    ActiveModel::Type::Boolean.new.cast(value)
  end

  def work_rules_sync_service
    @work_rules_sync_service ||= Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account)
  end
end
