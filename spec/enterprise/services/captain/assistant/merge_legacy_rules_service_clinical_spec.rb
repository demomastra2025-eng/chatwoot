require 'rails_helper'

RSpec.describe Captain::Assistant::MergeLegacyRulesService do
  let(:fixtures) { JSON.parse(Rails.root.join('spec/fixtures/captain/clinical_staged_v2.json').read) }

  it 'rehearses each exact fragment replacement and its rollback without changing adjacent instructions' do
    fixtures.reject { |fixture| fixture['before'].empty? }.each do |fixture|
      before = "UNCHANGED_PREFIX\n#{fixture.fetch('before')}\nUNCHANGED_SUFFIX"
      expect(before.scan(Regexp.new(Regexp.escape(fixture['before']))).size).to eq(1)
      after = before.sub(fixture['before'], fixture['after'])
      expect(after).to start_with("UNCHANGED_PREFIX\n").and end_with("\nUNCHANGED_SUFFIX")
      expect(after.sub(fixture['after'], fixture['before'])).to eq(before)
    end
    expect(fixtures.flat_map(&:values).join).not_to include('Intermedical')
  end

  it 'rehearses append-only dental knowledge and removal without claiming a live label or booking' do
    additions = fixtures.select { |fixture| fixture['before'].empty? }
    expect(additions.size).to eq(2)
    additions.each do |fixture|
      expect(fixture['after']).to include('Стоматолог', 'handoff')
      expect(fixture['after']).to include('Не создавай')
      expect(fixture['after'].sub(fixture['after'], '')).to eq(fixture['before'])
    end
  end

  it 'merges the staged guidelines once into the only supported instruction field' do
    fixture = fixtures.find { |entry| entry['before'].start_with?('[]') }
    # The source diff has two fields; each array is parsed independently.
    arrays = fixture.fetch('after').scan(/\[.*?\]/m).map { |raw| JSON.parse(raw) }
    assistant = build(:captain_assistant, account: create(:account), description: 'SYNTHETIC_BASE',
                                          response_guidelines: arrays.first, guardrails: arrays.last)
    merged = described_class.attributes_for(assistant)
    assistant.assign_attributes(merged)
    assistant.save!
    assistant.reload
    arrays.flatten.each { |rule| expect(assistant.description.scan(Regexp.new(Regexp.escape(rule))).size).to eq(1) }
    expect(assistant.response_guidelines).to eq([])
    expect(assistant.guardrails).to eq([])
    expect(described_class.attributes_for(assistant)).to eq({})
    expect(assistant.description.length).to be < Captain::Assistant::DESCRIPTION_MAX_LENGTH
    assistant.update!(description: 'SYNTHETIC_BASE')
    expect(assistant.reload.description).to eq('SYNTHETIC_BASE')
  end

  it 'changes only the endoscopist identity and leaves duration and price unresolved' do
    identity = fixtures.find { |entry| entry['before'].include?('ID 148') }
    expect(identity.fetch('after')).to eq(identity.fetch('before').sub('ID 148', 'ID 145'))
    expect(identity.fetch('after')).to include('60 мин', '18 000', 'ID 147')
  end

  it 'rehearses the one synthetic service association and rollback without copying consultation prices' do
    account = create(:account)
    resource = create(:scheduling_resource, account: account, specialty: nil)
    service = create(:scheduling_service, account: account, base_price: 4500, duration_min: 30)
    before = resource.attributes.slice('specialty', 'active', 'slot_duration_min')
    resource.update!(specialty: 'Врач-офтальмолог (окулист, 0+, каб. 110)')
    link = create(:scheduling_service_price, account: account, resource: resource, service: service, price: 4500)
    expect(Scheduling::ServicePrice.where(resource_id: resource.id).count).to eq(1)
    expect(link.price.to_i).to eq(4500)
    link.destroy!
    resource.update!(specialty: before['specialty'])
    expect(resource.reload.attributes.slice(*before.keys)).to eq(before)
    expect(Scheduling::ServicePrice.where(resource_id: resource.id).count).to eq(0)
  end
end
