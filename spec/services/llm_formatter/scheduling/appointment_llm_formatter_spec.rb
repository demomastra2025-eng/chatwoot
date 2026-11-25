require 'rails_helper'

RSpec.describe LlmFormatter::Scheduling::AppointmentLlmFormatter do
  let(:account) { create(:account) }
  let(:resource) do
    create(
      :scheduling_resource,
      account: account,
      name: 'Валиева Айдана',
      custom_attributes: { 'public_display_name' => 'Эльмира' }
    )
  end
  let(:service) { create(:scheduling_service, account: account, name: 'Профгигиена') }
  let(:contact) { create(:contact, account: account, name: 'Динара', phone_number: '+77015554433') }
  let(:appointment) do
    create(
      :scheduling_appointment,
      account: account,
      resource: resource,
      service: service,
      contact: contact,
      starts_at: 1.day.from_now.change(min: 0),
      ends_at: 1.day.from_now.change(min: 0) + 1.hour,
      duration_min: 60
    )
  end

  describe '#format / #to_llm_text' do
    it 'renders public_display_name for LLM output while preserving internal resource.name for admin payloads' do
      llm_text = appointment.to_llm_text
      admin_payload = Scheduling::PayloadBuilder.resource(resource)

      expect(llm_text).to include('Specialist: Эльмира')
      expect(llm_text).not_to include('Валиева', 'Айдана')
      expect(admin_payload[:name]).to eq('Валиева Айдана')
    end
  end
end
