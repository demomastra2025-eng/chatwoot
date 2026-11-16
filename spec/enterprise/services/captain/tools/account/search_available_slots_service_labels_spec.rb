require 'rails_helper'

# What the LLM is told about the source of the times it receives.
RSpec.describe Captain::Tools::Account::SearchAvailableSlotsService do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 4, 19, 12)) { example.run } }

  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:tool) { described_class.new(assistant, user: user) }
  let(:service_record) { create(:scheduling_service, account: account, name: 'Consultation', duration_min: 30) }
  let(:from_time) { Time.zone.parse('2026-04-20 09:00:00 +0500') }
  let(:to_time) { Time.zone.parse('2026-04-20 11:00:00 +0500') }

  before { account.enable_features!('scheduling') }

  def create_resource(name, **attributes)
    create(:scheduling_resource, account: account, name: name, timezone: 'Asia/Almaty', **attributes).tap do |record|
      create(:scheduling_work_rule, account: account, resource: record, weekday: 1, start_minute: 9 * 60, end_minute: 11 * 60)
    end
  end

  def link(resource, active: true)
    create(:scheduling_service_price, account: account, service: service_record, resource: resource, active: active)
  end

  def search(**arguments)
    JSON.parse(tool.execute(from: from_time.iso8601, to: to_time.iso8601, **arguments))
  end

  it 'searches a requested specialist without a link to the service and labels the match as unverified' do
    resource = create_resource('Local')
    link(resource, active: false)

    payload = search(resource_ids: [resource.id], service_id: service_record.id, limit: 1)

    expect(payload).to include('total_slots' => 1, 'service_link_status' => 'price_link_unverified',
                               'candidate_resource_ids' => [resource.id])
    expect(payload['slots'].first).to include('resource_id' => resource.id, 'service_eligibility_status' => 'price_link_unverified')
  end

  it 'asks for the specialist first, as a retryable business answer, when no specialist is recorded for the service' do
    create_resource('Local')

    result = tool.execute(from: from_time.iso8601, to: to_time.iso8601, service_id: service_record.id)

    expect(Captain::ToolResult.render(result)).to start_with('ERROR:')
    expect(Captain::ToolResult.render(result)).to include(described_class::RESOURCE_REQUIRED_MESSAGE, 'RESOURCE_REQUIRED', 'resource_required')
    expect(Captain::ToolResult.render(result)).not_to include('Service is not available for the requested specialists')
    expect(Captain::Runtime::ToolFailure.classify(result)).to eq('business')
  end

  it 'reports a confirmed local link with the local source' do
    resource = create_resource('Local')
    link(resource)

    payload = search(resource_ids: [resource.id], service_id: service_record.id, limit: 2)

    expect(payload).to include('total_slots' => 2, 'slot_count_scope' => 'returned_only', 'service_link_status' => 'local_configured',
                               'candidate_resource_ids' => [resource.id])
    expect(payload['availability']).to include('status' => 'local_only')
  end

  it 'publishes the service match as missing for a MedElement-linked resource' do
    resource = create_resource('Provider', custom_attributes: { 'medelement_specialist_code' => 'code-1' })
    link(resource)
    allow(Llm::EventBus).to receive(:publish)

    payload = search(resource_ids: [resource.id], service_id: service_record.id)

    expect(payload).to include('service_link_status' => 'price_link_unverified')
    expect(Llm::EventBus).to have_received(:publish).with('captain.service_match_missing', hash_including(resource_ids: []))
  end

  it 'tells the model that nothing is confirmed after a provider failure and creates no appointment' do
    resource = create_resource('Provider', custom_attributes: { 'medelement_specialist_code' => 'code-1' })
    link(resource)
    expect(Integrations::Medelement::Client).not_to receive(:new)

    payload = search(resource_ids: [resource.id], service_id: service_record.id)

    expect(payload).to include('slots' => [], 'total_slots' => 0)
    expect(payload['availability']).to include('status' => 'degraded')
    expect(Scheduling::Appointment.count).to eq(0)
  end
end
