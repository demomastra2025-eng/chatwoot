require 'rails_helper'
describe WebhookListener do
  let(:listener) { described_class.instance }
  let!(:account) { create(:account, limits: { non_web_inboxes: 10 }) }
  let(:report_identity) { Reports::UpdateAccountIdentity.new(account, Time.zone.now) }
  let!(:user) { create(:user, account: account) }
  let!(:inbox) { create(:inbox, account: account) }
  let!(:contact) { create(:contact, account: account) }
  let!(:conversation) { create(:conversation, account: account, inbox: inbox, assignee: user) }
  let!(:message) do
    create(:message, message_type: 'outgoing',
                     account: account, inbox: inbox, conversation: conversation)
  end
  let!(:message_created_event) { Events::Base.new(event_name, Time.zone.now, message: message) }
  let!(:conversation_created_event) { Events::Base.new(event_name, Time.zone.now, conversation: conversation) }
  let!(:contact_event) { Events::Base.new(event_name, Time.zone.now, contact: contact) }

  describe '#conversation_bot_handoff' do
    let(:event_name) { Events::Types::CONVERSATION_BOT_HANDOFF }

    it 'queues the exact scoped handoff contract only for a subscribed account webhook' do
      dialog = create(:conversation, account: account, inbox: inbox, contact: contact, status: :pending)
      contact.update!(name: 'Synthetic client', phone_number: '+77005550123')
      anchor = create(
        :message,
        conversation: dialog,
        inbox: inbox,
        account: account,
        sender: contact,
        message_type: :incoming,
        content: 'Call +77005550123',
        skip_runtime_events: true
      )
      dialog.bot_handoff!(audit: { handoff: { source: 'router', reason: 'Asked for staff' } })
      generation = dialog.status_transitions.maximum(:id)
      event = Events::Base.new(event_name, Time.current, conversation: dialog.reload, handoff_generation: generation)
      webhook = create(:webhook, account: account, subscriptions: ['conversation_bot_handoff'])
      create(:webhook, account: account, url: 'https://unsubscribed.example.com', subscriptions: ['message_created'])
      create(:webhook, account: create(:account), subscriptions: ['conversation_bot_handoff'])

      payload = {
        event: 'conversation_bot_handoff',
        account_id: account.id,
        conversation_id: dialog.id,
        conversation_display_id: dialog.display_id,
        inbox_id: inbox.id,
        channel_type: inbox.channel_type,
        conversation: { id: dialog.id, display_id: dialog.display_id, status: 'open', inbox_id: inbox.id, channel: inbox.channel_type },
        inbox: { id: inbox.id, name: inbox.name, channel_type: inbox.channel_type },
        contact: { id: contact.id, name: 'Synthetic client' },
        handoff_source: 'router',
        handoff_generation: generation,
        anchor_inbound_message_id: anchor.id,
        handoff_reason: 'Asked for staff',
        last_inbound_message: { id: anchor.id, excerpt: 'Call [номер]', created_at: anchor.created_at.iso8601(6) }
      }
      expect(WebhookJob).to receive(:perform_later).with(
        webhook.url, payload, :account_webhook, webhook_id: webhook.id, delivery_id: instance_of(String)
      ).once
      listener.conversation_bot_handoff(event)
    end

    it 'ignores legacy events without a committed Captain handoff generation' do
      expect(WebhookJob).not_to receive(:perform_later)
      listener.conversation_bot_handoff(conversation_created_event)
    end
  end

  describe '#message_created' do
    let(:event_name) { :'message.created' }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.message_created(message_created_event)
      end
    end

    context 'when webhook is configured and event is subscribed' do
      it 'triggers the webhook event' do
        webhook = create(:webhook, inbox: inbox, account: account)
        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, message.webhook_data.merge(event: 'message_created'), :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.message_created(message_created_event)
      end

      it 'excludes the agent prompt and execution trace from account webhooks' do
        webhook = create(:webhook, inbox: inbox, account: account)
        assistant = create(:captain_assistant, account: account, description: 'Private agent instructions')
        message.update!(sender: assistant, additional_attributes: { 'captain_trace' => { 'reasoning' => 'Private reasoning' } })

        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url,
          satisfy do |payload|
            payload[:content] == message.webhook_content &&
              payload[:additional_attributes].exclude?('captain_trace') &&
              payload[:sender].keys == %i[id name avatar_url created_at type] &&
              payload.dig(:conversation, :messages)&.last&.dig(:additional_attributes)&.exclude?('captain_trace')
          end,
          :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        )

        listener.message_created(message_created_event)
      end
    end

    context 'when webhook is configured and event is not subscribed' do
      it 'does not trigger the webhook event' do
        create(:webhook, subscriptions: ['conversation_created'], inbox: inbox, account: account)
        expect(WebhookJob).not_to receive(:perform_later)
        listener.message_created(message_created_event)
      end
    end

    context 'when inbox is an API Channel' do
      it 'triggers webhook if webhook_url is present' do
        channel_api = create(:channel_api, account: account)
        api_inbox = channel_api.inbox
        api_conversation = create(:conversation, account: account, inbox: api_inbox, assignee: user)
        api_message = create(
          :message,
          message_type: 'outgoing',
          account: account,
          inbox: api_inbox,
          conversation: api_conversation
        )
        api_event = Events::Base.new(event_name, Time.zone.now, message: api_message)
        expect(WebhookJob).to receive(:perform_later).with(
          channel_api.webhook_url, api_message.webhook_data.merge(event: 'message_created'),
          :api_inbox_webhook, webhook_id: channel_api.id, delivery_id: instance_of(String)
        ).once
        listener.message_created(api_event)
      end

      it 'excludes the agent prompt and execution trace from API channel webhooks' do
        channel_api = create(:channel_api, account: account)
        assistant = create(:captain_assistant, account: account, description: 'Private agent instructions')
        api_conversation = create(:conversation, account: account, inbox: channel_api.inbox, assignee: user)
        api_message = create(
          :message, message_type: 'outgoing', account: account, inbox: channel_api.inbox,
                    conversation: api_conversation, sender: assistant,
                    additional_attributes: { 'captain_trace' => { 'tool_steps' => ['Private tool result'] } }
        )
        api_event = Events::Base.new(event_name, Time.zone.now, message: api_message)

        expect(WebhookJob).to receive(:perform_later).with(
          channel_api.webhook_url,
          satisfy do |payload|
            payload[:additional_attributes].exclude?('captain_trace') &&
              payload[:sender].keys == %i[id name avatar_url created_at type]
          end,
          :api_inbox_webhook,
          webhook_id: channel_api.id, delivery_id: instance_of(String)
        )

        listener.message_created(api_event)
      end

      it 'does not trigger webhook if webhook_url is not present' do
        channel_api = create(:channel_api, webhook_url: nil, account: account)
        api_inbox = channel_api.inbox
        api_conversation = create(:conversation, account: account, inbox: api_inbox, assignee: user)
        api_message = create(
          :message,
          message_type: 'outgoing',
          account: account,
          inbox: channel_api.inbox,
          conversation: api_conversation
        )
        api_event = Events::Base.new(event_name, Time.zone.now, message: api_message)
        expect(WebhookJob).not_to receive(:perform_later)
        listener.message_created(api_event)
      end
    end
  end

  describe '#conversation_created' do
    let(:event_name) { :'conversation.created' }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.conversation_created(conversation_created_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        webhook = create(:webhook, inbox: inbox, account: account)
        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, conversation.webhook_data.merge(event: 'conversation_created'), :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.conversation_created(conversation_created_event)
      end
    end

    context 'when inbox is an API Channel' do
      it 'triggers webhook if webhook_url is present' do
        channel_api = create(:channel_api, account: account)
        api_inbox = channel_api.inbox
        api_conversation = create(:conversation, account: account, inbox: api_inbox, assignee: user)
        api_event = Events::Base.new(event_name, Time.zone.now, conversation: api_conversation)
        expect(WebhookJob).to receive(:perform_later).with(
          channel_api.webhook_url,
          api_conversation.webhook_data.merge(event: 'conversation_created'),
          :api_inbox_webhook, webhook_id: channel_api.id, delivery_id: instance_of(String)
        ).once
        listener.conversation_created(api_event)
      end

      it 'does not trigger webhook if webhook_url is not present' do
        channel_api = create(:channel_api, webhook_url: nil, account: account)
        api_inbox = channel_api.inbox
        api_conversation = create(:conversation, account: account, inbox: api_inbox, assignee: user)
        api_event = Events::Base.new(event_name, Time.zone.now, conversation: api_conversation)
        expect(WebhookJob).not_to receive(:perform_later)
        listener.conversation_created(api_event)
      end
    end
  end

  describe '#conversation_updated' do
    it 'omits AI session data from old and new conversation attributes' do
      webhook = create(:webhook, inbox: inbox, account: account, subscriptions: ['conversation_updated'])
      old_attributes = { 'captain_agent_session' => { 'operations' => { 'result' => 'Private old result' } } }
      new_attributes = old_attributes.merge('referer' => 'https://example.test')
      event = Events::Base.new(
        :'conversation.updated',
        Time.zone.now,
        conversation: conversation,
        changed_attributes: { additional_attributes: [old_attributes, new_attributes] }
      )

      expect(WebhookJob).to receive(:perform_later).with(
        webhook.url,
        hash_including(changed_attributes: [
                         { additional_attributes: {
                           previous_value: {}, current_value: { 'referer' => 'https://example.test' }
                         } }
                       ]),
        :account_webhook,
        webhook_id: webhook.id, delivery_id: instance_of(String)
      )

      listener.conversation_updated(event)
    end

    let(:custom_attributes) { { test: nil } }
    let!(:conversation_updated_event) do
      Events::Base.new(
        event_name, Time.zone.now,
        conversation: conversation.reload,
        changed_attributes: {
          custom_attributes: [{ test: nil }, { test: 'testing custom attri webhook' }]
        }
      )
    end
    let(:event_name) { :'conversation.updated' }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.conversation_updated(conversation_updated_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        webhook = create(:webhook, inbox: inbox, account: account)

        conversation.update(custom_attributes: { test: 'testing custom attri webhook' })

        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url,
          conversation.webhook_data.merge(
            event: 'conversation_updated',
            changed_attributes: [
              {
                custom_attributes: {
                  previous_value: { test: nil },
                  current_value: { test: 'testing custom attri webhook' }
                }
              }
            ]
          ),
          :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once

        listener.conversation_updated(conversation_updated_event)
      end
    end
  end

  describe '#contact_created' do
    let(:event_name) { :'contact.created' }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.contact_created(contact_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        webhook = create(:webhook, account: account)
        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, contact.webhook_data.merge(event: 'contact_created'), :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.contact_created(contact_event)
      end
    end
  end

  describe '#contact_updated' do
    let(:event_name) { :'contact.updated' }
    let!(:contact_updated_event) { Events::Base.new(event_name, Time.zone.now, contact: contact, changed_attributes: changed_attributes) }
    let(:changed_attributes) { { 'name' => ['Jane', 'Jane Doe'] } }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.contact_updated(contact_updated_event)
      end
    end

    context 'when webhook is configured and there is no changed attributes' do
      let(:changed_attributes) { {} }

      it 'triggers webhook' do
        create(:webhook, account: account)
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.contact_updated(contact_updated_event)
      end
    end

    context 'when webhook is configured and there are changed attributes' do
      it 'triggers webhook' do
        webhook = create(:webhook, account: account)
        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url,
          contact.webhook_data.merge(
            event: 'contact_updated',
            changed_attributes: [{ 'name' => { :current_value => 'Jane Doe', :previous_value => 'Jane' } }]
          ),
          :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.contact_updated(contact_updated_event)
      end
    end
  end

  describe '#inbox_created' do
    let(:event_name) { :'inbox.created' }
    let!(:inbox_created_event) { Events::Base.new(event_name, Time.zone.now, inbox: inbox) }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.inbox_created(inbox_created_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        inbox_data = Inbox::EventDataPresenter.new(inbox).push_data
        webhook = create(:webhook, account: account, subscriptions: ['inbox_created'])
        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, inbox_data.merge(event: 'inbox_created'), :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.inbox_created(inbox_created_event)
      end
    end
  end

  describe '#inbox_updated' do
    let(:event_name) { :'inbox.updated' }
    let!(:inbox_updated_event) { Events::Base.new(event_name, Time.zone.now, inbox: inbox, changed_attributes: changed_attributes) }
    let(:changed_attributes) { {} }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.inbox_updated(inbox_updated_event)
      end
    end

    context 'when webhook is configured and there are no changed attributes' do
      it 'triggers webhook' do
        create(:webhook, account: account, subscriptions: ['inbox_updated'])
        expect(WebhookJob).to receive(:perform_later).exactly(0).times
        listener.inbox_updated(inbox_updated_event)
      end
    end

    context 'when webhook is configured' do
      let(:changed_attributes) { { 'name' => ['Inbox 1', inbox.name] } }

      it 'triggers webhook' do
        webhook = create(:webhook, account: account, subscriptions: ['inbox_updated'])

        inbox_data = Inbox::EventDataPresenter.new(inbox).push_data
        changed_attributes_data = [{ 'name' => { 'previous_value': 'Inbox 1', 'current_value': inbox.name } }]

        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url,
          inbox_data.merge(event: 'inbox_updated', changed_attributes: changed_attributes_data),
          :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once

        listener.inbox_updated(inbox_updated_event)
      end
    end
  end

  # The inbox webhooks go to every account webhook that subscribes to them: the credentials of the channel never go with them
  describe 'the channel in the inbox webhooks' do
    let(:event_name) { :'inbox.created' }
    let(:channel) do
      create(:channel_telegram_personal, account: account, string_session: '1BVtsOK8Bu-webhook-session', api_hash: 'webhook-api-hash',
                                         runtime_state: { 'qr_login_url' => 'tg://login?token=webhook-login' })
    end

    it 'sends the channel of inbox_created and inbox_updated with its credentials filtered', :aggregate_failures do
      create(:webhook, account: account, subscriptions: %w[inbox_created inbox_updated])
      payloads = []
      allow(WebhookJob).to receive(:perform_later) { |_url, payload, *| payloads << payload }

      listener.inbox_created(Events::Base.new(event_name, Time.zone.now, inbox: channel.inbox))
      listener.inbox_updated(Events::Base.new(:'inbox.updated', Time.zone.now, inbox: channel.inbox, changed_attributes: { 'name' => %w[a b] }))

      expect(payloads.pluck(:event)).to eq(%w[inbox_created inbox_updated])
      payloads.each do |payload|
        expect(payload.to_json).not_to include('1BVtsOK8Bu-webhook-session', 'webhook-api-hash', channel.webhook_secret, 'webhook-login')
        expect(payload[:channel]).to include(
          'string_session' => '[FILTERED]', 'api_hash' => '[FILTERED]', 'webhook_secret' => '[FILTERED]',
          'phone_number' => channel.phone_number, 'runtime_state' => { 'ignored_chat_ids' => [], 'sync_groups' => false }
        )
      end
    end
  end

  describe '#conversation_typing_on' do
    let(:event_name) { :'conversation.typing_on' }
    let!(:typing_event) { Events::Base.new(event_name, Time.zone.now, conversation: conversation, user: user) }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).not_to receive(:perform_later)
        listener.conversation_typing_on(typing_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        webhook = create(:webhook, inbox: inbox, account: account, subscriptions: ['conversation_typing_on'])

        payload = {
          event: 'conversation_typing_on',
          user: user.webhook_data,
          conversation: conversation.webhook_data,
          is_private: false
        }

        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, payload, :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.conversation_typing_on(typing_event)
      end
    end

    context 'when inbox is an API Channel' do
      it 'triggers webhook if webhook_url is present' do
        channel_api = create(:channel_api, account: account)
        api_inbox = channel_api.inbox
        api_conversation = create(:conversation, account: account, inbox: api_inbox, assignee: user)
        api_event = Events::Base.new(event_name, Time.zone.now, conversation: api_conversation, user: user, is_private: false)

        payload = {
          event: 'conversation_typing_on',
          user: user.webhook_data,
          conversation: api_conversation.webhook_data,
          is_private: false
        }

        expect(WebhookJob).to receive(:perform_later).with(
          channel_api.webhook_url, payload, :api_inbox_webhook,
          webhook_id: channel_api.id, delivery_id: instance_of(String)
        ).once
        listener.conversation_typing_on(api_event)
      end
    end
  end

  describe '#conversation_typing_off' do
    let(:event_name) { :'conversation.typing_off' }
    let!(:typing_event) { Events::Base.new(event_name, Time.zone.now, conversation: conversation, user: user, is_private: false) }

    context 'when webhook is not configured' do
      it 'does not trigger webhook' do
        expect(WebhookJob).not_to receive(:perform_later)
        listener.conversation_typing_off(typing_event)
      end
    end

    context 'when webhook is configured' do
      it 'triggers webhook' do
        webhook = create(:webhook, inbox: inbox, account: account, subscriptions: ['conversation_typing_off'])

        payload = {
          event: 'conversation_typing_off',
          user: user.webhook_data,
          conversation: conversation.webhook_data,
          is_private: false
        }

        expect(WebhookJob).to receive(:perform_later).with(
          webhook.url, payload, :account_webhook,
          webhook_id: webhook.id, delivery_id: instance_of(String)
        ).once
        listener.conversation_typing_off(typing_event)
      end
    end
  end
end
