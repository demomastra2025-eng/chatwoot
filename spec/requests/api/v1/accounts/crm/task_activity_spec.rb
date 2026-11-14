require 'rails_helper'

RSpec.describe 'CRM Task Activity API', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:task_path) { "/api/v1/accounts/#{account.id}/crm/tasks" }

  before do
    account.enable_features!('crm_tasks')
    Crm::Bootstrap::AccountService.new(account: account).perform
  end

  it 'creates, updates, lists, and soft-deletes task comments' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))
    comments_path = "#{task_path}/#{task.id}/comments"

    post comments_path, params: { body: 'Waiting for callback' }, headers: headers, as: :json

    expect(response).to have_http_status(:created)
    comment_id = response.parsed_body.dig('payload', 'id')

    patch "#{comments_path}/#{comment_id}",
          params: { body: 'Waiting for callback after 16:00' },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'body')).to eq('Waiting for callback after 16:00')

    get comments_path, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('meta', 'count')).to eq(1)

    delete "#{comments_path}/#{comment_id}", headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(task.comments.find(comment_id).deleted_at).to be_present
  end

  it 'returns task timeline items without conversation payloads' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))
    create(:crm_comment, account: account, commentable: task, user: administrator, body: 'Escalated to senior agent')
    create(:crm_event, account: account, eventable: task, actor: administrator, event_type: 'task_reopened')

    get "#{task_path}/#{task.id}/timeline", headers: headers, as: :json

    expect(response).to have_http_status(:ok)

    item_types = response.parsed_body.fetch('payload').map { |item| item['item_type'] }
    expect(item_types).to include('event', 'comment')
    expect(item_types).not_to include('conversation')
  end

  it 'returns the originating conversation in task timeline when permitted' do
    custom_role = create(:custom_role, account: account, permissions: %w[crm_task_view conversation_manage])
    custom_role_user = create(:user, account: account, role: :agent)
    custom_role_user.account_users.find_by(account: account).update!(custom_role: custom_role)
    contact = create(:contact, account: account)
    conversation = create(:conversation, account: account, contact: contact)
    create(:inbox_member, user: custom_role_user, inbox: conversation.inbox)
    task = create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      originating_conversation: conversation
    )

    get "#{task_path}/#{task.id}/timeline",
        headers: custom_role_user.create_new_auth_token,
        as: :json

    expect(response).to have_http_status(:ok)
    conversation_payload = response.parsed_body.fetch('payload').find do |item|
      item['item_type'] == 'conversation'
    end

    expect(conversation_payload.dig('payload', 'id')).to eq(conversation.id)
  end

  it 'serializes event actor details and preloads actors without N+1 queries' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))
    actors = Array.new(4) do |index|
      create(:user, account: account, name: "Actor #{index}", email: "task-actor-#{index}@example.test")
    end
    actors.each_with_index do |actor, index|
      create(
        :crm_event,
        account: account,
        eventable: task,
        actor: actor,
        event_type: index.even? ? 'task_completed' : 'task_reopened',
        created_at: (index + 1).minutes.ago
      )
    end
    create(:crm_event, account: account, eventable: task, actor: nil, actor_kind: 'System', event_type: 'task_updated')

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
      get "#{task_path}/#{task.id}/timeline", headers: auth_headers, as: :json
    end

    expect(response).to have_http_status(:ok)
    events = response.parsed_body.fetch('payload').select { |item| item['item_type'] == 'event' }
    actor_names = events.map { |item| item.dig('payload', 'actor', 'name') }
    expect(actor_names).to include('Actor 0', 'Actor 1', 'Actor 2', 'Actor 3', nil)
    expect(user_queries.size).to eq(1)
  end

  it 'hides historical foreign actors in task detail and timeline responses' do
    foreign_actor = create(:user, account: create(:account), name: 'Foreign verifier', email: 'foreign-verifier@example.test')
    task = create(:crm_task, account: account)
    event = create(:crm_event, account: account, eventable: task, actor: administrator)
    # rubocop:disable Rails/SkipsModelValidations -- Reproduces historical cross-account references.
    task.update_columns(completed_by_id: foreign_actor.id, cancelled_by_id: foreign_actor.id)
    allow(event).to receive(:readonly?).and_return(false)
    event.update_columns(actor_id: foreign_actor.id)
    # rubocop:enable Rails/SkipsModelValidations

    get "#{task_path}/#{task.id}", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('payload')).to include('completed_by' => nil, 'cancelled_by' => nil)
    expect(response.body).not_to include(foreign_actor.name, foreign_actor.email)

    get "#{task_path}/#{task.id}/timeline", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    events = response.parsed_body.fetch('payload').select { |item| item['item_type'] == 'event' }
    expect(events.find { |item| item.dig('payload', 'id') == event.id }.dig('payload', 'actor')).to be_nil
    expect(response.body).not_to include(foreign_actor.name, foreign_actor.email)
  end

  it 'batch loads actor memberships for one versus five tasks and timeline events' do
    foreign_account = create(:account)
    tasks = Array.new(5) do |index|
      member = create(:user, account: account)
      foreign_actor = create(:user, account: foreign_account)
      task = create(:crm_task, account: account, completed_by: member)
      event = create(:crm_event, account: account, eventable: task, actor: member)
      # rubocop:disable Rails/SkipsModelValidations -- Reproduces historical cross-account references.
      task.update_columns(cancelled_by_id: foreign_actor.id)
      allow(event).to receive(:readonly?).and_return(false)
      event.update_columns(actor_id: foreign_actor.id) if index.odd?
      # rubocop:enable Rails/SkipsModelValidations
      task
    end

    administrator
    task_counts = [1, 5].map do |size|
      actor_query_count do
        scope = account.crm_tasks.where(id: tasks.first(size).map(&:id))
        records = Crm::Tasks::ListOrderService.new(scope: scope, params: {}).perform
        payloads = records.map { |task| Crm::PayloadBuilder.task(task) }
        expect(payloads.map { |payload| payload[:completed_by] }).to all(be_present)
        expect(payloads.map { |payload| payload[:cancelled_by] }).to all(be_nil)
      end
    end
    event_counts = [1, 5].map do |size|
      actor_query_count do
        tasks.first(size).drop(1).each { |task| task.events.update_all(eventable_id: tasks.first.id) } # rubocop:disable Rails/SkipsModelValidations
        result = Crm::Timelines::TaskService.new(account: account, task: tasks.first.reload, actor: administrator).perform
        events = result.fetch(:items).select { |item| item[:item_type] == 'event' }
        expect(events.size).to eq(size)
        expect(events.count { |item| item.dig(:payload, :actor).nil? }).to eq(size / 2)
      end
    end
    expect(task_counts).to eq([2, 2])
    expect(event_counts).to eq([3, 3])
  end

  def actor_query_count(&)
    queries = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      queries << sql if sql.match?(/SELECT .* FROM "(?:users|account_users)"/)
    end
    ActiveRecord::Base.uncached do
      ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record', &)
    end
    queries.size
  end
end
