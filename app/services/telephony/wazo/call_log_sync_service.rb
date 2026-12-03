# frozen_string_literal: true

require 'digest'
require 'fileutils'

class Telephony::Wazo::CallLogSyncService # rubocop:disable Metrics/ClassLength
  PAGE_SIZE = 100
  MAX_PAGES = 100
  OVERLAP = 5.minutes
  INITIAL_LOOKBACK = 24.hours
  CURSOR_TTL = 2.days

  def self.global_sync_enabled?
    %w[false 0].exclude?(ENV['TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED'].to_s.strip.downcase)
  end

  def self.sync_enabled_for_connection?(connection)
    return false unless global_sync_enabled? && connection_ready?(connection)

    return false if opted_out?(connection)
    return false unless parse_timestamp(connection.metadata.to_h['wazo_call_log_sync_not_before']) && route_configured?(connection)

    Telephony::Wazo::ApiClient.for_connection(connection)
    true
  rescue Telephony::Error, ArgumentError, URI::InvalidURIError
    false
  end

  def self.connection_ready?(connection)
    connection.present? && connection.status == 'active' && connection.provider_kind == 'wazo' && connection.provisioning_status == 'ready'
  end

  def self.opted_out?(connection)
    meta = connection.metadata.to_h
    disabled = ENV.fetch('TELEPHONY_WAZO_CALL_LOG_SYNC_DISABLED_CONNECTION_IDS', '').split(',').map(&:strip)
    # Ignore the obsolete positive allowlist: onboarding no longer requires an environment edit.
    meta['wazo_call_log_sync_disabled'] == true || meta['wazo_call_log_sync_enabled'] == false || disabled.include?(connection.id.to_s)
  end

  def self.route_configured?(connection)
    meta = connection.metadata.to_h
    return true if Integer(meta['wazo_group_id'].to_s, exception: false).to_i.positive? || meta['wazo_incall_context'].present?

    bindings = connection.number_bindings.where(account_id: connection.account_id, provider: 'wazo', provisioning_status: 'ready').to_a
    bindings.one? && Telephony::NumberBinding.normalize_phone_number(bindings.first.phone_number).present?
  end

  def self.parse_timestamp(value)
    return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

    Time.iso8601(value.to_s) if value.present?
  rescue ArgumentError, TypeError
    nil
  end

  def self.cursor_key_for(connection_id)
    "telephony:wazo:cdr:cursor:#{connection_id}"
  end

  def self.read_cursor(connection)
    parse_timestamp(connection.metadata.to_h['wazo_call_log_last_synced_at']) ||
      parse_timestamp(Rails.cache.read(cursor_key_for(connection.id)))
  end

  def self.seed_cursor!(connection, at: Time.current)
    timestamp = parse_timestamp(at)
    raise ArgumentError, 'Invalid Wazo CDR cursor timestamp' unless timestamp

    connection.with_lock do
      meta = connection.metadata.to_h
      previous = parse_timestamp(meta['wazo_call_log_last_synced_at'])
      timestamp = [previous, timestamp].compact.max
      connection.update!(metadata: meta.merge('wazo_call_log_last_synced_at' => timestamp.utc.iso8601(6)))
    end
    Rails.cache.write(cursor_key_for(connection.id), timestamp, expires_in: CURSOR_TTL)
    timestamp
  end

  def self.clear_cursor!(connection)
    connection.clear_wazo_call_log_cursor!
    Rails.cache.delete(cursor_key_for(connection.id))
  end

  def initialize(connection:, client: nil)
    @connection = connection
    @client = client
  end

  def perform
    return :disabled unless self.class.sync_enabled_for_connection?(connection)
    return :no_bindings if bindings.empty?

    begin
      sync_cdrs!
      :synced
    ensure
      revoke_client_token!
    end
  end

  private

  attr_reader :connection

  def sync_cdrs!
    raise 'Wazo CDR tenant is not configured' if expected_tenant_uuid.blank?

    until_time = Time.current
    from = sync_from_time(until_time)
    offset = 0
    skipped = 0

    MAX_PAGES.times do
      rows = fetch_cdr_page(from, until_time, offset)
      rows.each { |row| skipped += 1 unless ingest(row) }
      return finish_cdr_sync!(until_time, skipped) if rows.size < PAGE_SIZE

      offset += PAGE_SIZE
    end
    Rails.logger.warn("WAZO_CDR_SYNC_PAGE_LIMIT connection_id=#{connection.id} skipped=#{skipped}")
  end

  def fetch_cdr_page(from, until_time, offset)
    response = client.cdr(from: from, until_time: until_time, limit: PAGE_SIZE, offset: offset)
    rows = response['items'] if response.is_a?(Hash)
    raise 'Wazo CDR response has no items array' unless rows.is_a?(Array)

    rows
  end

  def finish_cdr_sync!(until_time, skipped)
    self.class.seed_cursor!(connection, at: until_time)
    Rails.logger.info("WAZO_CDR_SYNC connection_id=#{connection.id} skipped=#{skipped}")
  end

  def revoke_client_token!
    @client&.revoke_token!
  rescue StandardError => e
    Rails.logger.warn("[Telephony::Wazo::CallLogSyncService] Token cleanup failed: #{e.class.name}")
  end

  def client
    @client ||= Telephony::Wazo::ApiClient.for_connection(connection)
  end

  def expected_tenant_uuid
    Telephony::Wazo::ApiClient.for_connection(connection).tenant_uuid
  end

  def sync_not_before
    @sync_not_before ||= parse_time(connection.metadata.to_h['wazo_call_log_sync_not_before'])
  end

  def sync_from_time(until_time)
    cursor = self.class.read_cursor(connection)
    raw_from = (cursor || sync_not_before || (until_time - INITIAL_LOOKBACK)) - OVERLAP
    sync_not_before.present? ? [raw_from, sync_not_before].max : raw_from
  end

  def cursor_key
    self.class.cursor_key_for(connection.id)
  end

  def ingest(row) # rubocop:disable Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/MethodLength,Metrics/PerceivedComplexity -- Wazo v1/v24 CDR schema normalization
    return false unless row.is_a?(Hash)
    return false if foreign_tenant_row?(row)

    raw_direction = (row['direction'] || row['call_direction']).to_s.downcase
    lookup_direction = raw_direction == 'outbound' ? 'outbound' : 'inbound'
    return false if foreign_internal_context?(row, lookup_direction)

    binding, matched_did = find_binding(row, lookup_direction)
    return false unless binding && matched_did

    operator_extension = extract_operator_extension(row, lookup_direction)
    offline_incall = unanswered_incall_row?(row, raw_direction, operator_extension, binding, matched_did) ||
                     answered_group_incall_row?(row, raw_direction, binding, matched_did)
    direction = raw_direction == 'internal' && offline_incall ? 'inbound' : raw_direction
    return false unless %w[inbound outbound].include?(direction)
    return false if direction == 'inbound' && !incall_matches?(row, binding, matched_did)

    profile = resolve_operator_profile(row, direction, binding, operator_extension)
    return false if profile.nil? && !(offline_incall && operator_extension_permitted_for_offline?(operator_extension, binding))

    started_at = parse_time(row['date'] || row['start'])
    ended_at = parse_time(row['date_end'] || row['end'])
    return false unless started_at && ended_at
    return false if sync_not_before.present? && started_at < sync_not_before

    conversation_id = row['conversation_id'].to_s.presence
    cdr_id = row['id'].to_s.presence
    raw_cdr_ref = conversation_id || cdr_id
    return false unless raw_cdr_ref

    raw_caller = if direction == 'inbound'
                   row['source_exten'] || row['source_extension']
                 else
                   row['destination_exten'] || row['destination_extension']
                 end
    caller = normalize(raw_caller)
    caller ||= 'unknown' if direction == 'inbound' && anonymous_external_source?(row)
    return false unless caller

    cdr_ref = "wazo:cdr:#{raw_cdr_ref}"
    answered_at = operator_answered_at(row)
    voicemail = ActiveModel::Type::Boolean.new.cast(row['reached_voicemail']) || row['call_status'].to_s.casecmp?('voicemail')
    answered_at = nil if voicemail
    # Keep lookup and admission atomic with native SIP ingestion for this account/caller.
    intake_key = direction == 'inbound' ? Telephony::CallIntakeLock.inbound_key(caller, binding.inbox_id) : caller
    session = Telephony::CallIntakeLock.with_lock(account_id: connection.account_id, phone_number: intake_key) do # rubocop:disable Metrics/BlockLength
      existing = resolve_existing_session_for_cdr(
        { cdr_ref: cdr_ref, cdr_id: cdr_id, binding: binding, direction: direction, caller: caller,
          matched_did: matched_did, started_at: started_at, ended_at: ended_at,
          conversation_id: conversation_id, operator_extension: operator_extension, answered_at: answered_at }
      )
      # An unanswered routing hop carries no new evidence about an already answered call.
      if answered_at.nil? && existing.present? && group_already_answered?(existing)
        heal_sibling_default_did!(existing, matched_did) if direction == 'inbound'
        next nil
      end

      status = if answered_at
                 'completed'
               elsif direction == 'inbound'
                 'missed'
               else
                 'no_answer'
               end
      existing_route = existing&.metadata.to_h&.fetch('metadata', {}).to_h
      merged_cdr_ids = (Array(existing_route['wazo_cdr_ids']) + [cdr_id]).filter_map { |v| v.to_s.presence }.uniq
      merged_cdr_exts = (Array(existing_route['wazo_cdr_extensions']) + [operator_extension]).filter_map { |v| v.to_s.presence }.uniq
      logical_key = existing&.canonical_logical_call_key.presence || cdr_ref
      logical_group_ref = existing&.logical_call_group_ref.presence || existing&.external_call_ref || cdr_ref

      payload = {
        account_id: connection.account_id,
        inbox_id: binding.inbox_id,
        call_ref: existing&.external_call_ref || cdr_ref,
        event: status,
        status: status,
        provider: 'wazo',
        direction: direction,
        number_ref: binding.number_ref,
        from_number: direction == 'inbound' ? caller : matched_did,
        to_number: direction == 'inbound' ? matched_did : caller,
        started_at: started_at.iso8601,
        answered_at: answered_at&.iso8601,
        answered_by: ("user:#{profile.user_id}" if answered_at && profile),
        ended_at: ended_at.iso8601,
        occurred_at: ended_at.iso8601,
        duration: (ended_at - (answered_at || started_at)).to_i.clamp(0, 86_400),
        end_reason: ('voicemail' if voicemail),
        metadata: {
          wazo_cdr_ref: existing_route['wazo_cdr_ref'].presence || cdr_ref,
          wazo_conversation_id: conversation_id || existing_route['wazo_conversation_id'],
          wazo_cdr_ids: merged_cdr_ids.presence,
          wazo_cdr_extensions: merged_cdr_exts.presence,
          logical_call_key: logical_key,
          call_group_key: logical_key,
          logical_call_group_ref: logical_group_ref,
          to_number_source: ('cdr' if direction == 'inbound'),
          reached_voicemail: voicemail,
          chatwoot_user_id: (profile.user_id if answered_at && profile)
        }.compact
      }.compact
      # Hash core call evidence (excluding mutable merged hop tracking arrays) so replay is idempotent.
      evidence = payload.except(:call_ref).merge(
        metadata: payload[:metadata].except(:wazo_cdr_ids, :wazo_cdr_extensions, :logical_call_key, :call_group_key, :logical_call_group_ref)
      )
      payload[:event_key] = "#{cdr_ref}:#{row['id']}:#{Digest::SHA256.hexdigest(evidence.to_json)}"
      ingested = Telephony::EventsIngestionService.new(payload: payload).perform
      raise 'Wazo CDR ingestion did not produce a call session' unless ingested

      event = connection.account.telephony_events.find_by(event_key: payload[:event_key])
      raise 'Wazo CDR ingestion did not complete' unless event&.processed?

      heal_sibling_default_did!(ingested, matched_did) if direction == 'inbound'
      ingested
    end
    import_cdr_recording_if_needed!(session, row, cdr_ref) if session && !voicemail && recordings_sync_enabled?
    true
  end

  def foreign_tenant_row?(row)
    row_tenant = row['tenant_uuid'].to_s.strip.presence
    row_tenant.present? && expected_tenant_uuid.present? && row_tenant != expected_tenant_uuid
  end

  def foreign_internal_context?(row, direction)
    expected_internal = connection.metadata.to_h['wazo_internal_context'].to_s.strip.presence
    return false if expected_internal.blank?

    actual_internal = if direction == 'inbound'
                        (row['destination_internal_context'] || row['requested_internal_context']).to_s.strip.presence
                      else
                        row['source_internal_context'].to_s.strip.presence
                      end
    actual_internal.present? && actual_internal != expected_internal
  end

  def extract_operator_extension(row, direction)
    raw = if direction == 'inbound'
            row['destination_internal_exten'] || row['destination_internal_extension']
          else
            row['source_internal_exten'] || row['source_internal_extension']
          end
    raw.to_s.strip.presence
  end

  def configured_operator_extensions
    raw = connection.metadata.to_h['wazo_call_log_sync_operator_extension']
    Array(raw).filter_map { |v| v.to_s.strip.presence }.uniq
  end

  def group_extensions
    ext = connection.metadata.to_h['wazo_group_extension'].to_s.strip.presence
    [ext, '2001'].compact.uniq
  end

  def resolve_operator_profile(row, direction, binding, operator_extension)
    return nil unless permitted_configured_operator_extension?(operator_extension)

    scope = active_inbox_sip_profiles(binding)
    by_line = profile_by_line_identity(scope, row, direction)
    return by_line if by_line

    profile_by_operator_extension(scope, operator_extension)
  end

  def permitted_configured_operator_extension?(operator_extension)
    configured = configured_operator_extensions
    configured.empty? || (operator_extension.present? && configured.include?(operator_extension))
  end

  def active_inbox_sip_profiles(binding)
    connection.sip_profiles.where(account_id: connection.account_id, inbox_id: binding.inbox_id, enabled: true)
  end

  def profile_by_line_identity(scope, row, direction)
    key = direction == 'inbound' ? 'destination_line_identity' : 'source_line_identity'
    sip_user = row[key].to_s.strip[%r{\Apjsip/([^/@;]+)\z}i, 1]
    return if sip_user.blank?

    profile = scope.find_by(sip_username: sip_user)
    profile if profile&.user_id
  end

  def profile_by_operator_extension(scope, operator_extension)
    return if operator_extension.blank?

    profile = scope.find_by(internal_extension: operator_extension)
    profile if profile&.user_id
  end

  def unanswered_incall_row?(row, raw_direction, operator_extension, binding, matched_did)
    return false unless %w[inbound internal].include?(raw_direction)
    return false unless unanswered?(row) && external_source?(row)
    return false unless operator_extension.blank? || group_extensions.include?(operator_extension) ||
                        inbox_has_operator_extension?(binding, operator_extension)

    incall_matches?(row, binding, matched_did)
  end

  def answered_group_incall_row?(row, raw_direction, binding, matched_did)
    return false unless %w[inbound internal].include?(raw_direction) && external_source?(row) && group_destination?(row)

    participants = row['participants']
    return false unless participants.is_a?(Array) && participants.any? { |participant| operator_participant_answered?(participant) }

    incall_matches?(row, binding, matched_did)
  end

  def operator_extension_permitted_for_offline?(operator_extension, binding)
    return true if operator_extension.blank? || group_extensions.include?(operator_extension)

    configured = configured_operator_extensions
    return false if configured.any? && configured.exclude?(operator_extension)

    inbox_has_operator_extension?(binding, operator_extension)
  end

  def inbox_has_operator_extension?(binding, operator_extension)
    connection.sip_profiles.exists?(
      account_id: connection.account_id,
      inbox_id: binding.inbox_id,
      internal_extension: operator_extension,
      enabled: true
    )
  end

  def group_already_answered?(session)
    session.answered_at.present? || session.logical_group_sessions.any? { |sibling| sibling.answered_at.present? }
  end

  def heal_sibling_default_did!(session, matched_did)
    return if matched_did.blank?

    session.logical_group_sessions.each do |sibling|
      route_meta = sibling.metadata.to_h['metadata'].to_h
      next unless route_meta['to_number_source'] == 'binding_default' && sibling.to_number != matched_did

      sibling.with_lock do
        reloaded = sibling.reload
        meta = reloaded.metadata.to_h.deep_dup.deep_stringify_keys
        meta['metadata'] = (meta['metadata'].is_a?(Hash) ? meta['metadata'] : {}).merge('to_number_source' => 'cdr')
        reloaded.update!(to_number: matched_did, metadata: meta)
      end
    end
  end

  def recordings_sync_enabled?
    connection.metadata.to_h.fetch('wazo_call_log_sync_recordings_enabled', true) != false
  end

  def cdr_session(ctx)
    scope = connection.account.telephony_call_sessions.where(
      provider: 'wazo', inbox_id: ctx[:binding].inbox_id, direction: ctx[:direction]
    )
    exact = scope.find_by(external_call_ref: ctx[:cdr_ref])
    return exact if exact

    matches = scope.where("metadata->'metadata'->>'wazo_cdr_ref' = ?", ctx[:cdr_ref]).limit(2).to_a
    return matches.first if matches.one?

    cdr_id_session(scope, ctx[:cdr_id]) || conversation_session(scope, ctx[:conversation_id])
  end

  def cdr_id_session(scope, cdr_id)
    return if cdr_id.blank?

    id_matches = scope.where("metadata->'metadata'->'wazo_cdr_ids' ? :cdr_id", cdr_id: cdr_id.to_s).limit(2).to_a
    id_matches.first if id_matches.one?
  end

  def conversation_session(scope, conversation_id)
    conv_id = conversation_id.to_s.strip.presence
    return if conv_id.blank?

    conv_matches = scope.where("metadata->'metadata'->>'wazo_conversation_id' = ?", conv_id).order(:id).limit(10).to_a
    return if conv_matches.empty?

    groups = conv_matches.group_by { |s| s.canonical_logical_call_key.presence || "session:#{s.id}" }
    return Telephony::Wazo::CallLogCorrelator.preferred_group_session(conv_matches) if groups.one?

    conv_matches.find { |s| unanswered_cdr_only_session?(s) }
  end

  def unanswered?(row)
    operator_answered_at(row).nil?
  end

  def operator_answered_at(row)
    return legacy_answered_at(row) if (row['direction'] || row['call_direction']) == 'outbound'

    participants = row['participants']
    return participant_answered_at(row, participants) if participants.is_a?(Array) && participants.any?
    return if group_destination?(row)

    legacy_answered_at(row)
  end

  def legacy_answered_at(row)
    parse_time(row['date_answer'] || row['answer']) unless row['answered'] == false
  end

  def participant_answered_at(row, participants)
    answered = participants.select { |participant| operator_participant_answered?(participant) }
    return if answered.empty?

    answered.filter_map { |participant| parse_time(participant['answer_time'] || participant['answered_at']) }.min ||
      parse_time(row['date_answer'] || row['answer'])
  end

  def group_destination?(row)
    return true if row.dig('destination_details', 'type') == 'group'

    extension = extract_operator_extension(row, 'inbound')
    return true if group_extensions.include?(extension)
    return false if extension.present?

    binding, did = find_binding(row, 'inbound')
    return false unless binding && did
    return false if profile_by_line_identity(active_inbox_sip_profiles(binding), row, 'inbound')

    incall_matches?(row, binding, did)
  end

  def operator_participant_answered?(participant)
    return false unless participant.is_a?(Hash) && participant['role'] != 'source'
    return false unless participant['role'].to_s.match?(/\A(destination|agent|operator)\z/) || participant['line_identity'].present?

    participant['answered'] == true || parse_time(participant['answer_time'] || participant['answered_at']).present?
  end

  def anonymous_external_source?(row)
    raw = (row['source_exten'] || row['source_extension']).to_s.strip
    raw.match?(/\A(unknown|anonymous|unavailable|restricted|private)\z/i) &&
      (row['direction'] == 'inbound' || row['requested_context'] == 'from-extern') &&
      (row['source_internal_exten'] || row['source_internal_extension']).blank?
  end

  def external_source?(row)
    (row['source_internal_exten'] || row['source_internal_extension']).blank? &&
      (normalize(row['source_exten'] || row['source_extension']).present? || anonymous_external_source?(row))
  end

  def resolve_existing_session_for_cdr(ctx)
    existing_cdr = cdr_session(ctx)
    reconciled = reconcile_answered_cdr_with_browser(existing_cdr, ctx)
    return reconciled if reconciled

    existing_cdr || find_correlated_cdr_session(ctx)
  end

  def reconcile_answered_cdr_with_browser(existing_cdr, ctx)
    return unless ctx[:answered_at].present? && unanswered_cdr_only_session?(existing_cdr)

    browser_match = find_correlated_cdr_session(ctx, exclude_cdr_sessions: true)
    return unless reconcilable_browser_match?(browser_match, ctx)

    adopt_browser_group_for_cdr_hop!(existing_cdr, browser_match, ctx[:conversation_id])
    browser_match
  end

  def reconcilable_browser_match?(browser_match, ctx)
    return false if browser_match&.answered_at.blank?

    existing_conv = browser_match.metadata.to_h.dig('metadata', 'wazo_conversation_id').to_s.strip.presence
    incoming_conv = ctx[:conversation_id].to_s.strip.presence
    return false if existing_conv.present? && incoming_conv.present? && existing_conv != incoming_conv

    Telephony::Wazo::CallLogCorrelator.compatible_call_timing?(browser_match, ctx)
  end

  def find_correlated_cdr_session(ctx, exclude_cdr_sessions: false)
    Telephony::Wazo::CallLogCorrelator.find(
      account: connection.account, inbox: ctx[:binding].inbox, caller: ctx[:caller], did: ctx[:matched_did],
      direction: ctx[:direction], started_at: ctx[:started_at], answered_at: ctx[:answered_at],
      ended_at: ctx[:ended_at], cdr_ref: ctx[:cdr_ref], conversation_id: ctx[:conversation_id],
      operator_extension: ctx[:operator_extension], exclude_cdr_sessions: exclude_cdr_sessions
    )
  end

  def unanswered_cdr_only_session?(session)
    session.present? && session.external_call_ref.to_s.start_with?('wazo:cdr:') && session.answered_at.blank?
  end

  def adopt_browser_group_for_cdr_hop!(cdr_only_session, browser_session, conversation_id)
    group_key = browser_session.canonical_logical_call_key.presence || browser_session.external_call_ref
    group_ref = browser_session.logical_call_group_ref.presence || browser_session.external_call_ref
    cdr_only_session.with_lock do
      reloaded = cdr_only_session.reload
      meta = reloaded.metadata.to_h.deep_dup.deep_stringify_keys
      route_meta = (meta['metadata'].is_a?(Hash) ? meta['metadata'] : {}).merge(
        'logical_call_key' => group_key,
        'call_group_key' => group_key,
        'logical_call_group_ref' => group_ref
      )
      route_meta['wazo_conversation_id'] = conversation_id if conversation_id.present?
      meta['metadata'] = route_meta
      reloaded.update!(metadata: meta)
    end
  end

  def incall_matches?(row, binding, matched_did)
    context = resolved_incall_context(row)
    return false if context.blank?

    valid_group, expected_group_id = configured_incall_group_expectation
    if connection.metadata.to_h['wazo_group_id'].nil?
      expected_group_id = route_group_id(context, binding, matched_did)
      valid_group = expected_group_id.to_i.positive?
    end
    return false unless valid_group

    incall_rows.any? do |incall|
      incall.is_a?(Hash) &&
        incall_group_matches?(incall, expected_group_id) &&
        incall_extension_matches?(incall, context, binding, matched_did)
    end
  end

  def route_group_id(context, binding, matched_did)
    candidates = incall_rows.select { |incall| incall.is_a?(Hash) && incall_extension_matches?(incall, context, binding, matched_did) }
    return unless candidates.one?

    Integer(candidates.first.dig('destination', 'group_id').to_s, exception: false)
  end

  def resolved_incall_context(row)
    configured = connection.metadata.to_h['wazo_incall_context'].to_s.strip.presence
    row_context = row['requested_context'].to_s.strip.presence
    return if configured.present? && row_context.present? && row_context != configured

    row_context || configured
  end

  def configured_incall_group_expectation
    raw_group = connection.metadata.to_h['wazo_group_id']
    return [false, nil] if raw_group.to_s.strip.blank?

    parsed = raw_group.is_a?(Integer) ? raw_group : Integer(raw_group.to_s.strip, 10, exception: false)
    return [false, nil] if parsed.nil? || parsed <= 0

    [true, parsed]
  end

  def incall_rows
    @incall_rows ||= Array(client.incalls)
  end

  def incall_group_matches?(incall, expected_group_id)
    return false unless expected_group_id.is_a?(Integer) && expected_group_id.positive?

    dest = incall['destination']
    return false unless dest.is_a?(Hash) && dest['type'].to_s == 'group'

    raw_id = dest['group_id']
    return false if raw_id.to_s.strip.blank?

    parsed_id = raw_id.is_a?(Integer) ? raw_id : Integer(raw_id.to_s.strip, 10, exception: false)
    parsed_id == expected_group_id
  end

  def incall_extension_matches?(incall, context, binding, matched_did)
    Array(incall['extensions']).any? do |extension|
      next false unless extension.is_a?(Hash)

      ext_did = normalize(extension['exten'])
      extension['context'].to_s == context && ext_did.present? && ext_did == matched_did && binding.bound_number?(ext_did)
    end
  end

  def import_cdr_recording_if_needed!(session, row, cdr_ref)
    return if session.recording_ref.present?

    cdr_id = row['id'].presence
    recordings = Array.wrap(row['recordings'])
    recording_uuid = recordings.filter_map do |recording|
      recording['uuid'].presence if recording.is_a?(Hash) && !ActiveModel::Type::Boolean.new.cast(recording['deleted'])
    end.first
    return if cdr_id.blank? || recording_uuid.blank?

    raw_audio = client.cdr_recording_media(cdr_id, recording_uuid)
    return if raw_audio.blank?

    sha256 = Digest::SHA256.hexdigest(raw_audio)
    storage_key = wazo_recording_storage_key(session.external_call_ref, sha256)
    persist_wazo_recording_file!(storage_key, raw_audio, sha256)

    ready_payload = {
      'event' => 'recording_ready',
      'event_key' => "#{cdr_ref}:recording:#{recording_uuid}",
      'call_ref' => session.external_call_ref,
      'account_id' => connection.account_id,
      'inbox_id' => session.inbox_id,
      'number_ref' => session.number_binding&.number_ref,
      'provider' => 'wazo',
      'recording_ref' => storage_key,
      'storage_key' => storage_key,
      'byte_size' => raw_audio.bytesize,
      'content_type' => 'audio/wav',
      'sha256' => sha256,
      'metadata' => {
        'recording_import' => {
          'source' => 'wazo_cdr_media',
          'wazo_cdr_id' => cdr_id,
          'wazo_recording_uuid' => recording_uuid,
          'storage_key' => storage_key,
          'sha256' => sha256
        }
      }
    }
    updated_session = Telephony::EventsIngestionService.new(payload: ready_payload).perform || session.reload
    Telephony::VoiceMessageRecordingSyncService.new(call_session: updated_session).perform
    Telephony::CompressRecordingsJob.perform_later(call_session_id: updated_session.id)
  rescue StandardError => e
    Rails.logger.warn("WAZO_CDR_RECORDING_IMPORT_FAILED connection_id=#{connection.id} error_class=#{e.class.name}")
  end

  def wazo_recording_storage_key(call_ref, sha256)
    safe_ref = call_ref.to_s.gsub(/[^a-zA-Z0-9._-]/, '_')
    "voice-recordings/wazo/#{connection.account_id}/#{safe_ref}/#{sha256}.wav"
  end

  def persist_wazo_recording_file!(storage_key, raw_audio, sha256)
    storage_root = Rails.root.join('storage').cleanpath
    path = storage_root.join(storage_key).cleanpath
    raise 'Invalid Wazo recording storage path' unless path.to_s.start_with?("#{storage_root}/")
    return if File.file?(path) && Digest::SHA256.file(path).hexdigest.casecmp?(sha256)

    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, raw_audio)
  end

  def find_binding(row, direction)
    candidates = if direction == 'inbound'
                   row.values_at('requested_exten', 'requested_extension', 'destination_exten', 'destination_extension')
                 else
                   row.values_at(
                     'source_line_identity', 'source_exten', 'source_extension',
                     'requested_exten', 'requested_extension', 'destination_exten', 'destination_extension'
                   )
                 end
    dids = candidates.filter_map { |value| normalize(value) }.uniq
    matched_pairs = bindings.filter_map do |binding|
      matched_did = dids.find { |did| binding.bound_number?(did) }
      if matched_did.blank? && direction == 'outbound' &&
         extract_operator_extension(row, 'outbound').present? &&
         inbox_has_operator_extension?(binding, extract_operator_extension(row, 'outbound'))
        matched_did = normalize(binding.phone_number)
      end
      [binding, matched_did] if matched_did.present?
    end
    matched_pairs.first if matched_pairs.one?
  end

  def bindings
    @bindings ||= Telephony::NumberBinding.includes(:inbox).where(account_id: connection.account_id, provider: 'wazo').select do |binding|
      binding.provider_connection_id == connection.id ||
        binding.voice_channel&.provider_config_hash.to_h['provider_connection_id'].to_i == connection.id
    end
  end

  def normalize(value)
    Telephony::NumberBinding.normalize_phone_number(value)
  end

  def parse_time(value)
    Time.zone.parse(value.to_s) if value.present?
  rescue ArgumentError, TypeError
    nil
  end
end
