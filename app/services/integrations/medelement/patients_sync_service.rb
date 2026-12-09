class Integrations::Medelement::PatientsSyncService
  def initialize(account:, client:, conflict_tracker: nil, organization_id: nil)
    @account = account
    @resolver = Integrations::Medelement::ContactResolverService.new(
      account: account,
      client: client,
      conflict_tracker: conflict_tracker,
      organization_id: organization_id
    )
  end

  delegate :prefetch_patient_bundle, to: :resolver

  def sync_patient_codes(patient_codes, prefetched_patients: {}, prefetched_indexed_patients: {}, preloaded_contacts: nil, **options)
    codes = Array(patient_codes).filter_map { |code| code.to_s.presence }.uniq
    return {} if codes.empty?

    contacts_by_code = preloaded_contacts || preload_contacts_by_patient_code(codes)
    forced_codes = forced_refresh_codes(options[:force_refresh_codes])
    with_resolver_prefetch(prefetched_patients, prefetched_indexed_patients, options[:forbid_http] == true) do
      codes.each_with_object({}) do |patient_code, result|
        sync_options = patient_sync_options(patient_code, contacts_by_code[patient_code], prefetched_patients, options, forced_codes)
        result[patient_code] = resolver.sync_patient!(patient_code, **sync_options)
      end
    end
  end

  def preload_contacts_by_patient_code(codes)
    return {} if codes.empty?

    account.contacts
           .where("custom_attributes ->> 'medelement_patient_code' IN (?)", codes)
           .index_by { |contact| contact.custom_attributes['medelement_patient_code'].to_s }
  end

  def stale_patient_codes(codes, contacts_by_code)
    codes.reject { |code| resolver.fresh_contact?(contacts_by_code[code]) }
  end

  private

  attr_reader :account, :resolver

  def with_resolver_prefetch(patients, indexed, forbid_http)
    resolver.set_prefetch_state(patients: patients.presence, indexed: indexed.presence, forbid_http: forbid_http)
    yield
  ensure
    resolver.set_prefetch_state
  end

  def forced_refresh_codes(codes)
    Array(codes).filter_map { |code| code.to_s.presence }.to_set
  end

  def patient_sync_options(patient_code, existing, prefetched_patients, options, forced_codes)
    prefetched = prefetched_patients.key?(patient_code) ? prefetched_patients[patient_code] : :not_prefetched
    sync_options = { preferred_contact: existing, prefetched_patient: prefetched }
    sync_options[:require_verified_card] = true if options[:require_verified_card]
    sync_options[:force_refresh] = true if options[:force_refresh] || forced_codes.include?(patient_code)
    sync_options
  end
end
