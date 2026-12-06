# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Contact call API', type: :request do
  let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:headers) { agent.create_new_auth_token }
  let(:channel) { create(:channel_voice, account: account, phone_number: '+15551230000') }
  let(:voice_inbox) { channel.inbox }
  let(:contact) { create(:contact, account: account, phone_number: '+15550001111') }
  let(:call_sid) { 'CA1234567890abcdef' }

  before do
    allow(Twilio::VoiceWebhookSetupService).to receive(:new)
      .and_return(instance_double(Twilio::VoiceWebhookSetupService, perform: "AP#{SecureRandom.hex(8)}"))
    create(:inbox_member, user: agent, inbox: voice_inbox)
    allow_any_instance_of(Channel::Voice).to receive(:initiate_call).and_return({ call_sid: call_sid }) # rubocop:disable RSpec/AnyInstance
  end

  describe 'POST /api/v1/accounts/:account_id/contacts/:id/call' do
    it 'starts the dialog of a person at the call and answers with its thread', :aggregate_failures do
      expect do
        post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call", params: { inbox_id: voice_inbox.id }, headers: headers, as: :json
      end.to change(Conversation, :count).by(1).and change(CommunicationThread, :count).by(1)

      expect(response).to have_http_status(:success)
      conversation = Conversation.last
      expect(response.parsed_body).to include(
        'conversation_id' => conversation.display_id,
        'communication_thread_id' => conversation.communication_thread.display_id,
        'call_sid' => call_sid
      )
      expect(conversation.assignee).to eq(agent)
    end

    it 'leaves nothing behind when the call is refused', :aggregate_failures do
      allow_any_instance_of(Channel::Voice).to receive(:initiate_call).and_raise(ArgumentError, 'provider refused') # rubocop:disable RSpec/AnyInstance
      counts = [Conversation.count, CommunicationThread.count, Message.count]

      post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call", params: { inbox_id: voice_inbox.id }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect([Conversation.count, CommunicationThread.count, Message.count]).to eq(counts)
    end

    it 'starts an outbound call cleanly when the contact has historical CRM tasks without outcome_note', :aggregate_failures do
      prior_agent = create(:user, account: account, role: :agent)
      prior_conversation = create(:conversation, account: account, contact: contact, assignee: nil)
      call_type = create(:crm_task_type, account: account, code: 'call', name: 'Call')
      answered_outcome = create(
        :crm_task_outcome,
        account: account,
        task_type: call_type,
        code: 'answered',
        name: 'Answered',
        requires_note: false
      )
      done_status = create(:crm_task_status, account: account, code: 'done', name: 'Done', category: 'done')
      historical_task = create(
        :crm_task,
        account: account,
        originating_conversation: prior_conversation,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: answered_outcome,
        outcome: 'answered',
        outcome_note: nil,
        status: done_status,
        completed_at: 3.days.ago,
        assignee: prior_agent
      )
      answered_outcome.update!(requires_note: true)

      post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call",
           params: { inbox_id: voice_inbox.id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['call_sid']).to eq(call_sid)
      expect(contact.reload.owner).to eq(agent)
      expect(historical_task.reload.assignee).to eq(agent)
    end

    it 'starts an outbound call cleanly when the contact has an open reminder with a PENDING WhatsApp template', :aggregate_failures do
      prior_agent = create(:user, account: account, role: :agent)
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      whatsapp_channel.update!(
        message_templates: [
          {
            'name' => 'visit_reminder',
            'status' => 'APPROVED',
            'category' => 'UTILITY',
            'language' => 'en',
            'components' => [{ 'type' => 'BODY', 'text' => 'Your visit is scheduled soon' }]
          }
        ]
      )
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_channel.inbox)
      whatsapp_conversation = create(
        :conversation,
        account: account,
        inbox: whatsapp_channel.inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        assignee: prior_agent
      )
      reminder = create(
        :reminder,
        account: account,
        touch_conversation: whatsapp_conversation,
        owner: prior_agent,
        content_kind: :channel_template,
        body: nil,
        template_params: { 'name' => 'visit_reminder', 'language' => 'en', 'processed_params' => {} }
      )
      whatsapp_channel.update!(
        message_templates: [whatsapp_channel.message_templates.first.merge('status' => 'PENDING')]
      )
      voice_inbox.inbox_members.where(user: prior_agent).destroy_all

      post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call",
           params: { inbox_id: voice_inbox.id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['call_sid']).to eq(call_sid)
      expect(contact.reload.owner).to eq(agent)
      expect(reminder.reload.owner).to eq(agent)
    end

    it 'starts an outbound call cleanly and isolates corrupted open reminders while syncing valid siblings', :aggregate_failures do
      prior_agent = create(:user, account: account, role: :agent)
      prior_conversation = create(:conversation, account: account, contact: contact, assignee: nil)
      valid_reminder = create(
        :reminder,
        account: account,
        touch_conversation: prior_conversation,
        owner: prior_agent,
        body: 'Valid follow-up',
        scheduled_at: 2.hours.from_now
      )
      corrupted_reminder = create(
        :reminder,
        account: account,
        touch_conversation: prior_conversation,
        owner: prior_agent,
        body: 'Will be corrupted',
        scheduled_at: 3.hours.from_now
      )
      # rubocop:disable Rails/SkipsModelValidations -- Simulates corrupted historical reminder failing unrelated validation.
      corrupted_reminder.update_columns(body: nil)
      # rubocop:enable Rails/SkipsModelValidations

      post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call",
           params: { inbox_id: voice_inbox.id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['call_sid']).to eq(call_sid)
      expect(contact.reload.owner).to eq(agent)
      expect(valid_reminder.reload.owner).to eq(agent)
      expect(corrupted_reminder.reload.owner).to eq(prior_agent)
    end

    context 'with real transaction commits' do
      self.use_transactional_tests = false

      let(:prior_agent) { create(:user, account: account, role: :agent) }
      let(:whatsapp_channel) do
        create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false).tap do |wa|
          wa.update!(
            message_templates: [
              {
                'name' => 'visit_reminder',
                'status' => 'APPROVED',
                'category' => 'UTILITY',
                'language' => 'en',
                'components' => [{ 'type' => 'BODY', 'text' => 'Your visit is scheduled soon' }]
              }
            ]
          )
        end
      end

      it 'isolates corrupted historical conversations after call commit and syncs valid siblings', :aggregate_failures do
        contact.update!(owner: prior_agent)
        ownership = create(:assignment_client_ownership, account: account, contact: contact, user: prior_agent)
        legacy_inbox = create(:inbox, account: account)
        [legacy_inbox, whatsapp_channel.inbox].each do |inbox|
          create(:inbox_member, user: prior_agent, inbox: inbox)
          create(:inbox_member, user: agent, inbox: inbox)
        end
        corrupted_conversation = create(:conversation, account: account, inbox: legacy_inbox, contact: contact, assignee: prior_agent)
        contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_channel.inbox)
        valid_conversation = create(
          :conversation,
          account: account,
          inbox: whatsapp_channel.inbox,
          contact: contact,
          contact_inbox: contact_inbox,
          assignee: prior_agent
        )
        reminder = create(
          :reminder,
          account: account,
          touch_conversation: valid_conversation,
          owner: prior_agent,
          content_kind: :channel_template,
          body: nil,
          template_params: { 'name' => 'visit_reminder', 'language' => 'en', 'processed_params' => {} }
        )
        whatsapp_channel.update!(message_templates: [whatsapp_channel.message_templates.first.merge('status' => 'PENDING')])
        # rubocop:disable Rails/SkipsModelValidations -- Simulates corrupted historical conversation exceeding custom_attributes limit.
        corrupted_conversation.update_columns(custom_attributes: { 'legacy_note' => 'a' * 1501 })
        # rubocop:enable Rails/SkipsModelValidations
        voice_inbox.inbox_members.where(user: prior_agent).destroy_all
        allow(Rails.logger).to receive(:warn)

        post "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/call",
             params: { inbox_id: voice_inbox.id },
             headers: headers,
             as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['call_sid']).to eq(call_sid)
        expect(contact.reload.owner).to eq(agent)
        expect(ownership.reload.user).to eq(agent)
        expect(valid_conversation.reload.assignee).to eq(agent)
        expect(reminder.reload.owner).to eq(agent)
        expect(corrupted_conversation.reload.assignee).to eq(prior_agent)
        expect(Rails.logger).to have_received(:warn).with(
          "[Contacts::OwnerSyncService] Skipped invalid Conversation id=#{corrupted_conversation.id} " \
          "contact_id=#{contact.id} account_id=#{account.id}: custom_attributes"
        )
      end
    end
  end
end
