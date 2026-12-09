require 'rails_helper'

RSpec.describe Integrations::Medelement::PatientReadModelGuard do
  subject(:guard) { described_class.new(client: client, conflict_tracker: tracker, organization_id: 'test-org') }

  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:tracker) { instance_double(Integrations::Medelement::ConflictTracker, record!: nil) }
  let(:code) { 'synthetic-patient' }
  let(:direct) { { 'NAME' => 'Example  Given', 'LASTNAME' => 'SAMPLE', 'IIN' => '001-002' } }
  let(:indexed) { { 'PROFILE_CODE' => code, 'FIRSTNAME' => 'example given', 'LASTNAME' => 'Sample', 'IIN' => '001002' } }

  before do
    allow(client).to receive(:search_patients_by_codes).with(patient_codes: [code]).and_return([indexed])
  end

  def check(patient = direct) = guard.conflict?(patient_code: code, direct_patient: patient, contact: nil)

  it 'accepts matching identities after normalization', :aggregate_failures do
    expect(check).to be false
    expect(tracker).not_to have_received(:record!)
  end

  it 'accepts identity fields missing on both sides', :aggregate_failures do
    indexed.delete('IIN')

    expect(check(direct.merge('IIN' => ' '))).to be false
    expect(tracker).not_to have_received(:record!)
  end

  it 'records unavailability when only one source has an identity field', :aggregate_failures do
    indexed.delete('IIN')

    expect(check).to be true
    expect(tracker).to have_received(:record!).with(hash_including(conflict_type: 'patient_read_model_unavailable', entity_key: code,
                                                                   details: { reason: 'Provider indexed patient read is unavailable' }))
  end

  it 'records a conflict when comparable fields disagree', :aggregate_failures do
    indexed['LASTNAME'] = 'Different'

    expect(check).to be true
    expect(tracker).to have_received(:record!).with(hash_including(conflict_type: 'patient_read_model_conflict', entity_key: code,
                                                                   details: { reason: 'Provider patient read models disagree' }))
  end

  it 'treats a response with no matching patient as unavailable', :aggregate_failures do
    indexed['PROFILE_CODE'] = 'different-code'

    expect(check).to be true
    expect(tracker).to have_received(:record!).with(hash_including(conflict_type: 'patient_read_model_unavailable'))
  end

  it 'records a provider read error as unavailable', :aggregate_failures do
    allow(client).to receive(:search_patients_by_codes).and_raise(Integrations::Medelement::Client::ApiError.new('test error'))

    expect(check).to be true
    expect(tracker).to have_received(:record!).with(hash_including(conflict_type: 'patient_read_model_unavailable'))
  end

  context 'with prefetched rows and HTTP disabled' do
    subject(:guard) do
      described_class.new(client: client, conflict_tracker: tracker, organization_id: 'test-org',
                          prefetched_indexed_patients: prefetched, forbid_http: true)
    end

    let(:prefetched) { { code => [indexed] } }

    it 'checks prefetched rows without querying the provider', :aggregate_failures do
      expect(check).to be false
      expect(client).not_to have_received(:search_patients_by_codes)
    end

    it 'raises on a cache miss without querying the provider', :aggregate_failures do
      prefetched.delete(code)

      expect { check }.to raise_error(Integrations::Medelement::ContactResolverService::PrefetchMissError)
      expect(client).not_to have_received(:search_patients_by_codes)
    end

    it 'records a prefetched read error without querying the provider', :aggregate_failures do
      prefetched[code] = Integrations::Medelement::Client::ApiError.new('test error')

      expect(check).to be true
      expect(client).not_to have_received(:search_patients_by_codes)
      expect(tracker).to have_received(:record!).with(hash_including(conflict_type: 'patient_read_model_unavailable'))
    end
  end
end
