require 'rails_helper'

RSpec.describe 'CRM Deal Activity API', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:deal_path) { "/api/v1/accounts/#{account.id}/crm/deals" }

  before do
    account.enable_features!('crm_deals')
    Crm::Bootstrap::AccountService.new(account: account).perform
  end

  it 'returns canonical workspace timezone for lists and deep-linked deals' do
    account.update!(settings: account.settings.merge('reporting_timezone' => 'Eastern Time (US & Canada)'))
    deal = create(:crm_deal, account: account)

    [deal_path, "#{deal_path}/#{deal.id}"].each do |path|
      get path, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('meta', 'workspace_timezone')).to eq('America/New_York')
    end
  end

  it 'creates, updates, lists, and soft-deletes deal comments' do
    deal = create(:crm_deal, account: account, company: create(:company, account: account))
    comments_path = "#{deal_path}/#{deal.id}/comments"

    post comments_path, params: { body: 'Need pricing approval' }, headers: headers, as: :json

    expect(response).to have_http_status(:created)
    comment_id = response.parsed_body.dig('payload', 'id')

    patch "#{comments_path}/#{comment_id}",
          params: { body: 'Need pricing approval from finance' },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'body')).to eq('Need pricing approval from finance')

    get comments_path, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('meta', 'count')).to eq(1)

    delete "#{comments_path}/#{comment_id}", headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(deal.comments.find(comment_id).deleted_at).to be_present
  end

  it 'returns timeline items with events, comments, and only permission-scoped conversations' do
    pipeline = account.crm_pipelines.find_by!(code: 'sales_pipeline')
    stage = pipeline.stages.find_by!(code: 'new')
    agent = create(:user, account: account, role: :agent)
    custom_role = create(
      :custom_role,
      account: account,
      permissions: %w[crm_deal_view conversation_participating_manage]
    )
    agent.account_users.find_by(account: account).update!(custom_role: custom_role)
    allowed_inbox = create(:inbox, account: account, channel: create(:channel_widget, account: account))
    blocked_inbox = create(:inbox, account: account, channel: create(:channel_widget, account: account))
    create(:inbox_member, inbox: allowed_inbox, user: agent)

    contact = create(:contact, :with_email, account: account)
    hidden_contact = create(:contact, :with_email, account: account)
    originating_conversation = create(
      :conversation,
      account: account,
      contact: contact,
      inbox: allowed_inbox,
      assignee: agent
    )
    hidden_conversation = create(:conversation, account: account, contact: hidden_contact, inbox: blocked_inbox)
    deal = create(
      :crm_deal,
      account: account,
      pipeline: pipeline,
      stage: stage,
      company: create(:company, account: account),
      originating_conversation: originating_conversation
    )
    create(:crm_deal_contact, account: account, deal: deal, contact: contact, primary: true)
    create(:crm_deal_contact, account: account, deal: deal, contact: hidden_contact)
    create(:crm_comment, account: account, commentable: deal, user: administrator, body: 'Left voicemail')
    create(:crm_event, account: account, eventable: deal, actor: administrator, event_type: 'deal_follow_up_scheduled')

    get "#{deal_path}/#{deal.id}/timeline",
        headers: agent.create_new_auth_token,
        as: :json

    expect(response).to have_http_status(:ok)

    payload = response.parsed_body.fetch('payload')
    item_types = payload.map { |item| item['item_type'] }
    conversation_ids = payload
                       .select { |item| item['item_type'] == 'conversation' }
                       .map { |item| item.dig('payload', 'id') }

    expect(item_types).to include('event', 'comment', 'conversation')
    expect(conversation_ids).to include(originating_conversation.id)
    expect(conversation_ids).not_to include(hidden_conversation.id)
  end

  it 'serializes deal event actors and preloads them without N+1 queries' do
    deal = create(:crm_deal, account: account, company: create(:company, account: account))
    actors = Array.new(4) do |index|
      create(:user, account: account, name: "Deal Actor #{index}", email: "deal-actor-#{index}@example.test")
    end
    actors.each do |actor|
      create(:crm_event, account: account, eventable: deal, actor: actor, event_type: 'deal_updated')
    end
    create(:crm_event, account: account, eventable: deal, actor: nil, actor_kind: 'System', event_type: 'deal_waiting_cleared')

    auth_headers = headers
    actor_ids = actors.map(&:id)
    user_queries = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      next unless sql.match?(/\ASELECT "users"\.\* FROM "users" WHERE "users"\."id" (?:IN |= )/)
      next unless payload[:binds].any? { |bind| bind.name == 'id' && actor_ids.include?(bind.value_for_database) }

      user_queries << sql
    end

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get "#{deal_path}/#{deal.id}/timeline", headers: auth_headers, as: :json
    end

    expect(response).to have_http_status(:ok)
    events = response.parsed_body.fetch('payload').select { |item| item['item_type'] == 'event' }
    actor_names = events.map { |item| item.dig('payload', 'actor', 'name') }
    expect(actor_names).to include('Deal Actor 0', 'Deal Actor 1', 'Deal Actor 2', 'Deal Actor 3', nil)
    expect(user_queries.size).to eq(1)
  end
end
