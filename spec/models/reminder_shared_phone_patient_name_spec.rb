require 'rails_helper'

RSpec.describe Reminder do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:channel) do
    create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false)
  end
  let(:holder) { create(:contact, account: account, name: 'Holder', phone_number: '+77000000009') }
  let(:patient) { create(:contact, account: account, name: 'Patient', last_name: 'Family', middle_name: 'Middle', phone_number: nil) }
  let(:contact_inbox) { create(:contact_inbox, contact: holder, inbox: channel.inbox, source_id: '77000000009') }
  let(:conversation) do
    create(:conversation, account: account, inbox: channel.inbox, contact: holder, contact_inbox: contact_inbox)
  end
  let(:starts_at) { 2.days.from_now.in_time_zone('Asia/Almaty').change(hour: 10, min: 0, sec: 0) }
  let(:appointment) do
    create(:scheduling_appointment, account: account, contact: holder, patient_contact: patient, conversation: conversation,
                                    client_first_name: 'Patient', client_last_name: 'Family', client_middle_name: 'Middle',
                                    client_name: 'Patient Family', starts_at: starts_at, ends_at: starts_at + 30.minutes)
  end
  let(:body) { '[Name](field://contact.name)|{{contact.name}}|[Last](field://contact.last_name)|[Middle](field://contact.middle_name)' }
  let(:reminder) do
    create(:reminder, account: account, remindable: appointment, conversation: conversation, target_inbox: channel.inbox,
                      body: body, timezone: 'Asia/Almaty')
  end

  before do
    create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: holder,
                     message_type: :incoming, content: 'Hello', created_at: 1.hour.ago)
  end

  it 'renders the patient while preserving the shared holder route and database records' do
    expect(reminder.reload.renderable_body).to eq('Patient|Patient|Family|Middle')
    expect(reminder).to have_attributes(target_contact_id: holder.id, target_conversation_id: conversation.id)
    expect(holder.reload.name).to eq('Holder')
    expect(patient.reload.name).to eq('Patient')
  end

  it 'renders the holder for the holder own appointment on the same family chat' do
    appointment.update!(patient_contact: holder, client_first_name: 'Holder', client_name: 'Holder')
    expect(reminder.renderable_body).to start_with('Holder|Holder|')
    expect(reminder.target_contact_id).to eq(holder.id)
  end

  it 'renders already-saved pending nested template parameters without changing their snapshot' do
    channel.update!(message_templates: [{ name: 'visit', language: 'ru', status: 'APPROVED',
                                          components: [{ type: 'BODY', text: '{{1}}' }] }])
    reminder.update!(content_kind: :channel_template, template_params: {
                       name: 'visit', language: 'ru', processed_params: { body: { '1' => '[Name](field://contact.name)' },
                                                                          buttons: [{ parameter: '{{contact.name}}' }] }
                     })
    snapshot = reminder.reload.template_params.deep_dup
    expect(reminder.renderable_template_params.dig('processed_params', 'body', '1')).to eq('Patient')
    expect(reminder.renderable_template_params.dig('processed_params', 'buttons', 0, 'parameter')).to eq('Patient')
    expect(reminder.reload.template_params).to eq(snapshot)
    expect(reminder).to be_pending
  end

  [
    ['structured name', { name: 'Patient Family', last_name: 'Family', middle_name: 'Middle' }, 'Patient'],
    ['structured first-last-middle name', { name: 'Patient Family Middle', last_name: 'Family', middle_name: 'Middle' }, 'Patient'],
    ['structured first-middle-last name', { name: 'Patient Middle Family', last_name: 'Family', middle_name: 'Middle' }, 'Patient'],
    ['structured blank name', { name: '', last_name: 'Family', custom_attributes: { 'medelement_first_name' => ' Imported ' } }, 'Imported'],
    ['imported structured legacy name', { name: 'Given Compound Family Middle', last_name: nil, middle_name: nil,
                                          custom_attributes: { 'medelement_first_name' => 'Given Compound',
                                                               'medelement_last_name' => 'Family',
                                                               'medelement_middle_name' => 'Middle' } }, 'Given Compound'],
    ['imported legacy first name only', { name: 'Legacy Label', last_name: nil, middle_name: nil,
                                          custom_attributes: { 'medelement_first_name' => 'Given Compound' } }, 'Given Compound'],
    ['imported legacy suffixes only', { name: 'Given Compound Family Middle', last_name: nil, middle_name: nil,
                                        custom_attributes: { 'medelement_last_name' => 'Family',
                                                             'medelement_middle_name' => 'Middle' } }, 'Given Compound'],
    ['unstructured name', { name: 'Patient Family', last_name: nil, middle_name: nil }, 'Patient'],
    ['imported unstructured name', { name: 'Legacy Label', last_name: nil, middle_name: nil,
                                     custom_attributes: { 'medelement_first_name' => ' Imported ' } }, 'Imported']
  ].each do |label, attributes, expected|
    it "renders first_name from #{label} in body and nested pending parameters" do
      patient.update_columns(attributes) # rubocop:disable Rails/SkipsModelValidations
      reminder.update!(body: '[F](field://contact.first_name)')
      expect(FieldReferences::RendererService.new(contact: patient.reload).render(reminder.body)).to eq(expected)
      # A blank patient card deliberately uses the appointment snapshot in the reminder projection.
      expected_reminder_name = attributes[:name].empty? ? 'Patient' : expected
      expect(reminder.renderable_body).to eq(expected_reminder_name)
      channel.update!(message_templates: [{ name: 'visit', language: 'ru', status: 'APPROVED',
                                            components: [{ type: 'BODY', text: '{{1}}' }] }])
      reminder.update!(content_kind: :channel_template, template_params: {
                         name: 'visit', language: 'ru', processed_params: { body: { '1' => reminder.body },
                                                                            buttons: [{ parameter: reminder.body }] }
                       })
      snapshot = reminder.reload.template_params.deep_dup
      rendered = reminder.renderable_template_params.fetch('processed_params')
      expect(rendered.dig('body', '1')).to eq(expected_reminder_name)
      expect(rendered.dig('buttons', 0, 'parameter')).to eq(expected_reminder_name)
      expect(reminder.reload.template_params).to eq(snapshot)
      expect(reminder).to be_pending
    end
  end

  it 'keeps explicit appointment fields with a patient different from the conversation contact' do
    reminder.update!(body: '[ID](field://appointment.id)|{{appointment.id}}|[Date](field://appointment.start_date)|' \
                           '[Time](field://appointment.start_time)|[Doctor](field://appointment.resource_name)|' \
                           '[Service](field://appointment.service_name_snapshot)|[Patient](field://appointment.client_name)')
    rendered = reminder.renderable_body
    expect(rendered).to eq("#{appointment.id}|#{appointment.id}|#{starts_at.strftime('%d.%m.%Y')}|10:00|" \
                           "#{appointment.resource.name}|#{appointment.service.name}|Patient Family")
  end

  it 'uses explicit booking identity when a legacy appointment has no patient card' do
    appointment.update!(patient_contact: nil)
    expect(reminder.renderable_body).to eq('Patient|Patient|Family|Middle')
    expect(holder.reload.name).to eq('Holder')
  end

  %i[missing blank foreign].each do |patient_state|
    it "ignores imported card names for a #{patient_state} patient when rendering the booking snapshot" do
      imported = { 'medelement_first_name' => 'Holder Imported', 'medelement_last_name' => 'Holder Family',
                   'medelement_middle_name' => 'Holder Middle', 'keep' => 'Unrelated' }
      holder.update!(custom_attributes: imported)
      case patient_state
      when :missing
        appointment.update!(patient_contact: nil)
      when :blank
        patient.update_columns(name: '', custom_attributes: imported) # rubocop:disable Rails/SkipsModelValidations
      when :foreign
        foreign = create(:contact, name: 'Foreign', custom_attributes: imported)
        appointment.update_column(:patient_contact_id, foreign.id) # rubocop:disable Rails/SkipsModelValidations
      end
      reminder.update!(body: '[F](field://contact.first_name)')
      snapshot = holder.reload.attributes.deep_dup
      projection = reminder.send(:rendering_contact)
      expect(projection).to be_readonly
      expect(projection.custom_attributes).to eq('keep' => 'Unrelated')
      expect(reminder.renderable_body).to eq('Patient')
      expect(holder.reload.attributes).to eq(snapshot)
      expect(patient.reload.custom_attributes).to eq(imported) if patient_state == :blank
      expect(reminder.target_contact_id).to eq(holder.id)
    end
  end

  it 'uses client_name when no structured first name exists' do
    appointment.update!(patient_contact: nil, client_first_name: nil)
    expect(reminder.renderable_body).to start_with('Patient Family|Patient Family|')
  end

  it 'fills a blank card name from the booking without saving the projection' do
    patient.update_columns(name: '') # rubocop:disable Rails/SkipsModelValidations
    expect(reminder.reload.renderable_body).to eq('Patient|Patient|Family|Middle')
    expect(patient.reload.name).to eq('')
  end

  it 'renders booking identity even when there is no appointment contact' do
    appointment.update!(patient_contact: nil, contact: nil)
    expect(reminder.renderable_body).to eq('Patient|Patient|Family|Middle')
  end

  it 'prefers a named patient card over a stale appointment snapshot' do
    appointment.update!(client_first_name: 'Stale', client_name: 'Stale')
    expect(reminder.renderable_body).to eq('Patient|Patient|Family|Middle')
  end

  it 'does not read a foreign patient card' do
    foreign = create(:contact, name: 'Foreign')
    appointment.update_column(:patient_contact_id, foreign.id) # rubocop:disable Rails/SkipsModelValidations
    expect(reminder.reload.renderable_body).to eq('Patient|Patient|Family|Middle')
  end

  it 'keeps conversation reminders on their ordinary contact' do
    reminder.update!(remindable: conversation)
    expect(reminder.renderable_body).to start_with('Holder|Holder|')
  end

  it 'selects template language from the holder, while rendering the patient name' do
    allow(holder).to receive(:preferred_client_language).and_return('kk')
    allow(patient).to receive(:preferred_client_language).and_return('ru')
    allow(account).to receive(:bilingual_templates_enabled?).and_return(false)
    channel.update!(message_templates: %w[ru kk].map do |language|
      { name: "visit_#{language}", language: language, status: 'APPROVED', components: [{ type: 'BODY', text: '{{1}}' }] }
    end)
    reminder.update!(content_kind: :channel_template, template_params: {
                       name: 'visit_ru', language: 'ru', processed_params: { body: { '1' => '[Name](field://contact.name)' } }
                     })
    reminder.target_contact = holder
    expect(reminder.renderable_template_params).to include('name' => 'visit_kk', 'language' => 'kk')
    expect(reminder.renderable_template_params.dig('processed_params', 'body', '1')).to eq('Patient')
  end

  it 'does not batch relatives under the primary patient name even when batching is enabled' do
    reminder.update!(metadata: { 'batch_same_day_appointments' => true })
    other = create(:scheduling_appointment, account: account, contact: holder, patient_contact: holder, conversation: conversation,
                                            client_name: 'Holder', starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
    sibling = create(:reminder, account: account, remindable: other, conversation: conversation, body: body,
                                metadata: { 'batch_same_day_appointments' => true })
    batcher = Reminders::SameDayAppointmentBatcher.new(reminder: reminder)
    expect(batcher).not_to be_batchable
    expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id])
    expect(sibling.renderable_body).to start_with('Holder|Holder|')
    expect(sibling.reload).to be_pending
  end

  it 'materializes separate patient and holder messages in the same WhatsApp conversation' do
    create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: holder,
                     message_type: :incoming, content: 'Hello', created_at: 1.hour.ago)
    first = reminder
    other = create(:scheduling_appointment, account: account, contact: holder, patient_contact: holder, conversation: conversation,
                                            client_name: 'Holder', starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
    second = create(:reminder, account: account, remindable: other, conversation: conversation, body: body)
    [first, second].each do |touch|
      message = Reminders::ExecuteService.new(reminder: touch, processing_claim: touch.mark_processing!).perform
      expect(message.conversation_id).to eq(conversation.id)
      expect(touch.reload.target_contact_id).to eq(holder.id)
      expect(message.content).to start_with(touch == first ? 'Patient|Patient|' : 'Holder|Holder|')
    end
  end

  it 'reads batching opt-in from both Hash and Array action parameters' do
    params = { 'body' => 'Visit reminder', 'timing_mode' => 'relative', 'relative_anchor' => 'appointment.starts_at',
               'relative_offset_seconds' => -3600, 'timezone' => 'UTC', 'batch_same_day_appointments' => true }
    rule = create(:automation_rule, account: account, event_name: 'appointment_created',
                                    actions: [{ action_name: 'create_touch', action_params: params }])
    reminder.update!(metadata: { 'automation_rule_id' => rule.id })
    expect(Reminders::SameDayAppointmentBatcher.new(reminder: reminder).send(:same_day_batching_enabled?)).to be(true)
    rule.update!(actions: [{ action_name: 'create_touch', action_params: [params] }])
    expect(Reminders::SameDayAppointmentBatcher.new(reminder: reminder).send(:same_day_batching_enabled?)).to be(true)
    rule.update!(actions: [{ action_name: 'create_touch', action_params: params.merge('batch_same_day_appointments' => false) }])
    expect(Reminders::SameDayAppointmentBatcher.new(reminder: reminder).send(:same_day_batching_enabled?)).to be(false)
  end

  context 'when comparing patient identities for batching' do
    let(:other) do
      create(:scheduling_appointment, account: account, contact: holder, patient_contact: patient, conversation: conversation,
                                      client_name: appointment.client_name, starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
    end
    let(:batcher) { Reminders::SameDayAppointmentBatcher.new(reminder: reminder) }

    before do
      reminder.update!(metadata: { 'batch_same_day_appointments' => true })
      create(:reminder, account: account, remindable: other, conversation: conversation, body: body,
                        metadata: { 'batch_same_day_appointments' => true })
    end

    it 'batches the same patient card despite a revised appointment name snapshot' do
      other.update!(client_name: 'Revised Snapshot')
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id, other.id])
      expect(batcher).to be_batchable
    end

    it 'never batches distinct sibling cards with identical name snapshots' do
      sibling = create(:contact, account: account, name: patient.name, phone_number: nil)
      other.update!(patient_contact: sibling)
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id])
      expect(batcher).not_to be_batchable
    end

    it 'does not mix a verified patient card with a missing patient card' do
      other.update!(patient_contact: nil)
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id])
    end

    it 'does not mix a missing patient card with a verified patient card' do
      appointment.update!(patient_contact: nil)
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id])
    end

    it 'falls back to the same holder and normalized structured booking name without verified cards' do
      appointment.update!(patient_contact: nil)
      other.update!(patient_contact: nil)
      other.update_columns(client_name: '', client_first_name: ' patient ', client_last_name: ' FAMILY ', # rubocop:disable Rails/SkipsModelValidations
                           client_middle_name: nil)
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id, other.id])
    end

    it 'rejects different legacy booking names without verified cards' do
      appointment.update!(patient_contact: nil)
      other.update!(patient_contact: nil, client_name: 'Sibling')
      expect(batcher.batched_appointments.map(&:id)).to eq([appointment.id])
    end
  end

  it 'still batches two same-day visits of the same patient' do
    reminder.update!(metadata: { 'batch_same_day_appointments' => true })
    other = create(:scheduling_appointment, account: account, contact: holder, patient_contact: patient, conversation: conversation,
                                            client_name: appointment.client_name, starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
    create(:reminder, account: account, remindable: other, conversation: conversation, body: body,
                      metadata: { 'batch_same_day_appointments' => true })
    batcher = Reminders::SameDayAppointmentBatcher.new(reminder: reminder)
    expect(batcher).to be_batchable
    expect(batcher.decorate_content(reminder.renderable_body)).to include('Patient|Patient|Family|Middle', '10:00', '11:00')
  end
end
