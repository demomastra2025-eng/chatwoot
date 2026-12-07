# rubocop:disable Metrics/ClassLength
class Integrations::Medelement::ContactResolverService
  FRESHNESS_WINDOW = 24.hours
  PHONE_CONFLICT_TYPES = %w[phone_owned_by_another_contact phone_mismatch].freeze
  GENDER_MAP = {
    '1' => 'female',
    '2' => 'male'
  }.freeze

  PrefetchMissError = Class.new(StandardError)

  def set_prefetch_state(patients: nil, indexed: nil, forbid_http: false)
    @prefetched_patients = patients
    @prefetched_indexed_patients = indexed
    @forbid_http = forbid_http
  end

  def initialize(account:, client:, conflict_tracker: nil, organization_id: nil, hook: nil)
    @account = account
    @client = client
    @conflict_tracker = conflict_tracker
    @organization_id = organization_id
    @hook = hook
  end

  def sync_patient!(patient_code, preferred_contact: nil, prefetched_patient: :not_prefetched, require_verified_card: false,
                    force_refresh: false)
    validate_preferred_contact!(preferred_contact)
    return nil if tombstoned_patient?(patient_code: patient_code)

    existing_contact = preferred_contact || find_by_patient_code(patient_code)
    return existing_contact if use_fresh_contact?(existing_contact, require_verified_card, force_refresh: force_refresh)

    patient, patient_code, existing_contact = fetch_or_resolve_patient(patient_code, existing_contact, prefetched_patient)
    return nil if tombstoned_patient?(patient: patient, patient_code: patient_code)
    return verified_fallback(existing_contact, require_verified_card) if patient.blank?

    validate_patient!(patient, expected_patient_code: patient_code)
    return verified_fallback(existing_contact, require_verified_card) if provider_read_models_conflict?(patient_code, patient, existing_contact)

    upsert_contact(patient, preferred_contact: preferred_contact)
  end

  def fresh_contact?(contact)
    fresh?(contact)
  end

  def prefetch_patient_bundle(patient_code, force_fetch: false)
    return {} if (code = patient_code.to_s.presence).blank? || tombstoned_patient?(patient_code: code)

    existing = find_by_patient_code(code)
    return {} if !force_fetch && fresh?(existing)

    patients = { code => prefetch_remote_patient(code) }
    indexed = {}
    patients[code].present? ? indexed[code] = prefetch_indexed_patient(code) : prefetch_deleted_fallbacks(existing, code, patients, indexed)
    { patients: patients, indexed_patients: indexed }
  end

  def sync_patient_payload!(patient, preferred_contact:)
    validate_preferred_contact!(preferred_contact)
    patient_code = patient['PROFILE_CODE'].presence || patient['PATIENT_CODE'].presence
    return nil if tombstoned_patient?(patient: patient, patient_code: patient_code)

    validate_patient!(
      patient,
      expected_patient_code: preferred_contact.custom_attributes['medelement_patient_code'].presence,
      expected_iin: preferred_contact.custom_attributes['iin'].presence || preferred_contact.identifier,
      expected_phone_numbers: Integrations::Medelement::PhoneNumber.contact_phones(preferred_contact)
    )
    return preferred_contact if patient_code.blank?
    return preferred_contact if provider_read_models_conflict?(patient_code, patient, preferred_contact)

    upsert_contact(patient, preferred_contact: preferred_contact)
  end

  def sync_verified_demographic_candidate!(patient_code, candidate_contact:)
    return if tombstoned_patient?(patient_code: patient_code)

    patient = client.get_patient(patient_code: patient_code)
    return if patient.blank? || tombstoned_patient?(patient: patient, patient_code: patient_code)

    validate_patient!(patient, expected_patient_code: patient_code)
    iin = normalize_iin(patient['IIN'])
    return if iin.blank?

    Integrations::Medelement::ProviderCommands::PatientIdentityLock.new(
      account_id: account.id,
      iin: iin
    ).synchronize do
      resolve_verified_demographic_candidate(patient_code, candidate_contact, patient, iin)
    end
  end

  private

  attr_reader :account, :client, :conflict_tracker, :organization_id, :hook

  def use_fresh_contact?(contact, require_verified_card, force_refresh: false)
    !require_verified_card && !force_refresh && fresh?(contact)
  end

  def verified_fallback(contact, require_verified_card)
    contact unless require_verified_card
  end

  def validate_preferred_contact!(preferred_contact)
    return if preferred_contact.blank? || preferred_contact.account_id == account.id

    raise ArgumentError, 'preferred contact must belong to the resolver account'
  end

  def resolve_verified_demographic_candidate(patient_code, candidate_contact, patient, iin)
    existing_contact = find_by_patient_code(patient_code)
    return existing_contact if existing_contact
    return if provider_read_models_conflict?(patient_code, patient, nil)

    candidate = find_verified_demographic_candidate(
      patient_code: patient_code,
      iin: iin,
      email: patient['PATIENT_EMAIL'].to_s.downcase.presence,
      patient: patient
    )
    candidate ||= candidate_contact if unlinked_phone_owner_candidate?(candidate_contact, patient_code, iin, patient)
    return unless candidate&.id == candidate_contact.id

    upsert_contact(patient, preferred_contact: candidate_contact)
  end

  def validate_patient!(patient, expected_patient_code: nil, expected_iin: nil, expected_phone_numbers: [])
    Integrations::Medelement::ProviderScope.validate_patient!(
      patient,
      organization_id: organization_id,
      expected_patient_code: expected_patient_code,
      expected_iin: expected_iin,
      expected_phone_numbers: expected_phone_numbers
    )
  end

  def contact_for_lookup(patient_code:, iin:, email:, patient:, preferred_contact: nil)
    return preferred_contact if preferred_contact

    linked_contact = find_by_patient_code(patient_code)
    return linked_contact if linked_contact

    iin_contact, identity_known = contact_by_iin(iin, patient_code)
    return iin_contact if identity_known

    find_verified_demographic_candidate(patient_code: patient_code, iin: iin, email: email, patient: patient, automatic: true)
  end

  def contact_by_iin(iin, patient_code)
    contacts = contacts_by_iin(iin)
    return [nil, false] if contacts.empty?

    candidate = contacts.first if contacts.one?
    return [candidate, true] if candidate && patient_code_available_for?(candidate, patient_code) && contact_iin_compatible?(candidate, iin)

    [nil, true]
  end

  # A contact whose IIN only an unauthenticated widget visitor or public API client could have written (no recorded
  # patient identity, an unverified widget/API chat) is never adopted as the patient: the import would give it the
  # patient's code, name, phone and MedElement data, which the widget then shows to that visitor.
  def contacts_by_iin(iin)
    return [] if iin.blank?

    account.contacts
           .where(
             "identifier = :iin OR custom_attributes ->> 'iin' = :iin OR custom_attributes ->> 'medelement_iin' = :iin",
             iin: iin
           )
           .order(:id).limit(10).to_a
           .reject { |contact| Contacts::SharedPhone.self_declared_identity?(contact, iin) }
           .first(2)
  end

  # automatic: the import's own lookup (no staff choice); self-declared public contacts are not candidates there.
  def find_verified_demographic_candidate(patient_code:, iin:, email:, patient:, automatic: false)
    return if iin.blank?

    candidates = demographic_candidates(email: email, phones: provider_phones(patient)).select do |candidate|
      next false if automatic && Contacts::SharedPhone.self_declared_identity?(candidate, iin)

      demographic_match?(candidate, patient_code, iin, patient)
    end
    candidates.one? ? candidates.first : nil
  end

  def demographic_match?(candidate, patient_code, iin, patient)
    patient_code_available_for?(candidate, patient_code) &&
      contact_iin_compatible?(candidate, iin) &&
      contact_name_matches?(candidate, patient) &&
      contact_birth_date_matches?(candidate, patient)
  end

  def unlinked_phone_owner_candidate?(candidate, patient_code, iin, patient)
    return false unless unlinked_phone_owner_identity_eligible?(candidate, patient_code, iin, patient)
    return false unless unlinked_phone_owner_demographics_compatible?(candidate, patient)

    unlinked_phone_owner_name_compatible?(candidate, patient)
  end

  def unlinked_phone_owner_identity_eligible?(candidate, patient_code, iin, patient)
    return false if candidate.blank? || iin.blank?
    return false unless patient_code_available_for?(candidate, patient_code) && contact_iin_compatible?(candidate, iin)
    return false if Contacts::SharedPhone.card_identity_recorded?(candidate) || Contacts::SharedPhone.self_declared_identity?(candidate, iin)

    provider_phones(patient).include?(Integrations::Medelement::PhoneNumber.normalize(candidate.phone_number))
  end

  def unlinked_phone_owner_demographics_compatible?(candidate, patient)
    return false if normalized_contact_birth_date(candidate).present? && !contact_birth_date_matches?(candidate, patient)

    candidate.last_name.blank? || contact_name_matches?(candidate, patient)
  end

  def unlinked_phone_owner_name_compatible?(candidate, patient)
    candidate_name = candidate.name.to_s.strip
    candidate_name.blank? ||
      Integrations::Medelement::PhoneNumber.normalize(candidate_name).present? ||
      normalized_name_tokens(candidate_name) == normalized_name_tokens(patient_first_name(patient)) ||
      contact_name_matches?(candidate, patient)
  end

  def demographic_candidates(email:, phones:)
    candidate_ids = if phones.present?
                      account.contacts.where(phone_number: phones).pluck(:id) +
                        ContactPhone.where(account_id: account.id, shared: false, phone_number: phones).pluck(:contact_id)
                    else
                      []
                    end
    candidate_ids.concat(account.contacts.where('LOWER(email) = ?', email.downcase).pluck(:id)) if email.present?

    account.contacts.where(id: candidate_ids.uniq).to_a
  end

  def patient_code_available_for?(contact, patient_code)
    linked_code = contact.custom_attributes.to_h['medelement_patient_code'].to_s.presence
    merged_codes = Array(contact.custom_attributes.to_h['medelement_merged_patient_codes']).map(&:to_s)
    linked_code.blank? || linked_code == patient_code.to_s || merged_codes.include?(patient_code.to_s)
  end

  def contact_iin_compatible?(contact, iin)
    contact_iins = [
      contact.identifier,
      contact.custom_attributes.to_h['iin'],
      contact.custom_attributes.to_h['medelement_iin']
    ].filter_map { |value| normalize_iin(value) }.uniq
    contact_iins.empty? || contact_iins == [iin]
  end

  def contact_name_matches?(contact, patient)
    contact_tokens = normalized_name_tokens(contact.name, contact.last_name, contact.middle_name)
    provider_tokens = normalized_name_tokens(
      patient['FULLNAME'],
      patient['LASTNAME'],
      patient_first_name(patient),
      patient['MIDDLENAME']
    )

    contact_tokens.present? && contact_tokens == provider_tokens
  end

  def normalized_name_tokens(*values)
    values.compact_blank
          .flat_map { |value| value.to_s.unicode_normalize(:nfkc).downcase.scan(/[[:alnum:]]+/) }
          .uniq
          .sort
  end

  def contact_birth_date_matches?(contact, patient)
    provider_birth_date = normalize_birth_date(patient['BIRTHDAY'])
    contact_birth_date = normalized_contact_birth_date(contact)
    provider_birth_date.present? && provider_birth_date == contact_birth_date
  end

  def normalized_contact_birth_date(contact)
    value = contact.custom_attributes.to_h['birth_date']
    return if value.blank?

    Date.parse(value.to_s).iso8601
  rescue ArgumentError
    nil
  end

  def find_by_patient_code(patient_code)
    code = patient_code.to_s
    return if code.blank?

    account.contacts.find_by("custom_attributes ->> 'medelement_patient_code' = ?", code) ||
      account.contacts.find_by("(custom_attributes -> 'medelement_merged_patient_codes') ? :code", code: code)
  end

  def fetch_or_resolve_patient(patient_code, existing_contact, prefetched_patient)
    patient = prefetched_patient == :not_prefetched ? fetch_patient_card(patient_code) : prefetched_patient
    return [patient, patient_code, existing_contact] if patient.present? || existing_contact.blank?

    resolve_deleted_provider_patient(existing_contact, patient_code)
  end

  def fetch_patient_card(patient_code)
    key = patient_code.to_s
    return @prefetched_patients[key] if @prefetched_patients&.key?(key)
    raise PrefetchMissError if @forbid_http

    client.get_patient(patient_code: patient_code)
  end

  def prefetch_indexed_patient(code)
    Integrations::Medelement::DbConnection.release_idle!
    client.search_patients_by_codes(patient_codes: [code])
  rescue Integrations::Medelement::Client::ApiError => e
    e
  end

  def prefetch_deleted_fallbacks(contact, dead_code, patients, indexed)
    return unless contact

    live = (Array(contact.custom_attributes.to_h['medelement_merged_patient_codes']).map(&:to_s) - [dead_code]).find do |code|
      (patients[code] = prefetch_remote_patient(code)).present?
    end
    return indexed[live] = prefetch_indexed_patient(live) if live

    prefetch_duplicate_survivors(contact, dead_code, patients)
  end

  def prefetch_duplicate_survivors(contact, dead_code, patients)
    return unless contact.custom_attributes.to_h['medelement_patient_code'].to_s == dead_code

    account.contacts.where(id: duplicate_candidate_ids_for(contact)).find_each do |cand|
      code = cand.custom_attributes.to_h['medelement_patient_code'].to_s.presence
      next if code.blank? || code == dead_code || !Contacts::PatientIdentityMergeGuard.same_person_cards?(cand, contact)
      break if (patients[code] = prefetch_remote_patient(code)).present?
    end
  end

  def prefetch_remote_patient(code)
    Integrations::Medelement::DbConnection.release_idle!
    client.get_patient(patient_code: code)
  end

  def resolve_deleted_provider_patient(contact, dead_code)
    fallback_patient, alive_code = fetch_fallback_merged_patient(contact, dead_code)
    return [fallback_patient, alive_code, contact] if fallback_patient.present?

    survivor = auto_merge_deleted_provider_duplicate(contact, dead_code)
    [nil, dead_code, survivor || contact]
  end

  def fetch_fallback_merged_patient(contact, dead_code)
    merged_codes = Array(contact.custom_attributes.to_h['medelement_merged_patient_codes']).map(&:to_s) - [dead_code.to_s]
    merged_codes.each do |candidate_code|
      patient = fetch_patient_card(candidate_code)
      next if patient.blank?

      promote_merged_patient_code!(contact, alive_code: candidate_code, dead_code: dead_code)
      return [patient, candidate_code]
    end
    [nil, dead_code]
  end

  def promote_merged_patient_code!(contact, alive_code:, dead_code:)
    attrs = contact.custom_attributes.to_h.deep_stringify_keys
    current_primary = attrs['medelement_patient_code'].to_s.presence
    all_merged = (Array(attrs['medelement_merged_patient_codes']) + [current_primary, dead_code]).compact_blank.map(&:to_s).uniq
    attrs['medelement_patient_code'] = alive_code.to_s
    attrs['medelement_merged_patient_codes'] = all_merged - [alive_code.to_s]
    contact.skip_runtime_events = true
    contact.update!(custom_attributes: attrs)
  end

  def auto_merge_deleted_provider_duplicate(contact, dead_code)
    return unless contact.custom_attributes.to_h['medelement_patient_code'].to_s == dead_code.to_s

    survivor = find_live_duplicate_survivor(contact)
    return if survivor.blank?

    ContactMergeAction.new(account: account, base_contact: survivor, mergee_contact: contact).perform
    resolve_open_duplicate_conflicts!(survivor.id, contact.id)
    survivor.reload
  rescue Contacts::ReferenceMergeService::UnsafeMergeError
    nil
  end

  def find_live_duplicate_survivor(contact)
    candidate_ids = duplicate_candidate_ids_for(contact)
    return if candidate_ids.empty?

    account.contacts.where(id: candidate_ids).find do |candidate|
      code = candidate.custom_attributes.to_h['medelement_patient_code'].to_s.presence
      next false if code.blank? || code == contact.custom_attributes.to_h['medelement_patient_code'].to_s
      next false unless Contacts::PatientIdentityMergeGuard.same_person_cards?(candidate, contact)

      fetch_patient_card(code).present?
    end
  end

  def duplicate_candidate_ids_for(contact)
    attrs = contact.custom_attributes.to_h
    comment_id = attrs['phone_conflict_comment'].to_s[/contact #(\d+)/, 1]&.to_i
    shared_owner_id = attrs[Integrations::Medelement::PatientContactBinding::SHARED_OWNER_KEY]&.to_i
    ([comment_id, shared_owner_id] + open_conflict_contact_ids_for(contact)).compact.uniq - [0, contact.id]
  end

  def open_conflict_contact_ids_for(contact)
    Integrations::Medelement::SyncConflict
      .where(account_id: account.id, status: 'open', conflict_type: 'phone_owned_by_another_contact')
      .where("details ->> 'contact_id' = :id OR details ->> 'conflicting_contact_id' = :id", id: contact.id.to_s)
      .flat_map { |c| [c.details['contact_id']&.to_i, c.details['conflicting_contact_id']&.to_i] }
  end

  def resolve_open_duplicate_conflicts!(survivor_id, merged_id)
    ids = [survivor_id.to_s, merged_id.to_s]
    Integrations::Medelement::SyncConflict
      .where(account_id: account.id, status: 'open')
      .where("details ->> 'contact_id' IN (:ids) OR details ->> 'conflicting_contact_id' IN (:ids)", ids: ids)
      .find_each do |conflict|
        c_ids = [conflict.details['contact_id'].to_s, conflict.details['conflicting_contact_id'].to_s].compact_blank
        next unless (c_ids - ids).empty?

        conflict.update!(status: 'resolved', resolved_at: Time.current, resolution_note: "Auto-merged into contact ##{survivor_id}")
      end
  end

  def provider_read_models_conflict?(patient_code, direct_patient, contact)
    Integrations::Medelement::PatientReadModelGuard.new(
      client: client,
      conflict_tracker: conflict_tracker,
      organization_id: organization_id,
      prefetched_indexed_patients: @prefetched_indexed_patients,
      forbid_http: @forbid_http
    ).conflict?(patient_code: patient_code, direct_patient: direct_patient, contact: contact)
  end

  def fresh?(contact)
    synced_at = contact&.custom_attributes&.dig('medelement_last_synced_at')
    return false if synced_at.blank?

    parsed = Time.zone.parse(synced_at.to_s)
    parsed.present? && parsed >= FRESHNESS_WINDOW.ago
  rescue ArgumentError, TypeError
    false
  end

  def gender_value(patient)
    GENDER_MAP[patient['GENDER'].to_s] || patient['GENDER_NAME'].to_s.presence || patient['GENDER'].to_s.presence
  end

  def normalize_birth_date(value)
    return if value.blank?

    Date.strptime(value.to_s, '%d.%m.%Y').iso8601
  rescue ArgumentError
    nil
  end

  def normalize_iin(value)
    return if value.blank?

    iin = value.to_s.gsub(/\D/, '')
    iin if Scheduling::IinValidator.valid?(iin)
  end

  def patient_first_name(patient)
    explicit_name = patient['NAME'].presence || patient['FIRSTNAME'].presence
    return explicit_name if explicit_name

    parts = patient['FULLNAME'].to_s.split
    parts.shift if patient['LASTNAME'].present? && parts.first == patient['LASTNAME'].to_s
    parts.pop if patient['MIDDLENAME'].present? && parts.last == patient['MIDDLENAME'].to_s
    parts.join(' ').presence
  end

  def safe_unique_value(contact, attribute, value)
    return if value.blank?

    existing = account.contacts.where(attribute => value).where.not(id: contact.id).first
    return if existing.present?

    value
  end

  def provider_phones(patient)
    Integrations::Medelement::PhoneNumber.patient_phones(patient)
  end

  def secondary_phones(contact, patient, primary_phone, previous_share: nil)
    existing = Integrations::Medelement::PhoneNumber.contact_phones(contact)
    provider = provider_phones(patient)
    (existing + provider).uniq.reject do |phone|
      excluded_secondary_phone?(contact, phone, primary_phone, provider, previous_share&.phone)
    end
  end

  def excluded_secondary_phone?(contact, phone, primary_phone, provider, replaced_shared)
    return true if phone == primary_phone
    return true if replaced_shared.present? && phone == replaced_shared && provider.present? && provider.exclude?(phone)

    primary_phone.present? && account.contacts.where(phone_number: phone).where.not(id: contact.id).exists?
  end

  # Coordinates identity lookup, uniqueness checks and custom-attribute persistence as one unit.
  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
  def tombstoned_patient?(patient: nil, patient_code: nil)
    blocked = Compliance::DeletedSubjectTombstone.blocked_medelement_patient?(
      account_id: account.id,
      patient: patient,
      patient_code: patient_code
    )
    propagate_tombstone_patient_code!(patient, patient_code) if blocked
    blocked
  end

  def propagate_tombstone_patient_code!(patient, patient_code)
    code = patient_code.to_s.presence ||
           (patient.is_a?(Hash) && (patient['PROFILE_CODE'].to_s.presence || patient['PATIENT_CODE'].to_s.presence))
    return if code.blank?
    return if Compliance::DeletedSubjectTombstone.blocked?(account_id: account.id, identifiers: { medelement_patient_code: code })

    Compliance::DeletedSubjectTombstone.upsert_entries!(
      account_id: account.id,
      entries: { medelement_patient_code: code },
      certificate_uid: "ALIAS-#{Time.current.utc.strftime('%Y%m%d%H%M%S')}",
      reason: 'medelement_recreated_patient_alias'
    )
  rescue StandardError => e
    Rails.logger.warn("[Medelement::ContactResolverService] tombstone alias propagation warning: #{e.class}")
  end

  def upsert_contact(patient, preferred_contact: nil)
    patient_code = patient['PROFILE_CODE'].presence || patient['PATIENT_CODE'].presence
    return nil if tombstoned_patient?(patient: patient, patient_code: patient_code)

    iin = normalize_iin(patient['IIN'])
    email = patient['PATIENT_EMAIL'].to_s.downcase.presence
    Contact.transaction do
      Contacts::PhoneIdentityLock.acquire!(account_id: account.id)
      linked_contact = find_by_patient_code(patient_code) || linked_preferred_contact(preferred_contact, patient_code)
      identity_contact = contact_for_lookup(
        patient_code: patient_code, iin: iin, email: email, patient: patient, preferred_contact: preferred_contact
      )
      deduplication = Integrations::Medelement::PatientContactDeduplicationService.new(
        account: account,
        patient_code: patient_code,
        provider_phones: provider_phones(patient),
        linked_contact: linked_contact,
        identity_contact: identity_contact,
        iin: iin
      ).perform
      next preserve_foreign_owner_contact(deduplication.contact, patient_code) if foreign_owner?(deduplication.contact)

      persist_patient_contact!(
        contact: deduplication.contact,
        patient: patient,
        identity: { patient_code: patient_code, iin: iin, email: email },
        phone_conflict_comment: deduplication.phone_conflict_comment
      )
    end
  end

  def linked_preferred_contact(preferred_contact, patient_code)
    return if preferred_contact.blank?

    linked_code = preferred_contact.custom_attributes.to_h['medelement_patient_code'].to_s
    merged_codes = Array(preferred_contact.custom_attributes.to_h['medelement_merged_patient_codes']).map(&:to_s)
    preferred_contact if linked_code == patient_code.to_s || merged_codes.include?(patient_code.to_s)
  end

  def contact_meaningful_state(contact)
    [
      contact.name,
      contact.respond_to?(:last_name) ? contact.last_name : nil,
      contact.respond_to?(:middle_name) ? contact.middle_name : nil,
      contact.email,
      contact.phone_number,
      contact.identifier,
      contact.additional_attributes.to_h,
      contact.custom_attributes.to_h.except('medelement_last_synced_at', 'medelement_batch_considered_at', 'medelement_patient_lookup_at')
    ]
  end

  def primary_patient_code_for(contact, incoming_patient_code)
    existing_code = contact.custom_attributes.to_h['medelement_patient_code'].to_s.presence
    merged_codes = Array(contact.custom_attributes.to_h['medelement_merged_patient_codes']).map(&:to_s)
    return existing_code if existing_code.present? && merged_codes.include?(incoming_patient_code.to_s)

    incoming_patient_code.to_s
  end

  def persist_patient_contact!(contact:, patient:, identity:, phone_conflict_comment:)
    before_state = contact_meaningful_state(contact)
    previous_share = Contacts::SharedPhone.share_of(contact)
    assigned_phone = assignable_provider_phone(contact, patient, phone_conflict_comment)
    primary_phone = Integrations::Medelement::PhoneNumber.normalize(assigned_phone.presence || contact.phone_number)

    contact.skip_runtime_events = true
    contact.account ||= account
    first_name = patient_first_name(patient)
    middle_name = patient['MIDDLENAME'].to_s.presence
    contact.name = first_name if first_name.present?
    contact.last_name = patient['LASTNAME'].to_s if contact.respond_to?(:last_name=) && patient['LASTNAME'].present?
    contact.middle_name = middle_name if contact.respond_to?(:middle_name=) && middle_name.present?
    contact.email = safe_unique_value(contact, :email, identity[:email]) || contact.email
    contact.phone_number = safe_unique_value(contact, :phone_number, assigned_phone) || contact.phone_number
    contact.identifier = safe_unique_value(contact, :identifier, identity[:iin]) || contact.identifier
    contact.additional_attributes = (contact.additional_attributes || {}).deep_stringify_keys.reverse_merge(
      'country' => 'Kazakhstan',
      'country_code' => 'KZ'
    )
    contact.custom_attributes = contact.custom_attributes.merge(
      provider_profile_attributes(patient, first_name, middle_name, identity[:iin])
    ).merge(
      'medelement_last_synced_at' => Time.current.iso8601,
      'medelement_patient_code' => primary_patient_code_for(contact, identity[:patient_code]),
      'phone_conflict_comment' => phone_conflict_comment,
      'secondary_phones' => secondary_phones(contact, patient, primary_phone, previous_share: previous_share)
    ).compact
    update_shared_phone_owner!(contact, patient, previous_share: previous_share)
    meaningful_change = !contact.persisted? || contact_meaningful_state(contact) != before_state
    contact.save!
    contact.dispatch_shared_phone_update_event if Current.executed_by.nil? && meaningful_change
    reconcile_phone_conflicts!(identity[:patient_code], contact, phone_conflict_comment, provider_phone: provider_phones(patient).first)
    enqueue_shared_phone_promotion(contact)
    contact
  end

  # M5(a): event driven, after this patient's sync commits; the job re-checks everything under the phone lock.
  def enqueue_shared_phone_promotion(contact)
    return unless Contacts::SharedPhonePromotionPolicy.auto_candidate?(contact)

    contact_id = contact.id
    ActiveRecord.after_all_transactions_commit { Contacts::SharedPhonePromotionJob.perform_later(contact_id) }
  end

  # A contact that owns a channel identity (ContactInbox) keeps its primary phone and gets a new provider phone as
  # secondary. A card without channel identity follows the provider phone only when it is free (M1): nobody holds it,
  # nobody chats from it, and it is not reserved for an unresolved hidden share. The card's own recorded доп. номер is
  # never taken here; it becomes primary only through Contacts::SharedPhonePromotionService.
  def assignable_provider_phone(contact, patient, phone_conflict_comment = nil)
    return if phone_conflict_comment.present?

    current_phone = Integrations::Medelement::PhoneNumber.normalize(contact.phone_number)
    return current_phone if current_phone.present? && provider_phones(patient).include?(current_phone)
    return current_phone if current_phone.present? && channel_identity_owner?(contact)

    share_phone = Contacts::SharedPhone.share_of(contact)&.phone
    available_phones = provider_phones(patient).select do |phone|
      phone != share_phone && Contacts::SharedPhone.assignable_primary?(account_id: account.id, phone: phone, contact_id: contact.id)
    end
    return current_phone if available_phones.include?(current_phone)

    provider_phones(patient).first if available_phones.include?(provider_phones(patient).first)
  end

  def channel_identity_owner?(contact)
    contact.persisted? && ContactInbox.exists?(contact_id: contact.id)
  end

  # The MedElement phone of a card without its own primary is recorded as a share with whoever holds it (primary
  # holder, the single contact chatting from it, or the owner of an unresolved hidden share). A recorded share whose
  # number nobody holds any more is kept: the number stays the card's доп. номер until it is promoted.
  def update_shared_phone_owner!(contact, patient, previous_share: nil)
    return Contacts::SharedPhone.clear_share!(contact.custom_attributes) if contact.phone_number.present?

    phone = provider_phones(patient).first
    return if phone.blank?

    current = previous_share || Contacts::SharedPhone.share_of(contact)
    same_phone = current&.phone == phone
    share = Contacts::SharedPhone.existing_share_for(account_id: account.id, phone: phone, excluding: [contact.id],
                                                     preferred_owner_id: (current.owner_id if same_phone))
    if share.blank?
      Contacts::SharedPhone.clear_share!(contact.custom_attributes) if current.present? && !same_phone
      return
    end

    conversation_id = share[:conversation_id] || (current.conversation_id if same_phone && current&.owner_id == share[:owner_id])
    Contacts::SharedPhone.record_share!(contact.custom_attributes, phone: phone, owner_id: share[:owner_id], via: share[:via],
                                                                   conversation_id: conversation_id)
  end

  def provider_profile_attributes(patient, first_name, middle_name, iin)
    {
      'address' => patient['FULL_ADDRESS'].to_s.presence,
      'birth_date' => normalize_birth_date(patient['BIRTHDAY']),
      'gender' => gender_value(patient),
      'iin' => iin,
      'medelement_address' => patient['FULL_ADDRESS'].to_s.presence,
      'medelement_birth_date' => normalize_birth_date(patient['BIRTHDAY']),
      'medelement_email' => patient['PATIENT_EMAIL'].to_s.downcase.presence,
      'medelement_first_name' => first_name,
      'medelement_gender' => gender_value(patient),
      'medelement_iin' => iin,
      'medelement_last_name' => patient['LASTNAME'].to_s.presence,
      'medelement_middle_name' => middle_name,
      # '' records "synced, MedElement has no phone" so the M9 report can complete (a missing key means not synced yet).
      Contacts::SharedPhone::MEDELEMENT_PHONE_KEY => provider_phones(patient).first.to_s
    }.compact
  end

  def foreign_owner?(contact)
    contact.owner_id.present? && !account.users.exists?(id: contact.owner_id)
  end

  def preserve_foreign_owner_contact(contact, patient_code)
    conflict_tracker&.record!(
      phase: 'contacts',
      entity_type: 'contact',
      conflict_type: 'foreign_contact_owner',
      entity_key: patient_code.presence || "contact:#{contact.id}",
      severity: 'error',
      details: { reason: 'Contact owner does not belong to the integration account', contact_id: contact.id }
    )
    contact
  end

  def reconcile_phone_conflicts!(patient_code, contact, comment, provider_phone:)
    if comment.present?
      conflict_type = record_phone_conflict(patient_code, contact, comment, provider_phone: provider_phone)
      resolve_open_phone_conflicts!(patient_code, contact, types: PHONE_CONFLICT_TYPES - [conflict_type])
    else
      resolve_open_phone_conflicts!(patient_code, contact, types: PHONE_CONFLICT_TYPES)
    end
  end

  def record_phone_conflict(patient_code, contact, comment, provider_phone:)
    conflict_type = comment.include?('belongs to') ? 'phone_owned_by_another_contact' : 'phone_mismatch'
    conflicting_contact_id = comment[/contact #(\d+)/, 1]&.to_i
    details = {
      contact_id: contact.id,
      conflicting_contact_id: conflicting_contact_id,
      reason: conflict_type,
      local_phone_last4: Integrations::Medelement::PhoneNumber.normalize(contact.phone_number).to_s.last(4),
      provider_phone_last4: provider_phone.to_s.last(4)
    }.compact
    if conflict_tracker
      conflict_tracker.record!(
        phase: 'contacts',
        entity_type: 'contact',
        conflict_type: conflict_type,
        entity_key: patient_code.presence || "contact:#{contact.id}",
        details: details
      )
    else
      refresh_open_phone_conflicts!(patient_code, contact, conflict_type: conflict_type, details: details)
    end
    conflict_type
  end

  def open_phone_conflicts_scope(patient_code, contact, types:)
    entity_keys = [patient_code.to_s.presence, ("contact:#{contact.id}" if contact.persisted?)].compact.uniq
    digests = entity_keys.map { |key| Integrations::Medelement::ErrorSanitizer.digest(key) }
    scope = Integrations::Medelement::SyncConflict.where(
      account_id: account.id, phase: 'contacts', entity_type: 'contact', status: 'open', conflict_type: types
    )
    if digests.any? && contact.persisted?
      scope.where("entity_key_digest IN (:digests) OR details ->> 'contact_id' = :contact_id",
                  digests: digests, contact_id: contact.id.to_s)
    elsif digests.any?
      scope.where(entity_key_digest: digests)
    elsif contact.persisted?
      scope.where("details ->> 'contact_id' = ?", contact.id.to_s)
    else
      scope.none
    end
  end

  def resolve_open_phone_conflicts!(patient_code, contact, types:)
    open_phone_conflicts_scope(patient_code, contact, types: types).find_each(&:resolve_automatically!)
  end

  def refresh_open_phone_conflicts!(patient_code, contact, conflict_type:, details:)
    sanitized = Integrations::Medelement::ErrorSanitizer.sanitize_details(details)
    open_conflicts = open_phone_conflicts_scope(patient_code, contact, types: [conflict_type]).to_a
    if open_conflicts.any?
      open_conflicts.each { |conflict| conflict.update!(details: sanitized, last_seen_at: Time.current) }
      return
    end

    upsert_phone_owner_conflict!(patient_code, contact, sanitized) if conflict_type == 'phone_owned_by_another_contact'
  end

  def upsert_phone_owner_conflict!(patient_code, contact, sanitized)
    resolved_hook = resolve_medelement_hook
    entity_key = patient_code.presence || "contact:#{contact.id}"
    entity_key_digest = Integrations::Medelement::ErrorSanitizer.digest(entity_key)
    fingerprint = Integrations::Medelement::ErrorSanitizer.digest(
      [account.id, resolved_hook&.id, 'contacts', 'contact', 'phone_owned_by_another_contact', entity_key_digest].join(':')
    )
    Integrations::Medelement::SyncConflict.transaction(requires_new: true) do
      conflict = Integrations::Medelement::SyncConflict.where(account_id: account.id)
                                                       .lock.find_or_initialize_by(fingerprint: fingerprint)
      assign_phone_owner_conflict(conflict, resolved_hook, entity_key_digest, sanitized, Time.current)
      conflict.save!
    end
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def assign_phone_owner_conflict(conflict, resolved_hook, entity_key_digest, sanitized, now)
    reopen = conflict.new_record? || conflict.resolved? || conflicting_contact_changed?(conflict, sanitized)
    conflict.assign_attributes(
      hook: conflict.hook || resolved_hook,
      phase: 'contacts',
      entity_type: 'contact',
      conflict_type: 'phone_owned_by_another_contact',
      severity: 'warning',
      entity_key_digest: entity_key_digest,
      details: sanitized,
      first_seen_at: conflict.first_seen_at || now,
      last_seen_at: now,
      occurrences: conflict.persisted? ? conflict.occurrences + 1 : 1
    )
    return unless reopen

    conflict.status = 'open'
    conflict.resolved_at = nil
    conflict.resolved_by = nil
    conflict.resolution_note = nil
  end

  def conflicting_contact_changed?(conflict, sanitized)
    previous_id = Integer(conflict.details.to_h['conflicting_contact_id'], exception: false)
    current_id = Integer(sanitized['conflicting_contact_id'], exception: false)
    current_id.present? && previous_id != current_id
  end

  def resolve_medelement_hook
    hook ||
      account.hooks.where(app_id: 'medelement', status: :enabled).order(:id).last ||
      account.hooks.where(app_id: 'medelement').order(:id).last
  end

  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
end
# rubocop:enable Metrics/ClassLength
