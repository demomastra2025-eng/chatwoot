# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Communication Threads API', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:headers) { agent.create_new_auth_token }

  def create_shared_unread_message(conversation, created_at: 5.minutes.ago)
    message = create(
      :message,
      account: conversation.account,
      conversation: conversation,
      inbox: conversation.inbox,
      message_type: :incoming,
      skip_runtime_events: true,
      created_at: created_at
    )
    conversation.update!(agent_last_seen_at: 1.hour.ago)
    conversation.reload.refresh_communication_thread!
    message
  end

  before do
    account.enable_features!('communication_threads')
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads' do
    def create_unread_thread_conversation(assignee: nil)
      conversation = create(
        :conversation,
        account: account,
        assignee: assignee,
        agent_last_seen_at: 1.day.ago
      )
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        created_at: 1.minute.ago
      )
      conversation.reload.refresh_communication_thread!
      conversation
    end

    it 'returns unauthorized without auth' do
      get "/api/v1/accounts/#{account.id}/communication_threads", as: :json

      expect(response).to have_http_status(:unauthorized)
    end

    it 'returns forbidden when the account feature flag is disabled' do
      account.disable_features!('communication_threads')

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body['error']).to eq('Communication threads feature is disabled')
    end

    it 'returns one thread for same-contact conversations across accessible inboxes' do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(:conversation, account: account, contact: contact, inbox: second_inbox, contact_inbox: second_contact_inbox)
      outgoing_message = create(
        :message,
        account: account,
        conversation: first_conversation,
        message_type: :outgoing,
        created_at: Time.zone.parse('2026-01-01 09:00:00 UTC')
      )
      message = create(
        :message,
        account: account,
        conversation: second_conversation,
        content: 'Latest from another channel',
        created_at: Time.zone.parse('2026-01-01 10:00:00 UTC')
      )
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body[:data][:meta][:all_count]).to eq(1)
      thread_payload = body[:data][:payload].first
      expect(thread_payload[:id]).to eq(first_conversation.reload.communication_thread.display_id)
      expect(thread_payload[:messages].first[:id]).to eq(message.id)
      expect(thread_payload[:last_incoming_message_at]).to eq(message.created_at.to_i)
      expect(thread_payload[:last_outgoing_message_at]).to eq(outgoing_message.created_at.to_i)
      expect(thread_payload[:channels].pluck(:conversation_id)).to contain_exactly(first_conversation.display_id, second_conversation.display_id)
    end

    it 'returns scheduling appointment status accents for thread-linked appointments' do
      account.enable_features!('scheduling')
      contact = create(:contact, :with_email, account: account)
      conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread || conversation.refresh_communication_thread!
      create(:scheduling_appointment, account: account, contact: contact, conversation: conversation, status: 'confirmed')
      create(:scheduling_appointment, account: account, contact: contact, status: 'completed')

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).find do |payload|
        payload[:id] == thread.display_id
      end
      expect(thread_payload[:scheduling_appointment_statuses]).to eq(
        [
          { status: 'confirmed', count: 1 },
          { status: 'completed', count: 1 }
        ]
      )
    end

    it 'exposes the latest Meta ads referral for communication-thread CRM context' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread || conversation.refresh_communication_thread!
      create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        created_at: 10.minutes.ago
      )
      create(
        :meta_ad_referral,
        account: account,
        inbox: conversation.inbox,
        contact: conversation.contact,
        conversation: conversation,
        communication_thread: thread,
        provider: 'whatsapp',
        provider_message_id: 'older-referral',
        ad_id: 'old-ad',
        headline: 'Old ad',
        received_at: 2.hours.ago
      )
      create(
        :meta_ad_referral,
        account: account,
        inbox: conversation.inbox,
        contact: conversation.contact,
        conversation: conversation,
        communication_thread: thread,
        provider: 'whatsapp',
        provider_message_id: 'newer-referral',
        ad_id: 'new-ad',
        headline: 'Newest Meta ad',
        received_at: 1.hour.ago
      )

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).find do |payload|
        payload[:id] == thread.display_id
      end
      expect(thread_payload.dig(:meta, :meta_ad_referral)).to include(
        provider: 'whatsapp',
        ad_id: 'new-ad',
        headline: 'Newest Meta ad',
        communication_thread_id: thread.display_id
      )
    end

    it 'does not expose inaccessible channel links inside an accessible thread' do
      contact = create(:contact, :with_email, account: account)
      accessible_conversation = create(:conversation, account: account, contact: contact)
      inaccessible_conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first
      expect(thread_payload[:channels].pluck(:conversation_id)).to eq([accessible_conversation.display_id])
      expect(thread_payload[:channels].pluck(:conversation_id)).not_to include(inaccessible_conversation.display_id)
    end

    it 'does not expose Meta ads referral metadata from inaccessible channel links' do
      contact = create(:contact, :with_email, account: account)
      accessible_conversation = create(:conversation, account: account, contact: contact)
      inaccessible_conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all
      thread = accessible_conversation.reload.communication_thread
      contact.update!(
        additional_attributes: {
          segment: 'vip',
          last_meta_ad_referral: { ad_id: 'hidden-ad', headline: 'Hidden ad' }
        }
      )

      create(
        :meta_ad_referral,
        account: account,
        inbox: accessible_conversation.inbox,
        contact: contact,
        conversation: accessible_conversation,
        communication_thread: thread,
        provider: 'whatsapp',
        provider_message_id: 'visible-referral',
        ad_id: 'visible-ad',
        headline: 'Visible ad',
        received_at: 2.hours.ago
      )
      create(
        :meta_ad_referral,
        account: account,
        inbox: inaccessible_conversation.inbox,
        contact: contact,
        conversation: inaccessible_conversation,
        communication_thread: thread,
        provider: 'whatsapp',
        provider_message_id: 'hidden-referral',
        ad_id: 'hidden-ad',
        headline: 'Hidden ad',
        received_at: 1.hour.ago
      )

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first
      expect(thread_payload.dig(:meta, :meta_ad_referral)).to include(
        ad_id: 'visible-ad',
        headline: 'Visible ad'
      )
      expect(thread_payload.dig(:meta, :meta_ad_referral)).not_to include(
        ad_id: 'hidden-ad',
        headline: 'Hidden ad'
      )
      expect(thread_payload.dig(:meta, :sender, :additional_attributes)).to include(segment: 'vip')
      expect(thread_payload.dig(:meta, :sender, :additional_attributes)).not_to have_key(:last_meta_ad_referral)
    end

    it 'does not sort accessible threads by messages from inaccessible channel links' do
      base_time = Time.zone.now
      hidden_contact = create(:contact, :with_email, account: account)
      accessible_conversation = create(:conversation, account: account, contact: hidden_contact, created_at: base_time - 5.days)
      inaccessible_conversation = create(:conversation, account: account, contact: hidden_contact, created_at: base_time - 5.days)
      visible_conversation = create(:conversation, account: account, created_at: base_time - 5.days)

      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      create(:inbox_member, user: agent, inbox: visible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all
      accessible_message = create(
        :message,
        account: account,
        conversation: accessible_conversation,
        message_type: :incoming,
        created_at: base_time - 2.days
      )
      create(:message, account: account, conversation: inaccessible_conversation, message_type: :incoming, created_at: base_time)
      create(:message, account: account, conversation: visible_conversation, message_type: :incoming, created_at: base_time - 1.hour)

      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id).first(2)).to eq(
        [
          visible_conversation.reload.communication_thread.display_id,
          accessible_conversation.reload.communication_thread.display_id
        ]
      )
      expect(payload.second.dig(:last_non_activity_message, :id)).to eq(accessible_message.id)
    end

    it 'reuses the latest public message when it is already non-activity' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      message = create(:message, account: account, conversation: conversation, message_type: :incoming)
      message_preload_queries = []

      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        sql = payload[:sql].to_s
        message_preload_queries << sql if sql.include?('DISTINCT ON (messages.conversation_id)')
      end
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
      end

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first
      expect(thread_payload.dig(:messages, 0, :id)).to eq(message.id)
      expect(thread_payload.dig(:last_non_activity_message, :id)).to eq(message.id)
      expect(message_preload_queries.size).to eq(1)
    end

    it 'loads an older non-activity message when the latest public message is activity' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      non_activity_message = create(:message, account: account, conversation: conversation, message_type: :incoming)
      activity_message = create(:message, account: account, conversation: conversation, message_type: :activity)
      message_preload_queries = []

      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        sql = payload[:sql].to_s
        message_preload_queries << sql if sql.include?('DISTINCT ON (messages.conversation_id)')
      end
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
      end

      expect(response).to have_http_status(:success)
      thread_payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first
      expect(thread_payload.dig(:messages, 0, :id)).to eq(activity_message.id)
      expect(thread_payload.dig(:last_non_activity_message, :id)).to eq(non_activity_message.id)
      expect(message_preload_queries.size).to eq(2)
    end

    it 'filters threads by child conversation labels' do
      matching_conversation = create(:conversation, account: account)
      other_conversation = create(:conversation, account: account)
      matching_conversation.update_labels('vip')
      create(:inbox_member, user: agent, inbox: matching_conversation.inbox)
      create(:inbox_member, user: agent, inbox: other_conversation.inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { labels: ['vip'] },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id)).to eq([matching_conversation.reload.communication_thread.display_id])
    end

    it 'lists a person whose contact carries the label while the conversations do not, with matching counts' do
      wife = create(:contact, account: account)
      wife.update_labels('Семья')
      telegram = create(:conversation, account: account, contact: wife, status: :open)
      whatsapp = create(:conversation, account: account, inbox: telegram.inbox, contact: wife, status: :pending)
      stranger = create(:conversation, account: account, inbox: telegram.inbox)
      create(:inbox_member, user: agent, inbox: telegram.inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { labels: ['Семья'], status: 'all' },
          headers: headers,
          as: :json
      list_body = JSON.parse(response.body, symbolize_names: true)
      get "/api/v1/accounts/#{account.id}/communication_threads/meta",
          params: { labels: ['Семья'], status: 'all' },
          headers: headers,
          as: :json
      meta_body = JSON.parse(response.body, symbolize_names: true)

      wife_thread = telegram.reload.communication_thread
      expect(whatsapp.reload.communication_thread).to eq(wife_thread)
      expect(telegram.label_list).to be_empty
      expect(stranger.reload.communication_thread).not_to eq(wife_thread)
      expect(list_body.dig(:data, :payload).pluck(:id)).to eq([wife_thread.display_id])
      expect(list_body.dig(:data, :payload).first[:labels]).to eq(['Семья'])
      expect(list_body.dig(:data, :meta)).to include(all_count: 1)
      expect(meta_body.dig(:meta, :all_count)).to eq(1)
    end

    it 'filters threads by child conversations with any label' do
      matching_conversation = create(:conversation, account: account)
      other_conversation = create(:conversation, account: account)
      matching_conversation.update_labels('vip')
      create(:inbox_member, user: agent, inbox: matching_conversation.inbox)
      create(:inbox_member, user: agent, inbox: other_conversation.inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { labels_scope: 'any' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id)).to eq([matching_conversation.reload.communication_thread.display_id])
    end

    it 'filters threads by any team assignment' do
      team = create(:team, account: account)
      matching_conversation = create(:conversation, account: account, team: team)
      other_conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: matching_conversation.inbox)
      create(:inbox_member, user: agent, inbox: other_conversation.inbox)
      matching_conversation.reload.refresh_communication_thread!
      other_conversation.reload.refresh_communication_thread!

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { team_scope: 'any' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id)).to eq([matching_conversation.reload.communication_thread.display_id])
    end

    it 'filters threads by CRM deal pipeline and stage context' do
      pipeline = create(:crm_pipeline, account: account)
      stage = create(:crm_stage, account: account, pipeline: pipeline)
      other_stage = create(:crm_stage, account: account, pipeline: pipeline)
      deal_contact = create(:contact, account: account)
      contact_conversation = create(:conversation, account: account, contact: deal_contact)
      direct_thread_conversation = create(:conversation, account: account)
      other_stage_conversation = create(:conversation, account: account)
      [contact_conversation, direct_thread_conversation, other_stage_conversation].each do |conversation|
        create(:inbox_member, user: agent, inbox: conversation.inbox)
        create_shared_unread_message(conversation)
      end

      contact_deal = create(:crm_deal, account: account, pipeline: pipeline, stage: stage)
      create(:crm_deal_contact, account: account, deal: contact_deal, contact: deal_contact)
      create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: stage,
        originating_communication_thread: direct_thread_conversation.reload.communication_thread
      )
      create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: other_stage,
        originating_communication_thread: other_stage_conversation.reload.communication_thread
      )

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'open', assignee_type: 'all', crm_pipeline_id: pipeline.id, crm_stage_id: stage.id },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      payload = body.dig(:data, :payload)
      expect(payload.pluck(:id)).to contain_exactly(
        contact_conversation.reload.communication_thread.display_id,
        direct_thread_conversation.reload.communication_thread.display_id
      )
      expect(body.dig(:data, :meta, :unread_counts, :pipelines)).to eq({})
      expect(body.dig(:data, :meta, :unread_counts, :stages)).to eq({})
    end

    it 'returns CRM deal stage accents for thread and contact deals' do
      account.enable_features!('crm_deals')
      contact = create(:contact, account: account)
      conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      pipeline = create(:crm_pipeline, account: account)
      first_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'New', color: '#22C55E', position: 1)
      second_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'Qualified', color: '#3B82F6', position: 2)
      create(:crm_deal, account: account, pipeline: pipeline, stage: first_stage, originating_communication_thread: thread)
      contact_deal = create(:crm_deal, account: account, pipeline: pipeline, stage: second_stage)
      create(:crm_deal_contact, account: account, deal: contact_deal, contact: contact)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      stages = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first[:crm_deal_stages]
      expect(stages.pluck(:id)).to eq([first_stage.id, second_stage.id])
      expect(stages.pluck(:color)).to eq(%w[#22C55E #3B82F6])
      expect(stages.pluck(:pipeline_name)).to eq([pipeline.name, pipeline.name])
    end

    it 'lists a person only in the tab of the thread status and prefers the channel with that status in the payload' do
      contact = create(:contact, account: account)
      inbox = create(:inbox, account: account)
      open_conversation, pending_conversation = Array.new(2) do
        create(:conversation, account: account, contact: contact, inbox: inbox,
                              contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox), status: :resolved)
      end
      # rubocop:disable Rails/SkipsModelValidations
      open_conversation.update_columns(status: Conversation.statuses.fetch('open'), updated_at: 2.minutes.ago)
      pending_conversation.update_columns(status: Conversation.statuses.fetch('pending'))
      # rubocop:enable Rails/SkipsModelValidations
      thread = pending_conversation.reload.communication_thread
      thread.update!(status: :open)
      create(:inbox_member, user: agent, inbox: inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'pending' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)).to eq([])

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'open' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id)).to eq([thread.display_id])
      expect(payload.first[:channels]).to contain_exactly(
        a_hash_including(
          conversation_id: open_conversation.display_id,
          inbox_id: inbox.id,
          status: 'open'
        )
      )
    end

    it 'returns unread tab counts from meta independent of the current assignee tab page' do
      other_agent = create(:user, account: account, role: :agent)
      create_unread_thread_conversation(assignee: agent)
      create_unread_thread_conversation(assignee: other_agent)
      create_unread_thread_conversation

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'open', assignee_type: 'me' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      meta = JSON.parse(response.body, symbolize_names: true).dig(:data, :meta)
      expect(meta).to include(
        mine_count: 1,
        assigned_count: 2,
        unassigned_count: 1,
        all_count: 3,
        mine_unread_count: 1,
        assigned_unread_count: 2,
        unassigned_unread_count: 1,
        all_unread_count: 3
      )
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.size).to eq(1)

      get "/api/v1/accounts/#{account.id}/communication_threads/meta",
          params: { status: 'open' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['meta']).to include(
        'mine_unread_count' => 1,
        'unassigned_unread_count' => 1,
        'all_unread_count' => 3
      )
    end

    it 'returns scoped ownership facets with team unread badges disabled' do
      first_inbox = create(:inbox, account: account)
      second_inbox = create(:inbox, account: account)
      team = create(:team, account: account)
      create(:inbox_member, user: agent, inbox: first_inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)

      first_open = create(:conversation, account: account, inbox: first_inbox, assignee: agent, status: :open)
      second_open = create(:conversation, account: account, inbox: second_inbox, assignee: agent, status: :open)
      second_pending = create(:conversation, account: account, inbox: second_inbox, assignee: agent, status: :pending)
      create(:conversation, account: account, inbox: second_inbox, status: :open)

      [first_open, second_open, second_pending].each do |conversation|
        conversation.reload.communication_thread.update!(assignee: agent)
      end
      [first_open, second_open].each do |conversation|
        create_shared_unread_message(conversation)
      end
      [first_open, second_open, second_pending].each do |conversation|
        conversation.reload.communication_thread.update!(team: team)
      end

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'open', assignee_type: 'me', inbox_id: first_inbox.id },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      meta = response.parsed_body.dig('data', 'meta')
      expect(meta['assignee_counts']).to include(
        'mine_count' => 3,
        'unassigned_count' => 1,
        'all_count' => 4
      )
      expect(meta['unread_counts']).to eq(
        'all' => 0,
        'statuses' => {},
        'inboxes' => {},
        'teams' => {},
        'labels' => {},
        'pipelines' => {},
        'stages' => {},
        'appointment_statuses' => {}
      )
    end

    it 'sorts threads by supported sort options' do
      low_priority = create(:conversation, account: account, priority: :low)
      urgent_priority = create(:conversation, account: account, priority: :urgent)
      medium_priority = create(:conversation, account: account, priority: :medium)
      [low_priority, urgent_priority, medium_priority].each do |conversation|
        create(:inbox_member, user: agent, inbox: conversation.inbox)
      end

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'all', sort_by: 'priority_desc' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      priorities = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).pluck(:priority)
      expect(priorities).to eq(%w[urgent medium low])
    end

    it 'sorts newest public messages across both incoming and outgoing directions' do
      base_time = Time.zone.parse('2026-07-17 10:00:00 UTC')
      outgoing_conversation = create(:conversation, account: account, created_at: base_time - 3.days)
      incoming_conversation = create(:conversation, account: account, created_at: base_time - 3.days)
      older_conversation = create(:conversation, account: account, created_at: base_time - 3.days)
      [outgoing_conversation, incoming_conversation, older_conversation].each do |conversation|
        create(:inbox_member, user: agent, inbox: conversation.inbox)
      end

      create(:message, account: account, conversation: older_conversation, message_type: :incoming, created_at: base_time - 3.hours)
      create(:message, account: account, conversation: incoming_conversation, message_type: :incoming, created_at: base_time - 2.hours)
      create(:message, account: account, conversation: outgoing_conversation, message_type: :outgoing, created_at: base_time - 1.hour)
      create(:message, account: account, conversation: older_conversation, message_type: :activity, created_at: base_time)
      create(:message, account: account, conversation: older_conversation, message_type: :outgoing, private: true, created_at: base_time + 1.hour)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'all', sort_by: 'last_activity_at_desc' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'payload').pluck('id').first(3)).to eq(
        [
          outgoing_conversation.reload.communication_thread.display_id,
          incoming_conversation.reload.communication_thread.display_id,
          older_conversation.reload.communication_thread.display_id
        ]
      )
    end

    it 'supports waiting and priority-created sorting exposed by the dashboard' do
      base_time = Time.zone.parse('2026-07-17 10:00:00 UTC')
      longest_waiting = create(:conversation, account: account, priority: :urgent, created_at: base_time - 3.days)
      newer_urgent = create(:conversation, account: account, priority: :urgent, created_at: base_time - 1.day)
      not_waiting = create(:conversation, account: account, priority: :low, created_at: base_time - 2.days)
      [longest_waiting, newer_urgent, not_waiting].each do |conversation|
        create(:inbox_member, user: agent, inbox: conversation.inbox)
      end
      longest_waiting.update!(waiting_since: base_time - 3.hours)
      newer_urgent.update!(waiting_since: base_time - 1.hour)
      not_waiting.update!(waiting_since: nil)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'all', sort_by: 'waiting_since_asc' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      waiting_payload = response.parsed_body.dig('data', 'payload')
      expect(waiting_payload.pluck('id').first(3)).to eq(
        [
          longest_waiting.reload.communication_thread.display_id,
          newer_urgent.reload.communication_thread.display_id,
          not_waiting.reload.communication_thread.display_id
        ]
      )
      expect(waiting_payload.first['waiting_since']).to eq((base_time - 3.hours).to_i)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'all', sort_by: 'priority_desc_created_at_asc' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'payload').pluck('id').first(3)).to eq(
        [
          longest_waiting.reload.communication_thread.display_id,
          newer_urgent.reload.communication_thread.display_id,
          not_waiting.reload.communication_thread.display_id
        ]
      )
    end

    it 'skips expensive list metadata for subsequent pages when requested' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'all', include_meta: false },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'meta')).to be_nil
      expect(response.parsed_body.dig('data', 'payload').pluck('id')).to include(conversation.reload.communication_thread.display_id)
    end

    it 'batch-loads message and label data while preserving the unified payload' do
      inbox = create(:inbox, account: account, enable_auto_assignment: false)
      create(:inbox_member, user: agent, inbox: inbox)
      conversations = Array.new(3) do |index|
        contact = create(:contact, account: account)
        contact.update_labels("contact_#{index}")
        contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
        conversation = create(
          :conversation,
          account: account,
          inbox: inbox,
          contact: contact,
          contact_inbox: contact_inbox,
          agent_last_seen_at: 2.hours.ago
        )
        conversation.update_labels("conversation_#{index}")
        create(
          :message,
          account: account,
          inbox: inbox,
          conversation: conversation,
          message_type: :incoming,
          created_at: 1.hour.ago
        )
        conversation.reload.refresh_communication_thread!
        conversation
      end

      sql_queries = []
      subscriber = lambda do |*, payload|
        next if payload[:name] == 'SCHEMA' || payload[:cached]

        sql_queries << payload[:sql].to_s.squish
      end
      ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
        get "/api/v1/accounts/#{account.id}/communication_threads",
            params: { status: 'all', inbox_id: inbox.id, include_meta: false },
            headers: headers,
            as: :json
      end

      expect(response).to have_http_status(:success)
      payload = response.parsed_body.dig('data', 'payload')
      conversations.each_with_index do |conversation, index|
        thread_payload = payload.find { |thread| thread['id'] == conversation.communication_thread.display_id }
        expect(thread_payload['labels']).to contain_exactly("contact_#{index}", "conversation_#{index}")
        expect(thread_payload.dig('messages', 0, 'conversation', 'unread_count')).to eq(1)
      end

      repeated_serialization_queries = sql_queries.grep(
        /FROM "(?:communication_threads|contacts)" WHERE .+\."id" =|SELECT COUNT\(\*\) FROM "messages"|FROM "taggings".+"taggable_id" =/
      )
      expect(repeated_serialization_queries).to be_empty
    end

    it 'rejects invalid list parameters instead of coercing them into SQL' do
      create(:conversation, account: account)

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'invalid', sort_by: 'last_activity_at_desc;DROP' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('Invalid communication thread')
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/sidebar_unread_counts' do
    it 'returns compact unread counts with team badges disabled' do
      team = create(:team, account: account)
      accessible_conversation = create(:conversation, account: account, status: :pending)
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      accessible_thread = accessible_conversation.reload.communication_thread
      accessible_thread.update!(status: :pending)
      create_shared_unread_message(accessible_conversation)
      accessible_thread.reload.update!(team: team)

      inaccessible_conversation = create(:conversation, account: account, status: :open)
      create_shared_unread_message(inaccessible_conversation)
      inaccessible_conversation.reload.communication_thread.update!(team: team)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all

      get "/api/v1/accounts/#{account.id}/communication_threads/sidebar_unread_counts",
          params: { status: 'all', assignee_type: 'all' },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.fetch('counts')).to eq(
        'all' => 0,
        'statuses' => {},
        'inboxes' => {},
        'teams' => {},
        'labels' => {},
        'pipelines' => {},
        'stages' => {},
        'appointment_statuses' => {}
      )
    end

    it 'returns unauthorized without auth' do
      get "/api/v1/accounts/#{account.id}/communication_threads/sidebar_unread_counts", as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe 'POST /api/v1/accounts/:account_id/communication_threads/filter' do
    let(:pipeline) { create(:crm_pipeline, account: account) }
    let(:matching_stage) { create(:crm_stage, account: account, pipeline: pipeline) }
    let(:other_stage) { create(:crm_stage, account: account, pipeline: pipeline) }
    let(:matching_conversation) { create(:conversation, account: account, status: :open) }
    let(:wrong_stage_conversation) { create(:conversation, account: account, status: :open) }
    let(:wrong_status_conversation) { create(:conversation, account: account, status: :resolved) }
    let(:advanced_filter_payload) do
      [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: ['open'],
          query_operator: 'AND'
        },
        {
          attribute_key: 'crm_stage_id',
          filter_operator: 'equal_to',
          values: [matching_stage.id],
          query_operator: nil
        }
      ]
    end

    before do
      [matching_conversation, wrong_stage_conversation, wrong_status_conversation].each do |conversation|
        create(:inbox_member, user: agent, inbox: conversation.inbox)
      end

      create_thread_stage_deal(matching_conversation, matching_stage)
      create_thread_stage_deal(wrong_stage_conversation, other_stage)
      create_thread_stage_deal(wrong_status_conversation, matching_stage)
    end

    def create_thread_stage_deal(conversation, stage)
      create(
        :crm_deal,
        account: account,
        pipeline: pipeline,
        stage: stage,
        originating_communication_thread: conversation.reload.communication_thread
      )
    end

    it 'intersects advanced conversation filters with CRM deal stage context' do
      post "/api/v1/accounts/#{account.id}/communication_threads/filter",
           params: {
             payload: advanced_filter_payload
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body.dig(:data, :payload).pluck(:id)).to contain_exactly(
        matching_conversation.reload.communication_thread.display_id
      )
      expect(body.dig(:data, :meta)).to include(
        all_count: 1,
        unassigned_count: 1
      )
    end

    it 'returns exact filtered counts without list payload in meta-only mode' do
      post "/api/v1/accounts/#{account.id}/communication_threads/filter?include_meta=true&meta_only=true",
           params: {
             payload: advanced_filter_payload
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body.dig(:data, :payload)).to be_empty
      expect(body.dig(:data, :meta)).to include(
        all_count: 1,
        unassigned_count: 1
      )
    end

    it 'returns only the unread team counts for lightweight advanced-filter refreshes' do
      team = create(:team, account: account)
      create_shared_unread_message(matching_conversation)
      create_shared_unread_message(wrong_stage_conversation)
      matching_conversation.reload.communication_thread.update!(team: team)

      post "/api/v1/accounts/#{account.id}/communication_threads/filter_sidebar_unread_counts?crm_stage_id=#{matching_stage.id}",
           params: { payload: [advanced_filter_payload.first.merge(query_operator: nil)] },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.fetch('counts')).to eq(
        'all' => 0,
        'statuses' => {},
        'inboxes' => {},
        'teams' => { team.id.to_s => 1 },
        'labels' => {},
        'pipelines' => {},
        'stages' => {},
        'appointment_statuses' => {}
      )
    end

    it 'applies the sidebar CRM stage context to advanced filters without counting unread threads per stage' do
      [matching_conversation, wrong_stage_conversation, wrong_status_conversation].each do |conversation|
        create_shared_unread_message(conversation)
      end

      post "/api/v1/accounts/#{account.id}/communication_threads/filter?crm_stage_id=#{matching_stage.id}",
           params: {
             payload: [advanced_filter_payload.first.merge(query_operator: nil)]
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body.dig(:data, :payload).pluck(:id)).to contain_exactly(
        matching_conversation.reload.communication_thread.display_id
      )
      expect(body.dig(:data, :meta, :unread_counts, :stages)).to eq({})
    end

    it 'sorts advanced filter results by public non-activity messages by default' do
      base_time = Time.zone.now
      second_matching_conversation = create(
        :conversation,
        account: account,
        status: :open,
        created_at: base_time - 5.days,
        last_activity_at: base_time - 5.days
      )
      create(:inbox_member, user: agent, inbox: second_matching_conversation.inbox)
      create_thread_stage_deal(second_matching_conversation, matching_stage)

      # A thread keeps one open dialog, so the linked conversation the agent cannot access is a resolved one that only
      # carries a newer public message.
      hidden_linked_conversation = create(:conversation, account: account, contact: matching_conversation.contact, status: :resolved)
      InboxMember.where(user: agent, inbox: hidden_linked_conversation.inbox).delete_all
      matching_public_message = create(:message, conversation: matching_conversation, message_type: :incoming, created_at: base_time - 2.days)
      matching_activity_message = create(:message, conversation: matching_conversation, message_type: :activity, created_at: base_time)
      create(:message, conversation: hidden_linked_conversation, message_type: :outgoing, created_at: base_time + 1.hour)
      create(:message, conversation: second_matching_conversation, message_type: :incoming, created_at: base_time - 1.hour)

      post "/api/v1/accounts/#{account.id}/communication_threads/filter",
           params: {
             payload: advanced_filter_payload
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      payload = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload)
      expect(payload.pluck(:id)).to eq(
        [
          second_matching_conversation.reload.communication_thread.display_id,
          matching_conversation.reload.communication_thread.display_id
        ]
      )
      expect(payload.second.dig(:messages, 0, :id)).to eq(matching_activity_message.id)
      expect(payload.second.dig(:last_non_activity_message, :id)).to eq(matching_public_message.id)
    end

    it 'applies explicit dashboard sorting to advanced filter results' do
      older_matching_conversation = create(
        :conversation,
        account: account,
        status: :open,
        priority: :urgent,
        created_at: 3.days.ago
      )
      create(:inbox_member, user: agent, inbox: older_matching_conversation.inbox)
      create_thread_stage_deal(older_matching_conversation, matching_stage)
      older_matching_conversation.reload.communication_thread.update!(created_at: 3.days.ago)
      matching_conversation.update!(priority: :urgent)

      post "/api/v1/accounts/#{account.id}/communication_threads/filter",
           params: {
             payload: advanced_filter_payload,
             sort_by: 'priority_desc_created_at_asc'
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'payload').pluck('id').first(2)).to eq(
        [
          older_matching_conversation.reload.communication_thread.display_id,
          matching_conversation.reload.communication_thread.display_id
        ]
      )
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id' do
    it 'returns the earliest snooze time among the snoozed channels' do
      contact = create(:contact, account: account)
      first = create(:conversation, account: account, contact: contact)
      second = create(:conversation, account: account, contact: contact)
      [first, second].each { |conversation| create(:inbox_member, user: agent, inbox: conversation.inbox) }
      woken_first = 1.day.from_now.change(usec: 0)
      first.update!(status: :snoozed, snoozed_until: 3.days.from_now.change(usec: 0))
      second.update!(status: :snoozed, snoozed_until: woken_first)
      thread = first.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      expect(Time.zone.parse(response.parsed_body['snoozed_until'])).to eq(woken_first)
    end

    it 'returns no snooze time for a thread without snoozed channels' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body).to have_key('snoozed_until')
      expect(response.parsed_body['snoozed_until']).to be_nil
    end

    it 'returns CRM deal stage accents on the communication thread detail payload' do
      account.enable_features!('crm_deals')
      contact = create(:contact, account: account)
      conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      pipeline = create(:crm_pipeline, account: account)
      stage = create(:crm_stage, account: account, pipeline: pipeline, color: '#3B82F6')
      create(:crm_deal, account: account, pipeline: pipeline, stage: stage, originating_communication_thread: thread)

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      expect(JSON.parse(response.body, symbolize_names: true)[:crm_deal_stages]).to include(
        a_hash_including(id: stage.id, color: '#3B82F6', pipeline_name: pipeline.name)
      )
    end
  end

  describe 'person name and avatar across channels' do
    let(:contact) { create(:contact, :with_avatar, account: account, name: 'Arman') }
    let(:telegram_inbox) { create(:inbox, account: account) }
    let(:whatsapp_inbox) { create(:inbox, account: account) }
    let(:telegram_contact_inbox) { create(:contact_inbox, contact: contact, inbox: telegram_inbox) }
    let(:whatsapp_contact_inbox) { create(:contact_inbox, contact: contact, inbox: whatsapp_inbox) }
    let!(:telegram_conversation) do
      create(:conversation, account: account, contact: contact, inbox: telegram_inbox, contact_inbox: telegram_contact_inbox)
    end
    let!(:whatsapp_conversation) do
      create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: whatsapp_contact_inbox)
    end
    let(:thread) { telegram_conversation.reload.communication_thread }
    let(:broadcasts) { [] }

    before do
      create(:inbox_member, user: agent, inbox: telegram_inbox)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      create(:contact_channel_profile, contact: contact, contact_inbox: telegram_contact_inbox, inbox: telegram_inbox,
                                       provider: 'telegram_personal', display_name: 'Arman Telegram',
                                       avatar_url: 'https://cdn.example.com/tg-avatar.jpg')
      create(:contact_channel_profile, contact: contact, contact_inbox: whatsapp_contact_inbox, inbox: whatsapp_inbox,
                                       provider: 'whatsapp_web', display_name: 'Akhan WhatsApp', avatar_url: nil)
      create_shared_unread_message(telegram_conversation)
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }
    end

    def realtime_sender_from(conversation)
      broadcasts.clear
      CommunicationThreads::RealtimeUpdateService.new(
        communication_thread_id: thread.id, source_conversation_id: conversation.id, source_event: 'message.created'
      ).perform
      broadcasts.find { |_members, event, _payload| event == 'communication_thread.updated' }.last.dig(:meta, :sender)
    end

    it 'gives the thread detail, the thread list and realtime updates from every channel the same name and avatar' do
      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json
      detail_sender = JSON.parse(response.body, symbolize_names: true).dig(:meta, :sender)
      get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
      list_sender = JSON.parse(response.body, symbolize_names: true).dig(:data, :payload).first.dig(:meta, :sender)

      expect(detail_sender[:thumbnail]).to eq(contact.reload.contact_avatar_url)
      expect(detail_sender[:thumbnail]).to be_present
      expect(list_sender.slice(:name, :thumbnail)).to eq(detail_sender.slice(:name, :thumbnail))
      [telegram_conversation, whatsapp_conversation].each do |conversation|
        expect(realtime_sender_from(conversation).slice(:name, :thumbnail)).to eq(detail_sender.slice(:name, :thumbnail))
      end
    end

    it 'falls back quietly when the chosen avatar source points to a contact inbox that no longer exists' do
      dead_contact_inbox = create(:contact_inbox, contact: contact, inbox: create(:inbox, account: account))
      contact.update!(
        additional_attributes: contact.merge_display_source(
          additional_attributes: contact.additional_attributes,
          key: Contact::PRIMARY_AVATAR_SOURCE_KEY,
          source: contact.display_source_for_contact_inbox(dead_contact_inbox)
        )
      )
      dead_contact_inbox.destroy!

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      detail_sender = JSON.parse(response.body, symbolize_names: true).dig(:meta, :sender)
      expect(detail_sender[:thumbnail]).to eq(contact.reload.contact_avatar_url)
      expect(detail_sender[:primary_avatar_source]).to include(kind: 'contact_avatar')
      expect(realtime_sender_from(whatsapp_conversation)[:thumbnail]).to eq(detail_sender[:thumbnail])
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id/messages' do
    it 'returns a unified message timeline for accessible channel conversations', :aggregate_failures do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(:conversation, account: account, contact: contact, inbox: second_inbox, contact_inbox: second_contact_inbox)
      first_message = create(:message, account: account, conversation: first_conversation, content: 'WhatsApp', created_at: 2.minutes.ago)
      second_message = create(:message, account: account, conversation: second_conversation, content: 'Telegram', created_at: 1.minute.ago)
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)

      thread = first_conversation.reload.communication_thread
      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body[:payload].pluck(:id)).to eq([first_message.id, second_message.id])
      expect(body[:payload].pluck(:communication_thread_id)).to all(eq(thread.display_id))
      expect(body[:payload].pluck(:conversation_id)).to contain_exactly(first_conversation.display_id, second_conversation.display_id)
      expect(body[:payload].pluck(:inbox_id)).to contain_exactly(first_conversation.inbox_id, second_inbox.id)
      expect(body[:payload].pluck(:inbox_name)).to contain_exactly(first_conversation.inbox.name, second_inbox.name)
      expect(body[:payload].pluck(:channel)).to contain_exactly(first_conversation.inbox.channel_type, second_inbox.channel_type)
      expect(body[:payload].pluck(:contact_inbox_id)).to contain_exactly(first_conversation.contact_inbox_id, second_contact_inbox.id)
      expect(body[:payload].pluck(:updated_at)).to eq(
        [first_message.reload.push_event_data[:updated_at].as_json, second_message.reload.push_event_data[:updated_at].as_json]
      )
    end

    it 'keeps private notes and useful activities while excluding noisy telemetry' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      private_note = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :outgoing,
        private: true,
        content: 'Captain handoff note'
      )
      activity_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :activity,
        content: 'Conversation assigned to Alex'
      )
      noisy_activity = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :activity,
        source_id: 'telephony-ai-voice:call-1:tool_started:123'
      )
      thread = conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      message_ids = response.parsed_body['payload'].pluck('id')
      expect(message_ids).to include(private_note.id, activity_message.id)
      expect(message_ids).not_to include(noisy_activity.id)
    end

    it 'uses timeline order for cursor pagination instead of raw message ids' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      anchor = create(:message, account: account, conversation: conversation, inbox: conversation.inbox, created_at: 2.minutes.ago)
      imported_older = create(:message, account: account, conversation: conversation, inbox: conversation.inbox, created_at: 5.minutes.ago)
      later_message = create(:message, account: account, conversation: conversation, inbox: conversation.inbox, created_at: 1.minute.ago)
      thread = conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
          params: { after: anchor.id },
          headers: headers,
          as: :json

      expect(response).to have_http_status(:success)
      message_ids = JSON.parse(response.body, symbolize_names: true)[:payload].pluck(:id)
      expect(message_ids).to eq([later_message.id])
      expect(message_ids).not_to include(imported_older.id)
    end

    it 'filters timeline messages by inbox access' do
      contact = create(:contact, :with_email, account: account)
      accessible_conversation = create(:conversation, account: account, contact: contact)
      inaccessible_conversation = create(:conversation, account: account, contact: contact)
      visible_message = create(:message, account: account, conversation: accessible_conversation, content: 'Visible')
      hidden_message = create(:message, account: account, conversation: inaccessible_conversation, content: 'Hidden')
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all

      thread = accessible_conversation.reload.communication_thread
      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      message_ids = JSON.parse(response.body, symbolize_names: true)[:payload].pluck(:id)
      expect(message_ids).to eq([visible_message.id])
      expect(message_ids).not_to include(hidden_message.id)
    end

    it 'keeps the first unread cursor in the current session while showing full history' do
      conversation = create(:conversation, account: account, agent_last_seen_at: 3.days.ago)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      historical_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :incoming,
        created_at: 2.days.ago
      )
      thread = conversation.reload.communication_thread
      thread.update!(session_started_at: 1.day.ago)
      imported_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :incoming,
        content_attributes: { imported_history: true },
        created_at: 2.hours.ago
      )
      current_message = create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :incoming,
        created_at: 1.hour.ago
      )

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('meta', 'first_unread_message_id')).to eq(current_message.id)
      expect(response.parsed_body['payload'].pluck('id')).to include(current_message.id)
      expect(response.parsed_body['payload'].pluck('id')).to include(imported_message.id)
      expect(response.parsed_body['payload'].pluck('id')).to include(historical_message.id)
    end
  end

  describe 'POST /api/v1/accounts/:account_id/communication_threads/:id/update_last_seen' do
    it 'marks accessible linked conversations as read and refreshes the thread unread count' do
      contact = create(:contact, account: account)
      first_conversation = create(:conversation, account: account, contact: contact, agent_last_seen_at: 1.day.ago)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: second_inbox,
        contact_inbox: second_contact_inbox,
        agent_last_seen_at: 1.day.ago
      )
      create(:message, account: account, conversation: first_conversation, inbox: first_conversation.inbox, created_at: 2.minutes.ago)
      create(:message, account: account, conversation: second_conversation, inbox: second_inbox, created_at: 1.minute.ago)
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)
      thread = first_conversation.reload.communication_thread

      expect(thread.reload.unread_count).to eq(2)

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/update_last_seen",
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(first_conversation.reload.unread_incoming_messages_count).to eq(0)
      expect(second_conversation.reload.unread_incoming_messages_count).to eq(0)
      expect(thread.reload.unread_count).to eq(0)
      expect(response.parsed_body).to include(
        'unread_count' => 0,
        'read_state_changed' => true,
        'sidebar_counts_refresh_required' => true
      )
      expect(response.parsed_body['channels']).to contain_exactly(
        a_hash_including('conversation_id' => first_conversation.display_id, 'unread_count' => 0),
        a_hash_including('conversation_id' => second_conversation.display_id, 'unread_count' => 0)
      )
    end

    it 'returns an explicit no-op result while preserving local unread state fields' do
      conversation = create(:conversation, account: account, agent_last_seen_at: 1.minute.ago)
      create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :incoming,
        created_at: 2.minutes.ago
      )
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/update_last_seen",
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body).to include(
        'id' => thread.display_id,
        'unread_count' => 0,
        'read_state_changed' => false,
        'sidebar_counts_refresh_required' => false,
        'agent_last_seen_at' => nil
      )
      expect(response.parsed_body['channels']).to contain_exactly(
        a_hash_including('conversation_id' => conversation.display_id, 'unread_count' => 0)
      )
    end

    it 'requests sidebar count reconciliation when only a stale aggregate unread count is repaired' do
      conversation = create(:conversation, account: account, agent_last_seen_at: 1.minute.ago)
      create(
        :message,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        message_type: :incoming,
        created_at: 2.minutes.ago
      )
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      thread.update!(unread_count: 1)

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/update_last_seen",
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body).to include(
        'unread_count' => 0,
        'read_state_changed' => false,
        'sidebar_counts_refresh_required' => true
      )
    end
  end

  describe 'POST /api/v1/accounts/:account_id/communication_threads/:id/unread' do
    it 'marks accessible linked conversations as unread and refreshes the thread unread count' do
      contact = create(:contact, account: account)
      first_conversation = create(:conversation, account: account, contact: contact, agent_last_seen_at: Time.current)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: second_inbox,
        contact_inbox: second_contact_inbox,
        agent_last_seen_at: Time.current
      )
      create(:message, account: account, conversation: first_conversation, inbox: first_conversation.inbox, created_at: 2.minutes.ago)
      create(:message, account: account, conversation: second_conversation, inbox: second_inbox, created_at: 1.minute.ago)
      first_public_message = first_conversation.messages.incoming.where(private: false).last
      create(
        :message,
        account: account,
        conversation: first_conversation,
        inbox: first_conversation.inbox,
        message_type: :incoming,
        content_attributes: { imported_history: true },
        created_at: 10.minutes.from_now
      )
      create(
        :message,
        account: account,
        conversation: first_conversation,
        inbox: first_conversation.inbox,
        message_type: :incoming,
        private: true,
        created_at: 20.minutes.from_now
      )
      second_public_message = second_conversation.messages.incoming.where(private: false).last
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)
      thread = first_conversation.reload.communication_thread
      other_agent = create(:user, account: account, role: :agent)
      [first_conversation, second_conversation].each do |conversation|
        create(:conversation_user_read_state, account: account, conversation: conversation, user: agent, last_seen_at: Time.current)
        create(:conversation_user_read_state, account: account, conversation: conversation, user: other_agent, last_seen_at: 1.day.ago)
      end

      expect(thread.reload.unread_count).to eq(0)
      allow(CommunicationThreads::RealtimeUpdateJob).to receive(:perform_later)

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/unread",
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(first_conversation.reload.unread_incoming_messages_count).to eq(1)
      expect(second_conversation.reload.unread_incoming_messages_count).to eq(1)
      expect(thread.reload.unread_count).to eq(2)
      expect(response.parsed_body['unread_count']).to eq(2)
      expect(first_conversation.last_seen_at_for(agent)).to eq(first_public_message.created_at - 1.second)
      expect(second_conversation.last_seen_at_for(agent)).to eq(second_public_message.created_at - 1.second)
      expect(first_conversation.last_seen_at_for(other_agent)).to eq(first_conversation.agent_last_seen_at)
      expect(second_conversation.last_seen_at_for(other_agent)).to eq(second_conversation.agent_last_seen_at)
      expect(CommunicationThreads::RealtimeUpdateJob).to have_received(:perform_later).once
    end
  end

  describe 'POST /api/v1/accounts/:account_id/communication_threads/:id/messages' do
    it 'reopens a resolved thread on manual UI public reply and keeps it resolved for notes or api_access_token',
       :aggregate_failures do
      conversation = create(:conversation, account: account, status: :resolved)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      expect(thread).to be_resolved

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Private note on closed thread', conversation_id: conversation.display_id, private: true },
           headers: headers,
           as: :json
      expect(response).to have_http_status(:success)
      expect(thread.reload).to be_resolved

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'API token send', conversation_id: conversation.display_id, private: false },
           headers: { api_access_token: agent.access_token.token },
           as: :json
      expect(response).to have_http_status(:success)
      expect(thread.reload).to be_resolved

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Manual operator reply', conversation_id: conversation.display_id, private: false },
           headers: headers,
           as: :json
      expect(response).to have_http_status(:success)
      expect(conversation.reload).to be_open
      expect(thread.reload).to be_open
      expect(response.parsed_body.dig('communication_thread', 'status')).to eq('open')
    end

    it 'sends through an existing linked child conversation', :aggregate_failures do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Reply from linked channel', conversation_id: conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body).to include(
        content: 'Reply from linked channel',
        communication_thread_id: thread.display_id,
        conversation_id: conversation.display_id,
        inbox_id: conversation.inbox_id,
        contact_inbox_id: conversation.contact_inbox_id
      )
      expect(body.dig(:communication_thread, :channels).pluck(:conversation_id)).to include(conversation.display_id)
      message = conversation.messages.outgoing.last
      expect(message.content).to eq('Reply from linked channel')
      expect(message.additional_attributes['delivery_policy']).to include(
        'allowed' => true,
        'delivery_mode' => 'free_text',
        'content_kind' => 'free_text'
      )
    end

    it 'rejects an empty official WhatsApp public outbound without attachments or template params' do
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      whatsapp_inbox = whatsapp_channel.inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: conversation, message_type: 'incoming')
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: '', conversation_id: conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include(Messages::MessageBuilder::BLANK_WHATSAPP_OUTBOUND_ERROR)
      expect(conversation.messages.outgoing).to be_empty
    end

    it 'keeps reauthorization as a warning while sending through a linked child conversation', :aggregate_failures do
      stub_request(:post, /graph.facebook.com/)
      facebook_channel = create(:channel_facebook_page, account: account)
      allow(facebook_channel).to receive(:send_channel_reauthorization_email)
      facebook_inbox = create(:inbox, account: account, channel: facebook_channel)
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: facebook_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: facebook_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: facebook_inbox, conversation: conversation, message_type: 'incoming')
      create(:inbox_member, user: agent, inbox: facebook_inbox)
      facebook_channel.prompt_reauthorization!
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Reply despite auth warning', conversation_id: conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      message = conversation.messages.outgoing.last
      channel_payload = body.dig(:communication_thread, :channels).find { |channel| channel[:conversation_id] == conversation.display_id }

      expect(message.content).to eq('Reply despite auth warning')
      expect(channel_payload).to include(
        reauthorization_required: true,
        can_send_text: true,
        disabled: false,
        disabled_reason: nil
      )
    end

    it 'evaluates delivery policy instead of trusting caller-provided metadata' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: {
             content: 'Reply with policy metadata',
             conversation_id: conversation.display_id,
             delivery_policy: { delivery_mode: 'bypass' }
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      delivery_policy = conversation.messages.outgoing.last.additional_attributes['delivery_policy']
      expect(delivery_policy).to include('allowed' => true, 'delivery_mode' => 'free_text')
      expect(delivery_policy).not_to include('delivery_mode' => 'bypass')
    end

    it 'rejects official WhatsApp free text outside the reply window without creating a failed message' do
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      whatsapp_inbox = whatsapp_channel.inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: conversation, message_type: 'incoming', created_at: 25.hours.ago)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Plain text outside window', conversation_id: conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('requires a template')
      expect(response.parsed_body['code']).to eq('template_required')
      expect(conversation.messages.outgoing).to be_empty
    end

    it 'answers the same echo_id with the message it already created', :aggregate_failures do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      params = { content: 'Sent once', conversation_id: conversation.display_id, echo_id: 'bubble-42' }

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", params: params, headers: headers, as: :json
      first_id = response.parsed_body['id']

      expect do
        post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", params: params, headers: headers, as: :json
      end.not_to change(Message, :count)

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['id']).to eq(first_id)
    end

    it 'saves a private note on official WhatsApp outside the reply window without a template', :aggregate_failures do
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      whatsapp_inbox = whatsapp_channel.inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: conversation, message_type: 'incoming', created_at: 25.hours.ago)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = conversation.reload.communication_thread

      expect do
        post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
             params: { content: 'Call after 18:00', conversation_id: conversation.display_id, private: true },
             headers: headers,
             as: :json
      end.to change { conversation.messages.outgoing.count }.by(1)

      expect(response).to have_http_status(:success)
      expect(conversation.messages.outgoing.last).to have_attributes(content: 'Call after 18:00', private: true)
    end

    it 'allows official WhatsApp templates outside the reply window when template params are present' do
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      whatsapp_inbox = whatsapp_channel.inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: conversation, message_type: 'incoming', created_at: 25.hours.ago)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: {
             content: 'Shipping update: 2',
             conversation_id: conversation.display_id,
             template_params: {
               name: 'sample_shipping_confirmation',
               language: 'en_US',
               namespace: '23423423_2342423_324234234_2343224',
               processed_params: { body: { '1' => '2' } }
             }
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      message = conversation.messages.outgoing.last
      expect(message.content).to eq('Shipping update: 2')
      expect(message.additional_attributes.dig('template_params', 'name')).to eq('sample_shipping_confirmation')
      expect(message.additional_attributes.dig('delivery_policy', 'delivery_mode')).to eq('channel_template')
    end

    it 'sends a WhatsApp template from a voice-only thread with a stale voice conversation ID', :aggregate_failures do
      contact = create(:contact, account: account, phone_number: '+15550001234')
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      voice_conversation = create(:conversation, account: account, contact: contact, inbox: voice_inbox)
      thread = voice_conversation.reload.communication_thread
      whatsapp = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
      whatsapp_inbox = whatsapp.inbox
      create(:inbox_member, user: agent, inbox: voice_inbox)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      provider_request = stub_request(:post, %r{https://graph\.facebook\.com/[^/]+/#{whatsapp.provider_config.fetch('phone_number_id')}/messages})
                         .with do |request|
        body = JSON.parse(request.body)
        body['type'] == 'template' && body['to'] == '15550001234' && body.dig('template', 'name') == 'sample_shipping_confirmation'
      end.to_return(status: 200, body: { messages: [{ id: 'wamid.case996' }] }.to_json, headers: { 'Content-Type' => 'application/json' })

      expect do
        perform_enqueued_jobs(only: SendReplyJob) do
          post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
               params: {
                 content: 'Shipping update: 2',
                 channel_key: "inbox:#{whatsapp_inbox.id}",
                 target_inbox_id: whatsapp_inbox.id,
                 conversation_id: voice_conversation.display_id,
                 template_params: { name: 'sample_shipping_confirmation', language: 'en_US', processed_params: { body: { '1' => '2' } } }
               },
               headers: headers, as: :json
        end
      end.to change(ContactInbox, :count).by(1).and change(Conversation, :count).by(1)

      expect(response).to have_http_status(:ok)
      message = Message.find_by(id: response.parsed_body['id'])
      expect(message).to have_attributes(inbox_id: whatsapp_inbox.id, private: false, source_id: 'wamid.case996', status: 'sent')
      expect(message&.conversation).to have_attributes(communication_thread: thread, contact: contact)
      expect(message&.conversation&.contact_inbox).to have_attributes(contact: contact, inbox: whatsapp_inbox, source_id: '15550001234')
      expect(voice_conversation.messages.outgoing).to be_empty
      expect(provider_request).to have_been_requested.once
    end

    it 'creates an official WhatsApp carousel template message from a communication thread' do
      whatsapp_channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
      carousel_cards = [
        { 'components' => [{ 'type' => 'HEADER', 'format' => 'IMAGE' }, { 'type' => 'BODY', 'text' => 'Карточка {{1}}' }] },
        { 'components' => [{ 'type' => 'HEADER', 'format' => 'IMAGE' }, { 'type' => 'BODY', 'text' => 'Карточка {{1}}' }] }
      ]
      whatsapp_channel.update!(
        message_templates: [{
          'name' => 'carousel_test',
          'status' => 'APPROVED',
          'category' => 'MARKETING',
          'language' => 'ru',
          'components' => [{ 'type' => 'CAROUSEL', 'cards' => carousel_cards }]
        }]
      )
      whatsapp_inbox = whatsapp_channel.inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: conversation, message_type: 'incoming', created_at: 25.hours.ago)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = conversation.reload.communication_thread

      expect do
        post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
             params: {
               content: 'Карусель товаров',
               conversation_id: conversation.display_id,
               content_kind: 'channel_template',
               template_params: {
                 name: 'carousel_test',
                 language: 'ru',
                 processed_params: {
                   carousel: {
                     cards: [
                       { card_index: 0, header: { media_type: 'image', has_template_media: true }, body: { '1' => 'Один' }, buttons: [] },
                       { card_index: 1, header: { media_type: 'image', has_template_media: true }, body: { '1' => 'Два' }, buttons: [] }
                     ]
                   }
                 }
               }
             },
             headers: headers,
             as: :json
      end.to change { conversation.messages.outgoing.count }.by(1)

      expect(response).to have_http_status(:success)
      message = conversation.messages.outgoing.last
      expect(message.additional_attributes.dig('template_params', 'name')).to eq('carousel_test')
      expect(message.additional_attributes.dig('delivery_policy', 'template', 'components', 0, 'type')).to eq('CAROUSEL')
    end

    it 'rejects public text delivery through voice call channels' do
      contact = create(:contact, phone_number: '+15550001234', account: account)
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      contact_inbox = create(:contact_inbox, contact: contact, inbox: voice_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: voice_inbox, contact_inbox: contact_inbox)
      create(:inbox_member, user: agent, inbox: voice_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Do not send text into a call channel', conversation_id: conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('voice_call_only')
      expect(conversation.messages.outgoing).to be_empty
    end

    it 'allows private notes while a voice call channel is selected' do
      contact = create(:contact, phone_number: '+15550001234', account: account)
      voice_inbox = create(:channel_voice, :sipuni, account: account).inbox
      contact_inbox = create(:contact_inbox, contact: contact, inbox: voice_inbox)
      conversation = create(:conversation, account: account, contact: contact, inbox: voice_inbox, contact_inbox: contact_inbox)
      create(:inbox_member, user: agent, inbox: voice_inbox)
      target_inbox = create(:channel_api, account: account).inbox
      create(:inbox_member, user: agent, inbox: target_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Call note', conversation_id: conversation.display_id, target_inbox_id: target_inbox.id, private: true },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(conversation.messages.outgoing.last).to have_attributes(content: 'Call note', private: true)
    end

    it 'rejects a linked child conversation hidden by the native conversation permission scope' do
      contact = create(:contact, :with_email, account: account)
      visible_conversation = create(:conversation, account: account, contact: contact, assignee: agent)
      hidden_inbox = create(:inbox, account: account)
      hidden_contact_inbox = create(:contact_inbox, contact: contact, inbox: hidden_inbox)
      colleague = create(:user, account: account, role: :agent)
      previous_executor = Current.executed_by
      begin
        # Keep the contact owner on the visible conversation while modeling an inbox fallback assignment.
        Current.executed_by = hidden_inbox
        hidden_conversation = create(:conversation, account: account, contact: contact, inbox: hidden_inbox,
                                                    contact_inbox: hidden_contact_inbox, assignee: colleague)
      ensure
        Current.executed_by = previous_executor
      end
      custom_role = create(:custom_role, account: account, permissions: %w[conversation_participating_manage])
      agent.account_users.find_by(account: account).update!(custom_role: custom_role)
      create(:inbox_member, user: agent, inbox: visible_conversation.inbox)
      expect(visible_conversation.reload.assignee).to eq(agent)
      expect(hidden_conversation.reload.assignee).to eq(colleague)
      expect(visible_conversation.inbox.inbox_members.exists?(user: agent)).to be(true)
      expect(hidden_conversation.inbox.inbox_members.exists?(user: agent)).to be(true)
      thread = visible_conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Do not send', conversation_id: hidden_conversation.display_id },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:not_found)
      expect(hidden_conversation.messages.outgoing).to be_empty
    end

    it 'keeps JSON multipart metadata and sends attachments to the selected linked inbox', :aggregate_failures do
      conversation = create(:conversation, account: account)
      previous_conversation = create(:conversation, account: account, contact: conversation.contact)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      create(:inbox_member, user: agent, inbox: previous_conversation.inbox)
      thread = conversation.reload.communication_thread
      file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: {
             content: 'Reply with attachment metadata',
             channel_key: "inbox:#{conversation.inbox_id}",
             target_inbox_id: conversation.inbox_id,
             conversation_id: previous_conversation.display_id,
             attachments: [file],
             content_attributes: { voice_note: true }.to_json,
             template_params: { name: 'follow_up', language: 'ru', processed_params: { body: { '1': 'Ahan' } } }.to_json,
             delivery_policy: { delivery_mode: 'free_text' }.to_json
           },
           headers: headers

      expect(response).to have_http_status(:success)
      message = Message.find(response.parsed_body.fetch('id'))
      expect(message.conversation).to eq(conversation)
      expect(message.content_attributes).to include('voice_note' => true)
      expect(message.additional_attributes['template_params']).to include('name' => 'follow_up', 'language' => 'ru')
      expect(message.additional_attributes.dig('template_params', 'processed_params', 'body')).to include('1' => 'Ahan')
      expect(message.additional_attributes['delivery_policy']).to include('delivery_mode' => 'free_text')
      expect(message.attachments).to be_present
      expect(previous_conversation.messages.outgoing).to be_empty
    end

    it 'creates and links a child conversation for an unlinked selected contact inbox', :aggregate_failures do
      contact = create(:contact, :with_email, account: account)
      existing_conversation = create(:conversation, account: account, contact: contact)
      target_inbox = create(:inbox, account: account)
      target_contact_inbox = create(:contact_inbox, contact: contact, inbox: target_inbox)
      create(:inbox_member, user: agent, inbox: existing_conversation.inbox)
      create(:inbox_member, user: agent, inbox: target_inbox)
      thread = existing_conversation.reload.communication_thread

      expect do
        post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
             params: {
               content: 'Reply from new channel',
               channel_key: "inbox:#{target_inbox.id}",
               conversation_id: existing_conversation.display_id,
               target_contact_inbox_id: target_contact_inbox.id
             },
             headers: headers,
             as: :json
      end.to change(Conversation, :count).by(1)

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      created_conversation = Conversation.find_by!(display_id: body[:conversation_id], account_id: account.id)
      expect(created_conversation).to have_attributes(
        contact_id: contact.id,
        inbox_id: target_inbox.id,
        contact_inbox_id: target_contact_inbox.id
      )
      expect(created_conversation.communication_thread).to eq(thread)
      expect(body).to include(
        content: 'Reply from new channel',
        communication_thread_id: thread.display_id,
        inbox_id: target_inbox.id,
        contact_inbox_id: target_contact_inbox.id
      )
      expect(body.dig(:communication_thread, :conversation_ids)).to include(created_conversation.display_id)
      expect(body.dig(:communication_thread, :channels).pluck(:channel_key)).to include("conversation:#{created_conversation.display_id}")
    end

    it 'rejects a target contact inbox from another contact' do
      conversation = create(:conversation, account: account)
      target_inbox = create(:inbox, account: account)
      other_contact_inbox = create(:contact_inbox, inbox: target_inbox)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      create(:inbox_member, user: agent, inbox: target_inbox)
      thread = conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: {
             content: 'Nope',
             channel_key: "inbox:#{target_inbox.id}",
             conversation_id: conversation.display_id,
             target_contact_inbox_id: other_contact_inbox.id
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id/channels' do
    it 'returns capability metadata for accessible child conversations' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/channels", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      channel_payload = JSON.parse(response.body, symbolize_names: true).dig(:payload, 0)
      expect(channel_payload).to include(
        conversation_id: conversation.display_id,
        inbox_id: conversation.inbox_id,
        can_reply: conversation.can_reply?,
        can_send_text: conversation.can_reply?,
        disabled: !conversation.can_reply?
      )
    end

    it 'counts the WhatsApp window per customer: a conversation without messages is open when the customer wrote in another',
       :aggregate_failures do
      whatsapp_inbox = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false).inbox
      contact = create(:contact, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox)
      resolved = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox, status: :resolved)
      create(:message, account: account, inbox: whatsapp_inbox, conversation: resolved, message_type: 'incoming', created_at: 10.minutes.ago)
      started_by_staff = create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: contact_inbox, status: :open)
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      thread = started_by_staff.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/channels",
          params: { status: 'open' }, headers: headers, as: :json

      channel = response.parsed_body['payload'].find { |entry| entry['conversation_id'] == started_by_staff.display_id }
      expect(channel).to include('reply_window_open' => true, 'requires_template' => false, 'can_send_text' => true)
    end

    it 'returns linked channels and supported unlinked contact channels' do
      contact = create(:contact, :with_email, account: account)
      inbox = create(:inbox, account: account)
      contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
      older_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: inbox,
        contact_inbox: contact_inbox,
        last_activity_at: 2.days.ago
      )
      newer_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: inbox,
        contact_inbox: contact_inbox,
        last_activity_at: 1.hour.ago
      )
      unlinked_inbox = create(:inbox, :with_email, account: account)
      create(:contact_inbox, contact: contact, inbox: unlinked_inbox)
      create(:inbox_member, user: agent, inbox: inbox)
      create(:inbox_member, user: agent, inbox: unlinked_inbox)
      thread = older_conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/channels", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      channels = JSON.parse(response.body, symbolize_names: true).fetch(:payload)
      expect(channels.pluck(:inbox_id)).to contain_exactly(inbox.id, unlinked_inbox.id)
      expect(channels.find { |channel| channel[:inbox_id] == inbox.id }[:conversation_id]).to eq(newer_conversation.display_id)
      expect(channels.find { |channel| channel[:inbox_id] == unlinked_inbox.id }).to include(
        conversation_id: nil,
        can_send_text: true,
        disabled: false,
        channel_key: "inbox:#{unlinked_inbox.id}"
      )
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id/attachments' do
    it 'returns attachments from linked child conversations through the thread endpoint' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      file = fixture_file_upload(Rails.root.join('spec/assets/avatar.png'), 'image/png')

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
           params: { content: 'Reply with attachment', conversation_id: conversation.display_id, attachments: [file] },
           headers: headers

      expect(response).to have_http_status(:success)
      attachment = conversation.messages.outgoing.last.attachments.first

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/attachments", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body.dig(:meta, :total_count)).to eq(1)
      expect(body[:payload].pluck(:id)).to eq([attachment.id])
    end

    it 'pages through every attachment of the thread without repeating or losing any', :aggregate_failures do
      stub_const('Api::V1::Accounts::CommunicationThreadsController::ATTACHMENT_RESULTS_PER_PAGE', 2)
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      # One timestamp for all rows: only the id tiebreaker keeps the page boundaries stable.
      attachment_ids = []
      freeze_time do
        5.times do
          message = create(:message, :with_attachment, conversation: conversation, account: account,
                                                       inbox: conversation.inbox, message_type: 'incoming')
          attachment_ids << message.attachments.first.id
        end
      end

      paged_ids = (1..4).flat_map do |page|
        get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/attachments",
            params: { page: page }, headers: headers, as: :json
        body = JSON.parse(response.body, symbolize_names: true)
        expect(body.dig(:meta, :total_count)).to eq(5)
        body[:payload].pluck(:id)
      end

      expect(paged_ids).to eq(attachment_ids.sort.reverse)
    end
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id/labels' do
    it 'returns the deduplicated label set from accessible child conversations' do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_conversation = create(:conversation, account: account, contact: contact)
      hidden_conversation = create(:conversation, account: account, contact: contact)
      contact.update_labels(%w[contact_vip])
      first_conversation.update_labels(%w[vip billing])
      second_conversation.update_labels(%w[vip follow_up])
      hidden_conversation.update_labels(%w[hidden])
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_conversation.inbox)
      InboxMember.where(user: agent, inbox: hidden_conversation.inbox).delete_all
      thread = first_conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/labels", headers: headers, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['payload']).to contain_exactly('contact_vip', 'vip', 'billing', 'follow_up')
    end
  end

  describe 'POST /api/v1/accounts/:account_id/communication_threads/:id/labels' do
    it 'updates labels on all accessible linked child conversations' do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_conversation = create(:conversation, account: account, contact: contact)
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_conversation.inbox)
      thread = first_conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/labels",
           params: { labels: %w[vip paid] },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['payload']).to eq(%w[vip paid])
      expect(first_conversation.reload.label_list).to contain_exactly('vip', 'paid')
      expect(second_conversation.reload.label_list).to contain_exactly('vip', 'paid')
      expect(contact.reload.label_list).to contain_exactly('vip', 'paid')
    end

    it 'writes the labels to the hidden channels of the person too and keeps the labels the agent cannot see' do
      contact = create(:contact, :with_email, account: account)
      accessible_conversation = create(:conversation, account: account, contact: contact)
      inaccessible_conversation = create(:conversation, account: account, contact: contact)
      inaccessible_conversation.update_labels(%w[hidden])
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all
      thread = accessible_conversation.reload.communication_thread

      post "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/labels",
           params: { labels: %w[vip paid] },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['payload']).to contain_exactly('vip', 'paid')
      expect(accessible_conversation.reload.label_list).to contain_exactly('vip', 'paid')
      expect(inaccessible_conversation.reload.label_list).to contain_exactly('hidden', 'vip', 'paid')
      expect(contact.reload.label_list).to contain_exactly('vip', 'paid')
    end

    describe 'as a change (add / remove)' do
      let(:contact) { create(:contact, :with_email, account: account) }
      let(:first_conversation) { create(:conversation, account: account, contact: contact) }
      let(:second_conversation) { create(:conversation, account: account, contact: contact) }
      let(:hidden_conversation) { create(:conversation, account: account, contact: contact) }
      let(:thread) { first_conversation.reload.communication_thread }
      let(:url) { "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/labels" }

      before do
        [first_conversation, second_conversation, hidden_conversation]
        create(:inbox_member, user: agent, inbox: first_conversation.inbox)
        create(:inbox_member, user: agent, inbox: second_conversation.inbox)
        InboxMember.where(user: agent, inbox: hidden_conversation.inbox).delete_all
        Labels::UnifiedAssignmentService.add(contact: contact, labels: %w[vip], silent: true)
        contact.update_labels(%w[vip card_only])
      end

      it 'adds a label to the contact and to every channel, also the ones the agent cannot open' do
        post url, params: { add: %w[paid] }, headers: headers, as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['payload']).to contain_exactly('vip', 'card_only', 'paid')
        [first_conversation, second_conversation, hidden_conversation].each do |conversation|
          expect(conversation.reload.label_list).to include('paid')
        end
        expect(contact.reload.label_list).to contain_exactly('vip', 'card_only', 'paid')
      end

      it 'removes a label from the contact and from every channel, also the ones the agent cannot open' do
        post url, params: { remove: %w[vip] }, headers: headers, as: :json

        expect(response.parsed_body['payload']).to contain_exactly('card_only')
        [first_conversation, second_conversation, hidden_conversation].each do |conversation|
          expect(conversation.reload.label_list).not_to include('vip')
        end
        expect(contact.reload.label_list).to contain_exactly('card_only')
      end

      it 'removes a label that lives only on the contact card' do
        post url, params: { remove: %w[card_only] }, headers: headers, as: :json

        expect(contact.reload.label_list).to contain_exactly('vip')
        expect(response.parsed_body['payload']).to contain_exactly('vip')
      end

      it 'does not drop a label that lives only on the contact card when an older client sends a stale whole list' do
        post url, params: { labels: %w[vip paid] }, headers: headers, as: :json

        expect(response.parsed_body['payload']).to contain_exactly('vip', 'card_only', 'paid')
        expect(contact.reload.label_list).to contain_exactly('vip', 'card_only', 'paid')
      end

      it 'still removes the labels an older client saw and left out of its whole list' do
        post url, params: { labels: [] }, headers: headers, as: :json

        expect([first_conversation, second_conversation, hidden_conversation].map { |conversation| conversation.reload.label_list.to_a })
          .to all(be_empty)
        expect(contact.reload.label_list).to contain_exactly('card_only')
      end

      it 'reports the change once however many channels the person has' do
        expect { post url, params: { add: %w[paid] }, headers: headers, as: :json }
          .to have_enqueued_job(Conversations::ActivityMessageJob).once
      end
    end

    # One conversation reports a label change of the person: the one in front, whose status the dialog shows. A rule that
    # checks the status or sends a message, and a webhook, get that channel and not the old one the thread started with,
    # and the activity message of the label does not move the status of the dialog.
    describe 'the conversation that reports the change' do
      include PersonThreadStatusHelpers

      let(:contact) { create(:contact, :with_email, account: account) }
      let!(:first_conversation) { create(:conversation, account: account, contact: contact) }
      let!(:active_conversation) { create(:conversation, account: account, contact: contact) }
      let!(:snoozed_conversation) { create(:conversation, account: account, contact: contact) }
      let(:url) { "/api/v1/accounts/#{account.id}/communication_threads/#{first_conversation.reload.communication_thread.display_id}/labels" }

      before do
        [first_conversation, active_conversation, snoozed_conversation].each do |conversation|
          create(:inbox_member, user: agent, inbox: conversation.inbox)
        end
      end

      it 'is the open conversation in front, not the older resolved channel the thread started with' do
        give_person_different_statuses(active_conversation, [snoozed_conversation, 'snoozed'], [first_conversation, 'resolved'])
        updates = record_conversation_updates

        expect { post url, params: { add: %w[booking_confirmed] }, headers: headers, as: :json }
          .to have_enqueued_job(Conversations::ActivityMessageJob).once.with(active_conversation, anything)

        expect(response).to have_http_status(:success)
        expect(updates).to eq([active_conversation])
      end

      it 'keeps the dialog open after the activity message is written' do
        give_person_different_statuses(active_conversation, [snoozed_conversation, 'snoozed'], [first_conversation, 'pending'])

        perform_enqueued_jobs(only: Conversations::ActivityMessageJob) do
          post url, params: { add: %w[booking_confirmed] }, headers: headers, as: :json
        end

        expect(label_activity_messages(active_conversation, 'booking_confirmed').count).to eq(1)
        expect(thread_status_of(active_conversation)).to eq('open')
        expect(realtime_status_of(active_conversation)).to eq('open')
      end

      it 'keeps the dialog open when a snoozed channel writes the activity message because the open one has the label' do
        active_conversation.update_labels(%w[booking_confirmed])
        give_person_different_statuses(active_conversation, [snoozed_conversation, 'snoozed'], [first_conversation, 'pending'])

        perform_enqueued_jobs(only: Conversations::ActivityMessageJob) do
          post url, params: { add: %w[booking_confirmed] }, headers: headers, as: :json
        end

        expect(label_activity_messages(snoozed_conversation, 'booking_confirmed').count).to eq(1)
        expect(thread_status_of(active_conversation)).to eq('open')
        expect(realtime_status_of(active_conversation)).to eq('open')
      end
    end
  end

  describe 'DELETE /api/v1/accounts/:account_id/communication_threads/:id/conversations' do
    let(:administrator) { create(:user, account: account, role: :administrator) }
    let(:admin_headers) { administrator.create_new_auth_token }

    it 'recovers the same UUID after the last selected conversation and thread have been deleted' do
      conversation = create(:conversation, account: account)
      thread = conversation.reload.communication_thread
      key = SecureRandom.uuid
      url = "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/conversations"
      params = { conversation_ids: [conversation.display_id], request_key: key }
      delete url, params: params, headers: admin_headers, as: :json
      run_id = response.parsed_body.fetch('operation_id')
      run = account.bulk_action_runs.find(run_id)
      Conversations::DeletionJob.perform_now(run_id)
      expect(run.reload).to have_attributes(status: 'completed', processed_count: 1, failed_count: 0)
      expect(Conversation.exists?(conversation.id)).to be(false)
      expect(CommunicationThread.exists?(thread.id)).to be(false)
      expect do
        delete url, params: params, headers: admin_headers, as: :json
      end.not_to have_enqueued_job(Conversations::DeletionJob)
      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body['operation_id']).to eq(run_id)
    end

    it 'queues deletion only for selected linked child conversations' do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(:conversation, account: account, contact: contact, inbox: second_inbox, contact_inbox: second_contact_inbox)
      thread = first_conversation.reload.communication_thread
      allow(Conversations::DeletionJob).to receive(:perform_later).and_return(instance_double(Conversations::DeletionJob))

      delete "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/conversations",
             params: { conversation_ids: [second_conversation.display_id] },
             headers: admin_headers,
             as: :json

      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body['accepted_conversation_ids']).to eq([second_conversation.display_id])
      expect(response.parsed_body).not_to have_key('deleted_conversation_ids')
      run = account.bulk_action_runs.find(response.parsed_body.fetch('operation_id'))
      expect(run.metadata['targets'].map { |target| target['record_id'] }).to eq([second_conversation.id])
      expect(Conversations::DeletionJob).to have_received(:perform_later).with(run.id, anything).once
      expect(Conversation.exists?(first_conversation.id)).to be(true)
      expect(Conversation.exists?(second_conversation.id)).to be(true)
    end

    it 'rejects a selected conversation id outside the communication thread' do
      thread_conversation = create(:conversation, account: account)
      unrelated_conversation = create(:conversation, account: account)
      thread = thread_conversation.reload.communication_thread
      allow(DeleteObjectJob).to receive(:perform_later)

      delete "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/conversations",
             params: { conversation_ids: [unrelated_conversation.display_id] },
             headers: admin_headers,
             as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('Invalid communication thread conversation_ids')
      expect(DeleteObjectJob).not_to have_received(:perform_later)
    end

    it 'requires conversation delete permission for accessible linked channels' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread
      allow(DeleteObjectJob).to receive(:perform_later)

      delete "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/conversations",
             params: { conversation_ids: [conversation.display_id] },
             headers: headers,
             as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(DeleteObjectJob).not_to have_received(:perform_later)
    end
  end

  describe 'PATCH /api/v1/accounts/:account_id/communication_threads/:id' do
    it 'updates status, priority, assignee and team on accessible child conversations' do
      team = create(:team, account: account)
      create(:team_member, user: agent, team: team)
      assignee = create(:user, account: account)
      create(:team_member, user: assignee, team: team)
      conversation = create(:conversation, account: account, status: :open, priority: :low)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      patch "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
            params: { status: 'pending', priority: 'urgent', assignee_id: assignee.id, team_id: team.id },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:success)
      body = JSON.parse(response.body, symbolize_names: true)
      expect(body).to include(status: 'pending', priority: 'urgent', assignee_id: assignee.id, team_id: team.id)
      expect(conversation.reload).to have_attributes(status: 'pending', priority: 'urgent', assignee_id: assignee.id, team_id: team.id)
    end

    it 'pins and unpins the thread by syncing child conversation custom attributes', :aggregate_failures do
      contact = create(:contact, :with_email, account: account)
      first_conversation = create(:conversation, account: account, contact: contact)
      second_inbox = create(:inbox, account: account)
      second_contact_inbox = create(:contact_inbox, contact: contact, inbox: second_inbox)
      second_conversation = create(:conversation, account: account, contact: contact, inbox: second_inbox, contact_inbox: second_contact_inbox)
      create(:inbox_member, user: agent, inbox: first_conversation.inbox)
      create(:inbox_member, user: agent, inbox: second_inbox)
      thread = first_conversation.reload.communication_thread

      patch "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
            params: { custom_attributes: { pinned: true } },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('custom_attributes', 'pinned')).to be(true)
      expect(first_conversation.reload.custom_attributes['pinned']).to be(true)
      expect(second_conversation.reload.custom_attributes['pinned']).to be(true)

      patch "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
            params: { destroy_custom_attributes: ['pinned'] },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['custom_attributes']).not_to have_key('pinned')
      expect(first_conversation.reload.custom_attributes).not_to have_key('pinned')
      expect(second_conversation.reload.custom_attributes).not_to have_key('pinned')
    end

    it 'rejects updates when the agent cannot access every linked channel' do
      contact = create(:contact, :with_email, account: account)
      # A thread keeps one open dialog, so the channel the agent cannot access is a resolved conversation.
      inaccessible_conversation = create(:conversation, account: account, contact: contact, status: :resolved)
      accessible_conversation = create(:conversation, account: account, contact: contact, status: :open)
      create(:inbox_member, user: agent, inbox: accessible_conversation.inbox)
      InboxMember.where(user: agent, inbox: inaccessible_conversation.inbox).delete_all
      thread = accessible_conversation.reload.communication_thread

      patch "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
            params: { status: 'resolved' },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('without access to all linked channels')
      expect(accessible_conversation.reload).to be_open
      expect(inaccessible_conversation.reload).to be_resolved
      expect(thread.reload).to be_open
    end

    it 'rejects an unknown assignee type' do
      conversation = create(:conversation, account: account)
      create(:inbox_member, user: agent, inbox: conversation.inbox)
      thread = conversation.reload.communication_thread

      patch "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}",
            params: { assignee_id: -1, assignee_type: 'AgentBot' },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('Invalid communication thread assignee_type')
    end
  end

  describe 'MetaAdReferral resolution across multi-channel threads' do
    let(:ad_contact) { create(:contact, :with_email, account: account) }
    let(:whatsapp_inbox) { create(:inbox, account: account) }
    let(:voice_inbox) { create(:inbox, account: account) }
    let(:hidden_inbox) { create(:inbox, account: account) }
    let!(:whatsapp_conv) do
      create(:conversation, account: account, inbox: whatsapp_inbox, contact: ad_contact,
                            contact_inbox: create(:contact_inbox, contact: ad_contact, inbox: whatsapp_inbox),
                            status: :resolved).tap { |conv| conv.update_labels('первичка') }
    end
    let!(:hidden_conv) do
      create(:conversation, account: account, inbox: hidden_inbox, contact: ad_contact,
                            contact_inbox: create(:contact_inbox, contact: ad_contact, inbox: hidden_inbox), status: :resolved)
    end
    let!(:voice_conv) do
      create(:conversation, account: account, inbox: voice_inbox, contact: ad_contact,
                            contact_inbox: create(:contact_inbox, contact: ad_contact, inbox: voice_inbox), status: :open)
    end
    let!(:latest_accessible_referral) do
      MetaAdReferral.create!(account: account, inbox: whatsapp_inbox, contact: ad_contact, conversation: whatsapp_conv,
                             communication_thread_id: nil, provider: 'whatsapp', attribution_type: 'ctwa_ad',
                             provider_message_id: 'older-wa-ad', source_url: 'https://fb.me/older-ad', received_at: 2.days.ago)
      MetaAdReferral.create!(account: account, inbox: whatsapp_inbox, contact: ad_contact, conversation: whatsapp_conv,
                             communication_thread_id: nil, provider: 'whatsapp', attribution_type: 'ctwa_ad',
                             provider_message_id: 'latest-wa-ad', source_url: 'https://fb.me/latest-ad',
                             headline: 'Latest WhatsApp Ad', received_at: 1.day.ago)
    end

    before do
      create(:inbox_member, user: agent, inbox: whatsapp_inbox)
      create(:inbox_member, user: agent, inbox: voice_inbox)
      InboxMember.where(user: agent, inbox: hidden_inbox).delete_all
      MetaAdReferral.create!(account: account, inbox: hidden_inbox, contact: ad_contact, conversation: hidden_conv,
                             communication_thread_id: nil, provider: 'instagram', attribution_type: 'ig_ad',
                             provider_message_id: 'hidden-ig-ad', source_url: 'https://instagram.com/p/hidden', received_at: 1.hour.ago)
    end

    it 'returns the latest accessible MetaAdReferral on index, show, and filter when Voice is latest', :aggregate_failures do
      thread = voice_conv.reload.communication_thread
      expect(latest_accessible_referral.reload.communication_thread_id).to be_nil

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { labels: ['первичка'], status: 'open', assignee_type: 'all' }, headers: headers
      expect(response).to have_http_status(:success)
      list_payload = response.parsed_body.dig('data', 'payload')
      expect(list_payload.pluck('id')).to eq([thread.display_id])
      expect(list_payload.first.dig('meta', 'meta_ad_referral')).to include(
        'id' => latest_accessible_referral.id, 'source_url' => 'https://fb.me/latest-ad',
        'conversation_id' => whatsapp_conv.display_id, 'communication_thread_id' => thread.display_id
      )

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers
      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('meta', 'meta_ad_referral', 'id')).to eq(latest_accessible_referral.id)

      post "/api/v1/accounts/#{account.id}/communication_threads/filter",
           params: { payload: [
             { attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: 'AND' },
             { attribute_key: 'labels', filter_operator: 'equal_to', values: ['первичка'], query_operator: nil }
           ] }, headers: headers, as: :json
      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'payload').first.dig('meta', 'meta_ad_referral', 'id')).to eq(latest_accessible_referral.id)
    end
  end

  describe 'channels_complete contract' do
    it 'marks show and messages as channels_complete true and index as channels_complete false', :aggregate_failures do
      inbox = create(:inbox, account: account)
      create(:inbox_member, user: agent, inbox: inbox)
      conversation = create(:conversation, account: account, inbox: inbox)
      thread = conversation.reload.communication_thread

      get "/api/v1/accounts/#{account.id}/communication_threads",
          params: { status: 'open', assignee_type: 'all' }, headers: headers
      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('data', 'payload').first['channels_complete']).to be(false)

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers
      expect(response).to have_http_status(:success)
      expect(response.parsed_body['channels_complete']).to be(true)

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages", headers: headers
      expect(response).to have_http_status(:success)
      expect(response.parsed_body.dig('meta', 'channels_complete')).to be(true)
    end
  end
end
