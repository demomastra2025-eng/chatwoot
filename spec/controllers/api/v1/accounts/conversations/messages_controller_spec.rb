require 'rails_helper'
require Rails.root.join('db/migrate/20261018120000_clear_removed_agent_bot_references')

RSpec.describe 'Conversation Messages API', type: :request do
  let!(:account) { create(:account) }

  describe 'POST /api/v1/accounts/{account.id}/conversations/<id>/messages' do
    let!(:inbox) { create(:inbox, account: account) }
    let!(:conversation) { create(:conversation, inbox: inbox, account: account) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id)

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with access to conversation' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: conversation.inbox, user: agent)
      end

      it 'returns a customer-safe error when the database query is canceled' do
        message_builder = instance_double(Messages::MessageBuilder)
        allow(Messages::MessageBuilder).to receive(:new).and_return(message_builder)
        allow(message_builder).to receive(:perform)
          .and_raise(ActiveRecord::QueryCanceled, 'PG::QueryCanceled: ERROR: canceling statement due to statement timeout')

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: { content: 'test-message', private: true },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['error']).to eq(I18n.t('errors.database.query_canceled', locale: account.locale))
        expect(response.parsed_body['error']).not_to include('PG::QueryCanceled')
      end

      it 'reopens a resolved conversation on manual UI public reply but keeps it resolved for api_access_token',
         :aggregate_failures do
        conversation.resolved!

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: { content: 'Automated script broadcast', private: false },
             headers: { api_access_token: agent.access_token.token },
             as: :json

        expect(response).to have_http_status(:success)
        expect(conversation.reload).to be_resolved

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: { content: 'Manual operator reply', private: false },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(conversation.reload).to be_open
      end

      it 'creates a new outgoing message' do
        params = { content: 'test-message', private: true }

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: params,
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(conversation.messages.count).to eq(1)
        expect(conversation.messages.first.content).to eq(params[:content])
      end

      it 'returns the first outgoing message and schedules one send when a reply POST is replayed' do
        path = api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id)
        headers = { 'Api-Access-Token' => agent.access_token.token, 'Idempotency-Key' => 'tg_reply:-123:456' }
        body = { content: 'Synthetic reply', private: false }

        expect do
          post path, params: body, headers: headers, as: :json
          expect(response).to have_http_status(:success)
          first_id = response.parsed_body.fetch('id')
          post path, params: body, headers: headers, as: :json
          expect(response).to have_http_status(:success)
          expect(response.parsed_body.fetch('id')).to eq(first_id)
        end.to have_enqueued_job(SendReplyJob).exactly(:once)

        expect(conversation.messages.outgoing.sole.content).to eq(body[:content])
      end

      context 'when delivery enqueue fails after commit' do
        self.use_transactional_tests = false

        let(:reply_path) { api_v1_account_conversation_messages_path(account_id: account.id, conversation_id: conversation.display_id) }
        let(:reply_headers) { { 'Api-Access-Token' => agent.access_token.token, 'Idempotency-Key' => 'tg_reply:-123:456' } }
        let(:reply_params) { { content: 'Synthetic reply', private: false } }

        def post_reply
          post reply_path, params: reply_params, headers: reply_headers, as: :json
        end

        def post_with_queue_failure(error_class)
          adapter = SendReplyJob.queue_adapter
          allow(adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
            raise error_class, 'queue unavailable' if job.is_a?(SendReplyJob)

            enqueue.call(job)
          end

          expect { post_reply }.not_to have_enqueued_job(SendReplyJob)
          expect(response).to have_http_status(:unprocessable_content)
          allow(adapter).to receive(:enqueue).and_call_original
          conversation.messages.outgoing.sole
        end

        def start_reply_request(backend_pids)
          path = reply_path
          body = reply_params
          headers = reply_headers
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |connection|
              backend_pids << Integer(connection.select_value('SELECT pg_backend_pid()'))
              session = ActionDispatch::Integration::Session.new(Rails.application)
              session.post(path, params: body, headers: headers, as: :json)
              [session.response.status, session.response.parsed_body.fetch('id')]
            end
          end
        end

        def wait_for_reply_locks(backend_pids)
          pids = Array.new(2) { backend_pids.pop }
          sql = <<~SQL.squish
            SELECT COUNT(*) FROM unnest(ARRAY[#{pids.join(',')}]) AS waiter(pid)
            WHERE cardinality(pg_blocking_pids(pid)) > 0
          SQL
          sleep 0.02 until ActiveRecord::Base.connection.select_value(sql).to_i == pids.size
        end

        it 'recovers the committed message once and replays its ID on further requests', :aggregate_failures do
          reply = post_with_queue_failure(RedisClient::CannotConnectError)
          expect(reply.additional_attributes['delivery_enqueue_pending']).to be(true)
          get reply_path, headers: reply_headers, as: :json
          expect(response.parsed_body.fetch('payload').sole.fetch('additional_attributes')).not_to have_key('delivery_enqueue_pending')

          expect { post_reply }.to have_enqueued_job(SendReplyJob).with(reply.id).exactly(:once)
          expect(response).to have_http_status(:ok)
          expect(response.parsed_body.fetch('id')).to eq(reply.id)
          expect(reply.reload.additional_attributes).not_to have_key('delivery_enqueue_pending')

          expect { post_reply }.not_to have_enqueued_job(SendReplyJob)
          expect(response).to have_http_status(:ok)
          expect(response.parsed_body.fetch('id')).to eq(reply.id)
          expect(conversation.messages.outgoing.sole.id).to eq(reply.id)
        end

        it 'keeps one job when two retries contend for the pending message' do
          # Active Job catches this adapter error and returns false from perform_later.
          reply = post_with_queue_failure(ActiveJob::EnqueueError)
          backend_pids = Queue.new
          workers = []

          expect do
            reply.with_lock do
              2.times { workers << start_reply_request(backend_pids) }
              Timeout.timeout(10) { wait_for_reply_locks(backend_pids) }
            end
            expect(Timeout.timeout(10) { workers.map(&:value) }).to eq([[200, reply.id], [200, reply.id]])
          end.to have_enqueued_job(SendReplyJob).with(reply.id).exactly(:once)

          expect(conversation.messages.outgoing.sole.id).to eq(reply.id)
        ensure
          workers&.each { |worker| worker.join(10) }
        end

        it 'does not enqueue a pending reply that the provider already accepted' do
          reply = post_with_queue_failure(RedisClient::CannotConnectError)
          reply.update!(source_id: 'accepted-by-provider')

          expect { post_reply }.not_to have_enqueued_job(SendReplyJob)
          expect(response).to have_http_status(:ok)
          expect(response.parsed_body.fetch('id')).to eq(reply.id)
          expect(reply.reload.additional_attributes).not_to have_key('delivery_enqueue_pending')
        end
      end

      it 'reuses the original public multipart message and its attachment when a reply is retried' do
        path = api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id)
        headers = { 'Api-Access-Token' => agent.access_token.token, 'Idempotency-Key' => 'tg_reply:-123:789' }

        ids = Array.new(2) do
          file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')
          post path, params: { content: 'Synthetic caption', private: 'false', attachments: [file] }, headers: headers
          expect(response).to have_http_status(:success)
          response.parsed_body.fetch('id')
        end

        reply = conversation.messages.outgoing.sole
        expect(ids).to eq([reply.id, reply.id])
        expect(reply).not_to be_private
        expect(reply.attachments.sole.file).to be_attached
        expect(SendReplyJob).to have_been_enqueued.with(reply.id).exactly(:once)
      end

      it 'scopes idempotent replies to the authenticated sender and the conversation' do
        other = create(:user, account: account, role: :administrator)
        other_conversation = create(:conversation, inbox: inbox, account: account)
        key = 'tg_reply:-123:987'

        ids = [[conversation, agent], [conversation, other], [other_conversation, agent]].map do |target, sender|
          post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: target.display_id),
               params: { content: 'Synthetic reply' },
               headers: { 'Api-Access-Token' => sender.access_token.token, 'Idempotency-Key' => key }, as: :json
          expect(response).to have_http_status(:success)
          response.parsed_body.fetch('id')
        end

        expect(ids.uniq.length).to eq(3)
      end

      it 'rejects invalid idempotent requests before creating a message' do
        path = api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id)
        headers = { 'Api-Access-Token' => agent.access_token.token, 'Idempotency-Key' => 'key with whitespace' }

        post path, params: { content: 'Synthetic reply' }, headers: headers, as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(conversation.messages).to be_empty
      end

      it 'does not create the message' do
        params = { content: "#{'h' * 150 * 1000}a", private: true }

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: params,
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)

        json_response = response.parsed_body

        expect(json_response['error']).to include(
          I18n.t('errors.messages.too_long', count: 150_000, locale: account.locale)
        )
      end

      it 'rejects official WhatsApp free text outside the reply window without creating a failed message' do
        whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
        whatsapp_inbox = whatsapp_channel.inbox
        whatsapp_conversation = create(:conversation, inbox: whatsapp_inbox, account: account)
        create(
          :message,
          account: account,
          inbox: whatsapp_inbox,
          conversation: whatsapp_conversation,
          message_type: 'incoming',
          created_at: 25.hours.ago
        )
        create(:inbox_member, inbox: whatsapp_inbox, user: agent)

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: whatsapp_conversation.display_id),
             params: { content: 'plain text outside window' },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['error']).to include('approved channel_template')
        expect(whatsapp_conversation.messages.outgoing).to be_empty
      end

      it 'ignores a sender_type param and keeps the sending user as the sender' do
        time_stamp = Time.now.utc.to_s
        params = { content: 'test-message', external_created_at: time_stamp, sender_type: 'AgentBot', sender_id: agent.id + 1000 }

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: params,
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        response_data = response.parsed_body
        expect(response_data['content_attributes']['external_created_at']).to eq time_stamp
        expect(conversation.messages.count).to eq(1)
        expect(conversation.messages.last.sender).to eq(agent)
        expect(conversation.messages.last.content_type).to eq('text')
      end

      it 'rejects an employee attachment when the account is already over its storage limit' do
        account.update!(limits: { storage_bytes: 1 })
        file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

        expect do
          post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
               params: { content: 'test-message', attachments: [file] },
               headers: agent.create_new_auth_token
        end.not_to change(Message, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['error']).to include(AccountLimits::StorageUsageService::LIMIT_EXCEEDED_MESSAGE)
      end

      it 'accepts an employee attachment while the account is within its storage limit' do
        account.update!(limits: { storage_bytes: 10.megabytes })
        file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

        post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
             params: { content: 'test-message', attachments: [file] },
             headers: agent.create_new_auth_token

        expect(response).to have_http_status(:success)
        expect(conversation.messages.last.attachments.first.file.present?).to be(true)
        expect(conversation.messages.last.attachments.first.file_type).to eq('image')
      end

      context 'when api inbox' do
        let(:api_channel) { create(:channel_api, account: account) }
        let(:api_inbox) { create(:inbox, channel: api_channel, account: account) }
        let(:conversation) { create(:conversation, inbox: api_inbox, account: account) }

        it 'reopens the conversation with new incoming message' do
          create(:message, conversation: conversation, account: account)
          conversation.resolved!

          params = { content: 'test-message', private: false, message_type: 'incoming' }

          post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
               params: params,
               headers: agent.create_new_auth_token,
               as: :json

          expect(response).to have_http_status(:success)
          expect(conversation.reload.status).to eq('open')
          expect(Conversations::ActivityMessageJob)
            .to(have_been_enqueued.at_least(:once)
              .with(conversation, { account_id: conversation.account_id, inbox_id: conversation.inbox_id, message_type: :activity,
                                    content: 'System reopened the conversation due to a new incoming message.' }))
        end

        it 'accepts an incoming message with an attachment while the account is over its storage limit' do
          account.update!(limits: { storage_bytes: 1 })
          file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

          expect do
            post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
                 params: { content: 'test-message', message_type: 'incoming', attachments: [file] },
                 headers: agent.create_new_auth_token
          end.to change(Message, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(conversation.messages.last.attachments.first.file).to be_attached
        end

        it 'still rejects an outgoing employee attachment over the storage limit in an api inbox' do
          account.update!(limits: { storage_bytes: 1 })
          file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

          expect do
            post api_v1_account_conversation_messages_url(account_id: account.id, conversation_id: conversation.display_id),
                 params: { content: 'test-message', attachments: [file] },
                 headers: agent.create_new_auth_token
          end.not_to change(Message, :count)

          expect(response).to have_http_status(:unprocessable_content)
        end
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/conversations/:id/messages' do
    let(:conversation) { create(:conversation, account: account) }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with access to conversation' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: conversation.inbox, user: agent)
      end

      it 'shows the conversation' do
        get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        expect(JSON.parse(response.body, symbolize_names: true)[:meta][:contact][:id]).to eq(conversation.contact_id)
      end

      it 'renders a message that an agent bot used to send once the leftover sender is cleared' do
        former_bot_message = create(:message, account: account, conversation: conversation, message_type: :outgoing, content: 'From the old bot')
        # The class of the removed feature is gone: this row could not be loaded as a message sender before the cleanup.
        former_bot_message.update_columns(sender_type: 'AgentBot', sender_id: 7) # rubocop:disable Rails/SkipsModelValidations
        ActiveRecord::Migration.suppress_messages { ClearRemovedAgentBotReferences.new.up }

        get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        entry = response.parsed_body['payload'].find { |message| message['id'] == former_bot_message.id }
        expect(entry['content']).to eq('From the old bot')
        expect(entry['sender']).to be_nil
      end

      it 'hides Captain tool lines but keeps the handoff activity for agents and admins' do
        administrator = create(:user, account: account, role: :administrator)
        regular = create(:message, account: account, conversation: conversation, content: 'Hello')
        tool_lines = %w[completed failed].map do |outcome|
          create(
            :message,
            message_type: :activity,
            account: account,
            conversation: conversation,
            content: "AI Agent tool search_scheduling_services #{outcome}",
            source_id: "captain-tool:#{outcome}",
            content_attributes: { data: { type: 'captain_tool_event', event: outcome, tool_name: 'search_scheduling_services' } }
          )
        end
        handoff = create(
          :message,
          message_type: :activity,
          account: account,
          conversation: conversation,
          content: I18n.t('conversations.activity.captain.open', user_name: 'AI Agent')
        )

        [agent, administrator].each do |staff|
          get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
              headers: staff.create_new_auth_token,
              as: :json

          expect(response).to have_http_status(:success)
          ids = response.parsed_body['payload'].pluck('id')
          expect(ids).to include(regular.id, handoff.id)
          expect(ids).not_to include(*tool_lines.map(&:id))
        end
      end

      it 'uses the first genuine unread message for the initial cursor' do
        conversation.update!(agent_last_seen_at: 1.day.ago)
        imported_message = create(
          :message,
          account: account,
          conversation: conversation,
          content_attributes: { imported_history: true },
          created_at: 10.minutes.ago
        )
        live_message = create(:message, account: account, conversation: conversation, created_at: 5.minutes.ago)

        get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body.dig('meta', 'first_unread_message_id')).to eq(live_message.id)
        expect(response.parsed_body.dig('meta', 'first_unread_message_id')).not_to eq(imported_message.id)
      end

      it 'serializes updated_at matching push_event_data so history pages can be ordered against realtime edits' do
        edited_message = create(
          :message,
          account: account,
          conversation: conversation,
          content: 'Edited body',
          content_attributes: { edited: true }
        )
        edited_message.update!(updated_at: edited_message.created_at + 0.45.seconds)

        get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
            headers: agent.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response).to conform_schema(200)
        entry = response.parsed_body['payload'].find { |item| item['id'] == edited_message.id }
        expect(entry['updated_at']).to eq(edited_message.reload.push_event_data[:updated_at].as_json)
      end
    end
  end

  describe 'DELETE /api/v1/accounts/{account.id}/conversations/:conversation_id/messages/:id' do
    let(:message) { create(:message, account: account, content_attributes: { bcc_emails: ['hello@one-link.kz'] }) }
    let(:conversation) { message.conversation }

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        delete "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{message.id}"
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with access to conversation' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: conversation.inbox, user: agent)
      end

      it 'deletes the message' do
        delete "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{message.id}",
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect(message.reload.content).to eq 'This message was deleted'
        expect(message.reload.deleted).to be true
        expect(message.reload.content_attributes['bcc_emails']).to be_nil
      end

      it 'deletes interactive messages' do
        interactive_message = create(
          :message, message_type: :outgoing, content: 'test', content_type: 'input_select',
                    content_attributes: { 'items' => [{ 'title' => 'test', 'value' => 'test' }] },
                    conversation: conversation
        )

        delete "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{interactive_message.id}",
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect(interactive_message.reload.deleted).to be true
      end

      it 'deletes telegram personal outgoing messages through provider flow' do
        telegram_channel = create(:channel_telegram_personal, account: account)
        telegram_inbox = telegram_channel.inbox
        telegram_conversation = create(:conversation, account: account, inbox: telegram_inbox)
        telegram_message = create(
          :message,
          account: account,
          inbox: telegram_inbox,
          conversation: telegram_conversation,
          message_type: :outgoing,
          source_id: '555',
          content: 'native telegram message'
        )
        create(:inbox_member, inbox: telegram_inbox, user: agent)

        allow_any_instance_of(Channel::TelegramPersonal).to receive(:delete_message).and_return(true)

        delete "/api/v1/accounts/#{account.id}/conversations/#{telegram_conversation.display_id}/messages/#{telegram_message.id}",
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:success)
        expect(telegram_message.reload.deleted).to be true
      end

      it 'returns unprocessable when telegram personal provider delete fails' do
        telegram_channel = create(:channel_telegram_personal, account: account)
        telegram_inbox = telegram_channel.inbox
        telegram_conversation = create(:conversation, account: account, inbox: telegram_inbox)
        telegram_message = create(
          :message,
          account: account,
          inbox: telegram_inbox,
          conversation: telegram_conversation,
          message_type: :outgoing,
          source_id: '556',
          content: 'provider error message'
        )
        create(:inbox_member, inbox: telegram_inbox, user: agent)

        allow_any_instance_of(Channel::TelegramPersonal)
          .to receive(:delete_message)
          .and_raise(TelegramPersonal::GatewayClient::GatewayError.new('telegram delete failed'))

        delete "/api/v1/accounts/#{account.id}/conversations/#{telegram_conversation.display_id}/messages/#{telegram_message.id}",
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['error']).to eq('telegram delete failed')
        expect(telegram_message.reload.deleted).to be_nil
      end
    end

    context 'when the message id is invalid' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: conversation.inbox, user: agent)
      end

      it 'returns not found error' do
        delete "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/99999",
               headers: agent.create_new_auth_token,
               as: :json

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe 'PATCH /api/v1/accounts/{account.id}/conversations/:conversation_id/messages/:id' do
    let(:agent) { create(:user, account: account, role: :agent) }

    it 'updates telegram personal outgoing message content' do
      telegram_channel = create(:channel_telegram_personal, account: account)
      telegram_inbox = telegram_channel.inbox
      telegram_conversation = create(:conversation, account: account, inbox: telegram_inbox)
      telegram_message = create(
        :message,
        account: account,
        inbox: telegram_inbox,
        conversation: telegram_conversation,
        message_type: :outgoing,
        source_id: '777',
        content: 'old text'
      )
      create(:inbox_member, inbox: telegram_inbox, user: agent)

      allow_any_instance_of(Channel::TelegramPersonal).to receive(:update_message).and_return(true)

      patch "/api/v1/accounts/#{account.id}/conversations/#{telegram_conversation.display_id}/messages/#{telegram_message.id}",
            params: { content: 'updated telegram text' },
            headers: agent.create_new_auth_token,
            as: :json

      expect(response).to have_http_status(:success)
      expect(telegram_message.reload.content).to eq('updated telegram text')
      expect(telegram_message.content_attributes['edited']).to be true
    end

    it 'returns unprocessable when telegram personal conversation has no contact inbox source id' do
      telegram_channel = create(:channel_telegram_personal, account: account)
      telegram_inbox = telegram_channel.inbox
      telegram_conversation = create(
        :conversation,
        account: account,
        inbox: telegram_inbox,
        contact_inbox: nil,
        additional_attributes: {}
      )
      telegram_message = create(
        :message,
        account: account,
        inbox: telegram_inbox,
        conversation: telegram_conversation,
        message_type: :outgoing,
        source_id: '778',
        content: 'old text'
      )
      # This endpoint must handle legacy rows that predate the required association.
      telegram_conversation.update_column(:contact_inbox_id, nil) # rubocop:disable Rails/SkipsModelValidations
      create(:inbox_member, inbox: telegram_inbox, user: agent)

      patch "/api/v1/accounts/#{account.id}/conversations/#{telegram_conversation.display_id}/messages/#{telegram_message.id}",
            params: { content: 'updated telegram text' },
            headers: agent.create_new_auth_token,
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to eq(
        'Telegram Personal conversation is missing contact inbox source_id'
      )
      expect(telegram_message.reload.content).to eq('old text')
      expect(telegram_message.content_attributes['edited']).to be_nil
    end

    it 'returns unprocessable when telegram personal provider edit fails' do
      telegram_channel = create(:channel_telegram_personal, account: account)
      telegram_inbox = telegram_channel.inbox
      telegram_conversation = create(:conversation, account: account, inbox: telegram_inbox)
      telegram_message = create(
        :message,
        account: account,
        inbox: telegram_inbox,
        conversation: telegram_conversation,
        message_type: :outgoing,
        source_id: '779',
        content: 'old text'
      )
      create(:inbox_member, inbox: telegram_inbox, user: agent)

      allow_any_instance_of(Channel::TelegramPersonal)
        .to receive(:update_message)
        .and_raise(TelegramPersonal::GatewayClient::GatewayError.new('telegram edit failed'))

      patch "/api/v1/accounts/#{account.id}/conversations/#{telegram_conversation.display_id}/messages/#{telegram_message.id}",
            params: { content: 'updated telegram text' },
            headers: agent.create_new_auth_token,
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to eq('telegram edit failed')
      expect(telegram_message.reload.content).to eq('old text')
      expect(telegram_message.content_attributes['edited']).to be_nil
    end
  end

  describe 'POST /api/v1/accounts/{account.id}/conversations/:conversation_id/messages/:id/retry' do
    let(:message) do
      create(
        :message,
        account: account,
        status: :failed,
        content_attributes: { external_error: 'error', template_params: { name: 'approved_template' } }
      )
    end

    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/conversations/#{message.conversation.display_id}/messages/#{message.id}/retry"
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user with access to conversation' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: message.conversation.inbox, user: agent)
      end

      it 'retries the message' do
        post "/api/v1/accounts/#{account.id}/conversations/#{message.conversation.display_id}/messages/#{message.id}/retry",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(message.reload.status).to eq('sent')
        expect(message.reload.content_attributes['external_error']).to be_nil
        expect(message.reload.content_attributes['template_params']).to eq('name' => 'approved_template')
      end

      context 'when the Telegram Personal gateway rejected two audio files' do
        let(:channel) { create(:channel_telegram_personal, account: account) }
        let(:conversation) { create(:conversation, account: account, inbox: channel.inbox) }
        let(:message) do
          create(:message, conversation: conversation, message_type: :outgoing, status: :failed, content: nil,
                           content_attributes: { external_error: 'voice_note: bool_type' })
        end

        it 'resends the same attachments as regular audio and clears the previous error', :aggregate_failures do
          %w[first.mp3 second.mp3].each do |filename|
            attachment = message.attachments.build(account: account, file_type: :audio)
            Rails.public_path.join('audio/widget/ding.mp3').open do |audio|
              attachment.file.attach(io: audio, filename: filename, content_type: 'audio/mpeg')
              attachment.save!
            end
          end
          gateway_url = 'https://telegram-personal-gateway.test'
          gateway_response = instance_double(HTTParty::Response, success?: true, parsed_response: { message_id: '123', message_ids: %w[123 124] })
          expect(HTTParty).to receive(:post) do |url, options|
            expect(url).to eq("#{gateway_url}/internal/channels/#{channel.id}/messages")
            attachments = JSON.parse(options[:body]).fetch('attachments')
            expect(attachments.map { |attachment| attachment.values_at('filename', 'voice_note') })
              .to contain_exactly(['first.mp3', false], ['second.mp3', false])
          end.and_return(gateway_response)

          with_modified_env('TELEGRAM_PERSONAL_GATEWAY_URL' => gateway_url, 'TELEGRAM_PERSONAL_GATEWAY_TOKEN' => 'test-gateway-token') do
            perform_enqueued_jobs(only: SendReplyJob) do
              post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{message.id}/retry",
                   headers: agent.create_new_auth_token, as: :json
            end
          end

          expect(response).to have_http_status(:success)
          expect(message.reload).to have_attributes(status: 'sent', source_id: '123', external_error: nil)
          expect(message.content_attributes).not_to have_key('external_error')
        end
      end

      it 'rejects a retry of a stale automatic appointment confirmation before enqueueing' do
        conversation = message.conversation
        appointment = create(:scheduling_appointment, account: account, starts_at: 1.hour.ago, ends_at: 30.minutes.ago)
        rule = build(:automation_rule, account: account, event_name: 'appointment_created')
        rule.save!(validate: false)
        touch = create(:reminder, account: account, remindable: appointment, body: 'Подтверждение записи')
        touch.mark_automation_provenance!(rule)
        message.update!(message_type: :outgoing, additional_attributes: { 'touch_id' => touch.id })
        touch.mark_delivery_materialized!(message.id)
        expect(SendReplyJob).not_to receive(:perform_later).with(message.id)

        post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{message.id}/retry",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(message.reload).to have_attributes(status: 'failed', external_error: Reminders::StaleAppointmentNoticePolicy::STARTED_REASON)
      end

      context 'when a failed WhatsApp message already has a provider id' do
        let(:whatsapp_channel) { create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false) }
        let(:conversation) { create(:conversation, account: account, inbox: whatsapp_channel.inbox) }
        let(:message) do
          create(
            :message,
            account: account,
            inbox: whatsapp_channel.inbox,
            conversation: conversation,
            message_type: :outgoing,
            status: :failed,
            source_id: 'wamid.provider-accepted',
            content_attributes: {
              external_error: '131042: Business eligibility payment issue',
              whatsapp_delivery: { status: 'failed', timestamp: '1791043034' }
            }
          )
        end

        it 'keeps the provider failure and does not enqueue an impossible resend' do
          message_id = message.id
          expect(SendReplyJob).not_to receive(:perform_later).with(message_id)

          post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{message_id}/retry",
               headers: agent.create_new_auth_token,
               as: :json

          expect(response).to have_http_status(:unprocessable_content)
          expect(message.reload).to have_attributes(status: 'failed', source_id: 'wamid.provider-accepted')
          expect(message.content_attributes).to include('external_error' => '131042: Business eligibility payment issue')
          expect(message.content_attributes.dig('whatsapp_delivery', 'status')).to eq('failed')
        end
      end
    end

    context 'when the message id is invalid' do
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        create(:inbox_member, inbox: message.conversation.inbox, user: agent)
      end

      it 'returns not found error' do
        post "/api/v1/accounts/#{account.id}/conversations/#{message.conversation.display_id}/messages/99999/retry",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
      end
    end
  end

  describe 'PATCH /api/v1/accounts/{account.id}/conversations/:conversation_id/messages/:id' do
    let(:api_channel) { create(:channel_api, account: account) }
    let(:api_inbox) { create(:inbox, channel: api_channel, account: account) }
    let(:agent) { create(:user, account: account, role: :agent) }
    let!(:conversation) { create(:conversation, inbox: api_inbox, account: account) }
    let!(:message) { create(:message, conversation: conversation, account: account, status: :sent) }

    context 'when unauthenticated' do
      it 'returns unauthorized' do
        patch api_v1_account_conversation_message_url(account_id: account.id, conversation_id: conversation.display_id, id: message.id)
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when authenticated agent' do
      context 'when agent has non-API inbox' do
        let(:inbox) { create(:inbox, account: account) }
        let(:agent) { create(:user, account: account, role: :agent) }
        let!(:conversation) { create(:conversation, inbox: inbox, account: account) }

        before { create(:inbox_member, inbox: inbox, user: agent) }

        it 'returns forbidden' do
          patch api_v1_account_conversation_message_url(
            account_id: account.id,
            conversation_id: conversation.display_id,
            id: message.id
          ), params: { status: 'failed', external_error: 'err' }, headers: agent.create_new_auth_token, as: :json
          expect(response).to have_http_status(:forbidden)
        end
      end

      context 'when agent has API inbox' do
        before { create(:inbox_member, inbox: api_inbox, user: agent) }

        it 'uses StatusUpdateService to perform status update' do
          service = instance_double(Messages::StatusUpdateService)
          expect(Messages::StatusUpdateService).to receive(:new)
            .with(message, 'failed', 'err123')
            .and_return(service)
          expect(service).to receive(:perform)
          patch api_v1_account_conversation_message_url(
            account_id: account.id,
            conversation_id: conversation.display_id,
            id: message.id
          ), params: { status: 'failed', external_error: 'err123' }, headers: agent.create_new_auth_token, as: :json
        end

        it 'updates status to failed with external_error' do
          patch api_v1_account_conversation_message_url(
            account_id: account.id,
            conversation_id: conversation.display_id,
            id: message.id
          ), params: { status: 'failed', external_error: 'err123' }, headers: agent.create_new_auth_token, as: :json

          expect(response).to have_http_status(:success)
          expect(message.reload.status).to eq('failed')
          expect(message.reload.external_error).to eq('err123')
        end
      end

      context 'when agent edits a WhatsApp Web message' do
        around do |example|
          with_modified_env(
            'EVOLUTION_API_URL' => 'https://evolution.example.com',
            'EVOLUTION_API_KEY' => 'test-api-key',
            'FRONTEND_URL' => 'https://app.example.com'
          ) do
            example.run
          end
        end

        let(:channel) { create(:channel_whatsapp_web, account: account) }
        let(:inbox) { create(:inbox, channel: channel, account: account) }
        let!(:conversation) { create(:conversation, inbox: inbox, account: account) }
        let!(:message) do
          create(
            :message,
            conversation: conversation,
            inbox: inbox,
            account: account,
            message_type: :outgoing,
            content: 'Original text',
            source_id: 'wa-msg-1'
          )
        end

        before { create(:inbox_member, inbox: inbox, user: agent) }

        it 'updates the local message content and marks it edited' do
          provider_response = { 'status' => 'SUCCESS' }
          allow_any_instance_of(WhatsappWeb::Providers::EvolutionService)
            .to receive(:request)
            .with(
              :post,
              "/chat/updateMessage/#{channel.instance_name}",
              body: {
                number: "#{conversation.contact_inbox.source_id}@s.whatsapp.net",
                text: 'Edited from onelink',
                key: {
                  id: 'wa-msg-1',
                  fromMe: true,
                  remoteJid: "#{conversation.contact_inbox.source_id}@s.whatsapp.net"
                }
              }
            ).and_return(provider_response)

          patch api_v1_account_conversation_message_url(
            account_id: account.id,
            conversation_id: conversation.display_id,
            id: message.id
          ), params: { content: 'Edited from onelink' }, headers: agent.create_new_auth_token, as: :json

          expect(response).to have_http_status(:success)
          expect(message.reload.content).to eq('Edited from onelink')
          expect(message.content_attributes['edited']).to eq(true)
          expect(response.parsed_body['updated_at']).to eq(message.push_event_data[:updated_at].as_json)
        end
      end
    end
  end
end
