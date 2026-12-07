require 'rails_helper'

RSpec.describe Integrations::Medelement::ReceptionChangeMarker do
  let(:delta_detail) do
    {
      'RECEPTION_CODE' => 'rx-100',
      'PROFILE_CODE' => 'pat-42',
      'SPECIALIST_CODE' => 'doc-7',
      'STARTTIME' => '07.10.2026 10:00',
      'ENDTIME' => '07.10.2026 10:30:00',
      'ACTIVE' => '1',
      'REMOVED' => '0',
      'SERVICES' => [
        { 'CODE' => 'svc-a', 'PRICE' => 5000, 'PAID' => true },
        { 'CODE' => 'svc-b', 'PRICE' => 7500.0, 'COMMENT' => '' }
      ]
    }
  end

  let(:full_sweep_payload) do
    {
      'RECEPTION_CODE' => 'rx-100',
      'PATIENT_CODE' => 'pat-42',
      'COMPANY_CABINET_CODE' => 'cab-2',
      'specialistCode' => 'doc-7',
      'STARTTIME' => '2026-10-07T10:00:00.000',
      'ENDTIME' => '2026-10-07 10:30:00',
      'ACTIVE' => 1,
      'REMOVED' => 0,
      'PAID' => 1,
      'NOTIFY' => 1,
      'MARKER_CODE' => 'mk-99',
      'UPDATE_DATE' => '07.10.2026 10:01:00',
      'UPDATED_AT' => '2026-10-07 10:01:00',
      'UPDATE_DATETIME' => '2026-10-07T10:01:00',
      'SERVICES' => [
        { 'PAID' => '1', 'PRICE' => '5000', 'CODE' => 'svc-a' },
        { 'PRICE' => '7500', 'CODE' => 'svc-b', 'COMMENT' => nil }
      ]
    }
  end

  it 'computes the exact same marker for get_reception delta and full-sweep list+detail payloads' do
    expect(described_class.call(delta_detail, time_zone: 'Asia/Almaty')).to eq(
      described_class.call(full_sweep_payload, time_zone: 'Asia/Almaty')
    )
  end

  it 'matches clinic local timestamps with equivalent UTC timestamps' do
    utc_payload = full_sweep_payload.merge('STARTTIME' => '2026-10-07T05:00:00Z', 'ENDTIME' => '2026-10-07T05:30:00Z')
    expect(described_class.call(delta_detail, time_zone: 'Asia/Almaty')).to eq(
      described_class.call(utc_payload, time_zone: 'Asia/Almaty')
    )
  end

  it 'returns removed for any truthy REMOVED representation' do
    [1, '1', true, 'true'].each do |flag|
      expect(described_class.call(delta_detail.merge('REMOVED' => flag))).to eq('removed')
    end
  end

  it 'produces a different marker when service order (primary service) changes' do
    swapped = delta_detail.merge('SERVICES' => delta_detail['SERVICES'].reverse)
    expect(described_class.call(swapped)).not_to eq(described_class.call(delta_detail))
  end

  it 'produces a different marker when an explicit provider outcome status is present' do
    no_show = delta_detail.merge('VISIT_STATUS_NAME' => 'неявка')
    expect(described_class.call(no_show)).not_to eq(described_class.call(delta_detail))
    expect(described_class.call(no_show)).to eq(described_class.call(delta_detail.merge('STATUS' => 'no_show')))
  end

  it 'produces a different marker when a canonical reception field changes' do
    baseline = described_class.call(delta_detail)

    expect(described_class.call(delta_detail.merge('STARTTIME' => '07.10.2026 11:00'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('ACTIVE' => 0))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('SPECIALIST_CODE' => 'doc-8'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('PROFILE_CODE' => 'pat-99'))).not_to eq(baseline)
    expect(described_class.call(delta_detail.merge('SERVICES' => [{ 'CODE' => 'svc-a', 'PRICE' => 5000 }]))).not_to eq(baseline)
  end
end
