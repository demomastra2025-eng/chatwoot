require 'rails_helper'

RSpec.describe 'CRM Tasks Runtime API', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:path) { "/api/v1/accounts/#{account.id}/crm/tasks" }

  before do
    account.enable_features!('crm_deals')
    account.enable_features!('crm_tasks')
    Crm::Bootstrap::AccountService.new(account: account).perform
  end

  it 'serializes completed_by and cancelled_by on task list and detail without N+1 queries' do
    done_status = account.crm_task_statuses.find_by!(category: 'done')
    cancelled_status = account.crm_task_statuses.find_by!(category: 'cancelled')
    completers = Array.new(3) do |index|
      create(:user, account: account, name: "Completer #{index}", email: "completer-#{index}@example.test")
    end
    cancellers = Array.new(3) do |index|
      create(:user, account: account, name: "Canceller #{index}", email: "canceller-#{index}@example.test")
    end

    completed_tasks = completers.map do |user|
      create(:crm_task, account: account, status: done_status, completed_at: Time.current, completed_by: user)
    end
    cancelled_tasks = cancellers.map do |user|
      create(:crm_task, account: account, status: cancelled_status, cancelled_at: Time.current, cancelled_by: user,
                        cancellation_reason: 'Duplicate task')
    end

    actor_ids = (completers + cancellers).map(&:id)
    user_queries = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      next unless sql.match?(/SELECT .* FROM "users"/)
      next unless payload[:binds].map(&:value_for_database).intersect?(actor_ids)

      user_queries << sql
    end

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get path, params: { task_state: 'all' }, headers: headers, as: :json
    end

    expect(response).to have_http_status(:ok)
    payload_by_id = response.parsed_body.fetch('payload').index_by { |item| item['id'] }
    expect(payload_by_id.dig(completed_tasks.first.id, 'completed_by')).to include(
      'id' => completers.first.id,
      'name' => 'Completer 0'
    )
    expect(payload_by_id.dig(cancelled_tasks.first.id, 'cancelled_by')).to include(
      'id' => cancellers.first.id,
      'name' => 'Canceller 0'
    )
    expect(user_queries.size).to be <= 2

    get "#{path}/#{completed_tasks.first.id}", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'completed_by')).to include(
      'id' => completers.first.id,
      'name' => 'Completer 0'
    )
  end

  it 'returns the authorized origin in detail when 50 newer events fill the timeline window' do
    conversation = create(:conversation, account: account, last_activity_at: 1.day.ago)
    conversation.update!(display_id: conversation.id + 100_000)
    task = create(:crm_task, account: account, originating_conversation: conversation)
    create_list(:crm_event, 50, account: account, actor: administrator, eventable: task, event_type: 'task_updated')

    get "#{path}/#{task.id}/timeline", params: { limit: 50 }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('payload')).not_to include(hash_including('item_type' => 'conversation'))

    get "#{path}/#{task.id}", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'originating_conversation')).to eq(
      'id' => conversation.id, 'display_id' => conversation.display_id, 'account_id' => account.id
    )
  end

  it 'does not resolve per-card conversation references for the task index' do
    conversation = create(:conversation, account: account)
    create_list(:crm_task, 5, account: account, originating_conversation: conversation)
    origin_queries = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      origin_queries << payload[:sql] if payload[:sql].to_s.match?(/SELECT .* FROM "conversations"/)
    end

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get path, headers: headers, as: :json
    end

    expect(response).to have_http_status(:ok)
    expect(origin_queries).to be_empty
    expect(response.parsed_body.fetch('payload').pluck('originating_conversation')).to all(be_nil)
  end

  it 'lists only tasks linked to the requested contact through a dialog or deal' do
    contact = create(:contact, :with_email, account: account)
    other_contact = create(:contact, :with_email, account: account)
    conversation = create(:conversation, account: account, contact: contact)
    other_conversation = create(:conversation, account: account, contact: other_contact)
    dialog_task = create(:crm_task, account: account, originating_conversation: conversation)
    other_task = create(:crm_task, account: account, originating_conversation: other_conversation)
    deal = create(:crm_deal, account: account)
    create(:crm_deal_contact, account: account, deal: deal, contact: contact)
    deal_task = create(:crm_task, account: account, deal: deal, context_kind: 'sales')

    get path, params: { contact_id: contact.id }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    ids = response.parsed_body.fetch('payload').pluck('id')
    expect(ids).to contain_exactly(dialog_task.id, deal_task.id)
    expect(ids).not_to include(other_task.id)
  end

  it 'reads an old-writer row through the canonical catalog snapshot without writing on show' do
    task_type = account.crm_task_types.find_by!(code: 'call')
    task_outcome = task_type.outcomes.find_by!(code: 'answered')
    task = create(:crm_task, account: account, activity_type: 'call', outcome: 'answered')
    # rubocop:disable Rails/SkipsModelValidations -- Simulates a mixed-version writer against the expand schema.
    task.update_columns(task_type_id: task_type.id, task_outcome_id: nil, context_kind: nil, position: 0)
    # rubocop:enable Rails/SkipsModelValidations
    writes = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      writes << sql if sql.match?(/\A(?:INSERT|UPDATE|DELETE) /) &&
                       sql.match?(/"crm_(?:tasks|task_types|task_outcomes)"/)
    end

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get "#{path}/#{task.id}", headers: headers, as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(writes).to be_empty
    expect(payload).to include(
      'context_kind' => 'personal',
      'task_type_id' => task_type.id,
      'task_outcome_id' => task_outcome.id,
      'outcome' => 'answered',
      'position' => 0
    )
    expect(task.reload).to have_attributes(task_type_id: task_type.id, task_outcome_id: nil, context_kind: nil, position: 0)

    post "#{path}/#{task.id}/assign",
         params: { assignee_id: administrator.id, lock_version: task.lock_version },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(task.reload).to have_attributes(assignee_id: administrator.id, position: 0)
  end

  it 'reads a task with only its required type before the remaining catalogs exist and can assign it with position zero' do
    empty_account = create(:account)
    empty_account.enable_features!('crm_tasks')
    empty_actor = create(:user, :administrator, account: empty_account)
    status = create(:crm_task_status, account: empty_account, code: 'legacy-open', default: true)
    task_type = create(:crm_task_type, account: empty_account, code: 'call')
    now = Time.current
    # rubocop:disable Rails/SkipsModelValidations -- Simulates a pre-catalog SQL writer.
    task_id = Crm::Task.insert_all!([{
                                      account_id: empty_account.id,
                                      status_id: status.id,
                                      title: 'First task from old writer',
                                      activity_type: 'call',
                                      context_kind: nil,
                                      task_type_id: task_type.id,
                                      task_outcome_id: nil,
                                      position: 0,
                                      created_at: now,
                                      updated_at: now
                                    }]).rows.first.first
    # rubocop:enable Rails/SkipsModelValidations
    empty_path = "/api/v1/accounts/#{empty_account.id}/crm/tasks"
    empty_actor_headers = empty_actor.create_new_auth_token

    get "#{empty_path}/#{task_id}", headers: empty_actor_headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']['task_type']).to include(
      'id' => task_type.id,
      'code' => 'call'
    )
    expect(response.parsed_body['payload']['position']).to eq(0)

    post "#{empty_path}/#{task_id}/assign",
         params: { assignee_id: empty_actor.id, lock_version: 0 },
         headers: empty_actor_headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'assignee_id' => empty_actor.id,
      'position' => 0
    )
    expect(empty_account.crm_task_types).to exist
  end

  it 'creates task activity types and outcomes for CRM task workflows' do
    post path,
         params: {
           activity_type: 'meeting',
           outcome: 'held',
           outcome_note: 'Client joined and approved next step',
           title: 'Client meeting'
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    payload = response.parsed_body.fetch('payload')
    expect(payload['activity_type']).to eq('meeting')
    expect(payload['outcome']).to eq('held')
    expect(payload['outcome_note']).to eq('Client joined and approved next step')

    created_task = account.crm_tasks.find(payload['id'])
    expect(created_task.activity_type).to eq('meeting')
    expect(created_task.outcome).to eq('held')
    expect(created_task.outcome_note).to eq('Client joined and approved next step')
  end

  it 'rejects task outcome details through generic update' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))

    patch "#{path}/#{task.id}",
          params: {
            lock_version: task.lock_version,
            outcome: 'not_done',
            outcome_note: 'Customer asked to postpone until next week'
          },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('TASK_COMMAND_REQUIRED')
    expect(response.parsed_body.dig('details', 'fields')).to contain_exactly('outcome', 'outcome_note')
    expect(task.reload).to have_attributes(outcome: nil, outcome_note: nil)
  end

  it 'rejects status transitions through generic update' do
    todo_status = account.crm_task_statuses.find_by!(code: 'todo')
    done_status = account.crm_task_statuses.find_by!(code: 'done')
    task = create(:crm_task, account: account, status: todo_status)

    patch "#{path}/#{task.id}",
          params: { status_id: done_status.id },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('TASK_COMMAND_REQUIRED')
    expect(response.parsed_body.dig('details', 'fields')).to contain_exactly('status_id')
    expect(task.reload.status_id).to eq(todo_status.id)
  end

  it 'uses the reporting timezone for new all-day tasks and overdue buckets' do
    account.update!(reporting_timezone: 'America/Los_Angeles')
    status = account.crm_task_statuses.find_by!(code: 'todo')
    old_task = create(:crm_task, account: account, status: status, all_day: true, due_on: Date.new(2026, 10, 2))

    post path,
         params: { all_day: true, due_on: '2026-10-03', title: 'Today in the account timezone' },
         headers: headers,
         as: :json

    created_task = account.crm_tasks.find(response.parsed_body.dig('payload', 'id'))
    expect(response).to have_http_status(:created)
    expect(created_task).to have_attributes(all_day: true, due_on: Date.new(2026, 10, 3), schedule_timezone: 'America/Los_Angeles')

    get path,
        params: { time_bucket: 'overdue', as_of: '2026-10-04T06:30:00Z' },
        headers: headers,
        as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].pluck('id')).to contain_exactly(old_task.id)
  end

  it 'creates a date-only all-day task deadline' do
    post path,
         params: {
           all_day: true,
           due_on: '2026-09-04',
           schedule_timezone: 'Asia/Almaty',
           start_at: '2026-09-04T09:00:00+02:00',
           title: 'Prepare tomorrow report'
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    payload = response.parsed_body.fetch('payload')
    task = account.crm_tasks.find(response.parsed_body.dig('payload', 'id'))
    expect(payload.slice('all_day', 'due_at', 'due_on', 'schedule_timezone')).to eq(
      'all_day' => true,
      'due_at' => nil,
      'due_on' => '2026-09-04',
      'schedule_timezone' => 'Asia/Almaty'
    )
    expect(task.attributes.slice('all_day', 'due_at', 'due_on', 'start_at')).to eq(
      'all_day' => true,
      'due_at' => nil,
      'due_on' => Date.new(2026, 9, 4),
      'start_at' => nil
    )
  end

  it 'converts an all-day task into a timed task deadline' do
    task = create(
      :crm_task,
      account: account,
      all_day: true,
      due_on: Date.new(2026, 9, 4),
      schedule_timezone: 'Asia/Almaty'
    )

    patch "#{path}/#{task.id}",
          params: {
            all_day: false,
            due_at: '2026-09-04T15:30:00+02:00',
            lock_version: task.lock_version
          },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'all_day')).to be(false)
    expect(task.reload).not_to be_all_day
    expect(task.due_on).to be_nil
    expect(task.due_at).to eq(Time.iso8601('2026-09-04T13:30:00Z'))
  end

  it 'converts legacy all-day due_at input without storing a synthetic timestamp' do
    post path,
         params: {
           all_day: true,
           due_at: '2026-09-03T23:30:00Z',
           schedule_timezone: 'Asia/Almaty',
           title: 'Legacy all-day request'
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    task = account.crm_tasks.find(response.parsed_body.dig('payload', 'id'))
    expect(task.due_on).to eq(Date.new(2026, 9, 4))
    expect(task.due_at).to be_nil
  end

  it 'updates a deadline when a legacy creator no longer belongs to the account' do
    creator = create(:user, account: account)
    task = create(:crm_task, account: account, creator: creator)
    account.account_users.find_by!(user: creator).destroy!

    patch "#{path}/#{task.id}",
          params: {
            all_day: true,
            due_on: '2026-09-04',
            lock_version: task.lock_version,
            start_at: nil
          },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'all_day')).to be(true)
    expect(task.reload.start_at).to be_nil
  end

  it 'filters tasks by activity type and outcome' do
    status = account.crm_task_statuses.find_by!(code: 'todo')
    matching_task = create(
      :crm_task,
      account: account,
      status: status,
      activity_type: 'meeting',
      outcome: 'no_show'
    )
    create(
      :crm_task,
      account: account,
      status: status,
      activity_type: 'call',
      outcome: 'no_answer'
    )

    get path,
        params: { activity_type: 'meeting', outcome: 'no_show' },
        headers: headers,
        as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].map { |task| task['id'] }).to eq([matching_task.id])
  end

  it 'filters timed and date-only deadlines through the same due range' do
    status = account.crm_task_statuses.find_by!(code: 'todo')
    date_only_task = create(
      :crm_task,
      account: account,
      status: status,
      all_day: true,
      due_on: Date.new(2026, 9, 4)
    )
    timed_task = create(
      :crm_task,
      account: account,
      status: status,
      due_at: Time.iso8601('2026-09-04T08:00:00Z')
    )
    create(:crm_task, account: account, status: status, all_day: true, due_on: Date.new(2026, 9, 5))

    get path,
        params: {
          due_from: '2026-09-04T00:00:00+05:00',
          due_to: '2026-09-05T00:00:00+05:00'
        },
        headers: headers,
        as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].pluck('id')).to contain_exactly(date_only_task.id, timed_task.id)
  end

  it 'creates a deal task and defaults assignee/team from the deal' do
    pipeline = account.crm_pipelines.find_by!(code: 'sales_pipeline')
    stage = pipeline.stages.find_by!(code: 'new')
    owner = create(:user, account: account, role: :agent)
    team = create(:team, account: account)
    create(:team_member, team: team, user: owner)
    company = create(:company, account: account)
    conversation = create(:conversation, account: account)
    deal = create(
      :crm_deal,
      account: account,
      pipeline: pipeline,
      stage: stage,
      owner: owner,
      team: team,
      company: company,
      originating_conversation: conversation
    )

    create(
      :crm_field_definition,
      account: account,
      entity_kind: 'task',
      key: 'follow_up_reason',
      label: 'Follow-up reason',
      field_type: 'text',
      default_value: 'documents',
      rules: { contexts: ['deal_task'] }
    )

    post path,
         params: {
           deal_id: deal.id,
           title: 'Send contract'
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig('payload', 'assignee_id')).to eq(owner.id)
    expect(response.parsed_body.dig('payload', 'context_kind')).to eq('sales')
    expect(response.parsed_body.dig('payload', 'team_id')).to eq(team.id)
    expect(response.parsed_body.dig('payload', 'originating_conversation_id')).to eq(conversation.id)
    expect(response.parsed_body.dig('payload', 'custom_attributes', 'follow_up_reason')).to eq('documents')
  end

  it 'creates a standalone task with originating conversation id' do
    conversation = create(:conversation, account: account)

    post path,
         params: {
           title: 'Call back from inbox',
           originating_conversation_id: conversation.id
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig('payload', 'context_kind')).to eq('personal')
    expect(response.parsed_body.dig('payload', 'originating_conversation_id')).to eq(conversation.id)
  end

  it 'rejects a sales task without a deal' do
    post path,
         params: { context_kind: 'sales', title: 'Orphan sales task' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include('code' => 'VALIDATION_ERROR')
    expect(response.parsed_body.dig('details', 'deal_id')).to eq(['is required for sales tasks'])
  end

  it 'filters tasks by their explicit context kind' do
    deal = create(:crm_deal, account: account)
    personal_task = create(:crm_task, account: account, context_kind: 'personal', deal: deal)
    create(:crm_task, account: account, context_kind: 'sales', deal: deal)

    get path, params: { context_kind: 'personal' }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].pluck('id')).to eq([personal_task.id])
  end

  it 'does not auto-assign an inactive default status to new tasks' do
    default_status = account.crm_task_statuses.find_by!(code: 'todo')
    default_status.update!(active: false, default: true)

    post path,
         params: {
           title: 'Fallback active status'
         },
         headers: headers,
         as: :json

    created_task = account.crm_tasks.find(response.parsed_body.dig('payload', 'id'))

    expect(response).to have_http_status(:created)
    expect(created_task.status_id).not_to eq(default_status.id)
    expect(created_task.status.active).to be(true)
  end

  it 'returns an existing task when create is retried with the same idempotency_key' do
    params = {
      title: 'Imported follow-up',
      idempotency_key: 'task-import-1'
    }

    post path, params: params, headers: headers, as: :json
    first_id = response.parsed_body.dig('payload', 'id')

    post path, params: params, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'id')).to eq(first_id)
  end

  it 'filters tasks by priority' do
    high_priority_task = create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      priority: 'high',
      title: 'Escalate renewal'
    )
    create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      priority: 'low',
      title: 'Send follow-up note'
    )

    get path, params: { priority: 'high' }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].map { |task| task['id'] }).to eq([high_priority_task.id])
  end

  it 'filters tasks by managed custom field values' do
    create(
      :crm_field_definition,
      account: account,
      entity_kind: 'task',
      key: 'resolution_note',
      label: 'Resolution note',
      field_type: 'text'
    )
    create(
      :crm_field_definition,
      account: account,
      entity_kind: 'task',
      key: 'task_tags',
      label: 'Task tags',
      field_type: 'multiselect',
      options: %w[VIP Docs]
    )

    matching_task = create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      custom_attributes: {
        'resolution_note' => 'Need urgent docs',
        'task_tags' => ['VIP']
      }
    )
    create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      custom_attributes: {
        'resolution_note' => 'Routine follow-up',
        'task_tags' => ['Docs']
      }
    )

    get path,
        params: {
          custom_attribute_filters: {
            resolution_note: { operator: 'contains', value: 'urgent' },
            task_tags: ['VIP']
          }
        },
        headers: headers,
        as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload'].map { |task| task['id'] }).to eq([matching_task.id])
  end

  it 'changes status to done and sets completed_at' do
    open_status = account.crm_task_statuses.find_by!(code: 'todo')
    done_status = account.crm_task_statuses.find_by!(code: 'done')
    task = create(:crm_task, account: account, status: open_status)

    post "#{path}/#{task.id}/change_status",
         params: {
           status_id: done_status.id,
           lock_version: task.lock_version,
           outcome: 'not_done',
           outcome_note: 'Client was unavailable; retry tomorrow'
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status_id')).to eq(done_status.id)
    expect(response.parsed_body.dig('payload', 'outcome')).to eq('not_done')
    expect(response.parsed_body.dig('payload', 'outcome_note')).to eq('Client was unavailable; retry tomorrow')
    expect(response.parsed_body.dig('payload', 'completed_at')).to be_present
    expect(task.reload.events.where(event_type: 'task_completed')).to exist
    expect(task).to have_attributes(completed_by_id: administrator.id, outcome_note: 'Client was unavailable; retry tomorrow')
  end

  it 'reorders tasks inside a status using board position' do
    status = account.crm_task_statuses.find_by!(code: 'todo')
    first_task = create(:crm_task, account: account, status: status)
    second_task = create(:crm_task, account: account, status: status)
    third_task = create(:crm_task, account: account, status: status)

    patch "#{path}/#{third_task.id}",
          params: {
            lock_version: third_task.lock_version,
            position: 1
          },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']['position']).to eq(1)
    expect(status.tasks.kept.order(:position, :id).pluck(:id)).to eq(
      [third_task.id, first_task.id, second_task.id]
    )
  end

  it 'allows plain agents to change task assignee' do
    agent = create(:user, account: account, role: :agent)
    next_assignee = create(:user, account: account, role: :agent)
    task = create(
      :crm_task,
      account: account,
      assignee: agent,
      status: account.crm_task_statuses.find_by!(code: 'todo')
    )

    patch "#{path}/#{task.id}",
          params: {
            assignee_id: next_assignee.id,
            lock_version: task.lock_version
          },
          headers: agent.create_new_auth_token,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'assignee_id')).to eq(next_assignee.id)
    expect(task.reload.assignee_id).to eq(next_assignee.id)
    expect(task.events.where(event_type: 'task_assigned')).to exist
  end

  it 'blocks moving a task to done when required custom fields are missing' do
    open_status = account.crm_task_statuses.find_by!(code: 'todo')
    done_status = account.crm_task_statuses.find_by!(code: 'done')
    create(
      :crm_field_definition,
      account: account,
      entity_kind: 'task',
      key: 'resolution_note',
      label: 'Resolution note',
      required: true
    )
    task = create(:crm_task, account: account, status: open_status)

    post "#{path}/#{task.id}/change_status",
         params: { status_id: done_status.id, lock_version: task.lock_version },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('TASK_STATUS_REQUIRES_FIELDS')
    expect(response.parsed_body['error']).to include('Resolution note')
    expect(response.parsed_body.dig('details', 'missing_fields')).to include(
      { 'key' => 'resolution_note', 'label' => 'Resolution note' }
    )
    expect(task.reload.status_id).to eq(open_status.id)
    expect(task.completed_at).to be_nil
  end

  it 'rejects unknown custom fields' do
    post path,
         params: {
           title: 'Invalid custom field',
           custom_attributes: { unsupported_key: 'value' }
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('VALIDATION_ERROR')
  end

  it 'archives and unarchives a task' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))

    post "#{path}/#{task.id}/archive",
         params: { lock_version: task.lock_version },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'archived_at')).to be_present

    post "#{path}/#{task.id}/unarchive",
         params: { lock_version: task.reload.lock_version },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'archived_at')).to be_nil
  end

  it 'archives an old-writer row after bootstrapping missing catalogs' do
    task = create(:crm_task, account: account, status: account.crm_task_statuses.find_by!(code: 'todo'))
    # rubocop:disable Rails/SkipsModelValidations -- Simulates a mixed-version writer against the expand schema.
    task.update_columns(context_kind: nil)
    # rubocop:enable Rails/SkipsModelValidations
    Crm::TaskOutcome.where(account: account).delete_all
    Crm::TaskType.where(account: account).where.not(id: task.task_type_id).delete_all

    post "#{path}/#{task.id}/archive",
         params: { lock_version: task.lock_version },
         headers: headers,
         as: :json

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['archived_at']).to be_present
    expect(payload['context_kind']).to eq('personal')
    expect(payload['task_type_id']).to eq(account.crm_task_types.find_by!(code: 'task').id)
    expect(task.reload).to have_attributes(context_kind: 'personal', task_type_id: payload['task_type_id'])
  end

  it 'drops custom field values when their field definition is deleted' do
    field_definition = create(
      :crm_field_definition,
      account: account,
      entity_kind: 'task',
      key: 'follow_up_reason',
      label: 'Follow-up reason'
    )
    task = create(
      :crm_task,
      account: account,
      status: account.crm_task_statuses.find_by!(code: 'todo'),
      custom_attributes: { 'follow_up_reason' => 'documents' }
    )

    delete "/api/v1/accounts/#{account.id}/crm/field_definitions/#{field_definition.id}",
           headers: headers,
           as: :json

    expect(response).to have_http_status(:no_content)

    patch "#{path}/#{task.id}",
          params: {
            title: 'Updated task title',
            lock_version: task.lock_version
          },
          headers: headers,
          as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'custom_attributes')).to eq({})
    expect(task.reload.custom_attributes).to eq({})
  end

  describe 'contact and appointment bindings' do
    let(:other_account) { create(:account) }
    let(:contact) { create(:contact, account: account, name: 'Aigerim') }
    let(:appointment) { create(:scheduling_appointment, account: account, contact: contact, client_name: 'Aigerim') }

    it 'creates and updates tasks with contact_id and appointment_id and returns color on task_type' do
      post path,
           params: {
             title: 'Confirm visit',
             activity_type: 'call',
             contact_id: contact.id,
             appointment_id: appointment.id
           },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:created)
      payload = response.parsed_body.fetch('payload')
      expect(payload).to include(
        'contact_id' => contact.id,
        'appointment_id' => appointment.id,
        'context_kind' => 'personal',
        'contact' => a_hash_including('id' => contact.id),
        'appointment' => a_hash_including('id' => appointment.id),
        'task_type' => a_hash_including('color' => '#D97706')
      )

      patch "#{path}/#{payload.fetch('id')}",
            params: {
              contact_id: nil,
              appointment_id: nil,
              lock_version: payload.fetch('lock_version')
            },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to include(
        'contact_id' => nil,
        'appointment_id' => nil
      )
    end

    it 'returns tasks linked directly via contact_id without deal or conversation and deduplicates overlaps' do
      direct_task = create(:crm_task, account: account, contact: contact, title: 'Direct contact task')
      deal = create(:crm_deal, account: account)
      create(:crm_deal_contact, account: account, deal: deal, contact: contact, primary: true)
      dual_task = create(:crm_task, account: account, deal: deal, contact: contact, title: 'Deal and contact task')
      other_contact = create(:contact, account: account)
      create(:crm_task, account: account, contact: other_contact, title: 'Other contact task')

      get path, params: { contact_id: contact.id }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      returned_ids = response.parsed_body.fetch('payload').map { |item| item.fetch('id') }
      expect(returned_ids).to contain_exactly(direct_task.id, dual_task.id)
    end

    it 'filters tasks by appointment_id' do
      linked = create(:crm_task, account: account, appointment: appointment, title: 'Prepare chart')
      create(:crm_task, account: account, title: 'Unrelated task')

      get path, params: { appointment_id: appointment.id }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload').map { |item| item.fetch('id') }).to eq([linked.id])
    end

    it 'rejects cross-account contact_id and appointment_id on write and filter' do
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account)

      post path,
           params: { title: 'Leak contact', contact_id: foreign_contact.id },
           headers: headers,
           as: :json
      expect(response).to have_http_status(:not_found)

      post path,
           params: { title: 'Leak appointment', appointment_id: foreign_appointment.id },
           headers: headers,
           as: :json
      expect(response).to have_http_status(:not_found)

      get path, params: { contact_id: foreign_contact.id }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)

      get path, params: { appointment_id: foreign_appointment.id }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it 'preserves explicit context_kind on PATCH with deal_id and rejects explicit blank context_kind on POST/PATCH' do
      deal = create(:crm_deal, account: account)
      task = create(:crm_task, account: account, context_kind: 'personal', title: 'Personal task')

      patch "#{path}/#{task.id}",
            params: {
              deal_id: deal.id,
              context_kind: 'personal',
              lock_version: task.lock_version
            },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to include(
        'deal_id' => deal.id,
        'context_kind' => 'personal'
      )

      patch "#{path}/#{task.id}",
            params: {
              deal_id: deal.id,
              lock_version: task.reload.lock_version
            },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('payload', 'context_kind')).to eq('sales')

      post path,
           params: { title: 'Blank context', context_kind: '' },
           headers: headers,
           as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch "#{path}/#{task.id}",
            params: { context_kind: '', lock_version: task.reload.lock_version },
            headers: headers,
            as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it 'scopes contact and appointment preload SQL queries by account_id on task list' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account, name: 'Foreign Contact Leak')
      foreign_appointment = create(
        :scheduling_appointment,
        account: other_account,
        contact: foreign_contact,
        client_name: 'Foreign Appointment Leak'
      )
      task = create(:crm_task, account: account, title: 'Inconsistent list links')
      task.update_columns(contact_id: foreign_contact.id, appointment_id: foreign_appointment.id) # rubocop:disable Rails/SkipsModelValidations

      queries = []
      callback = ->(*, event) { queries << event[:sql] if event[:name] != 'SCHEMA' && !event[:cached] }
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        get path, headers: headers, as: :json
      end

      expect(response).to have_http_status(:ok)
      entity_queries = queries.grep(/FROM "?(?:contacts|scheduling_appointments)"?/i)
      expect(entity_queries.size).to eq(2)
      expect(entity_queries).to all(match(/"account_id"\s*=\s*/i))
      listed = response.parsed_body.fetch('payload').find { |item| item['id'] == task.id }
      expect(listed).to include('contact_id' => nil, 'contact' => nil, 'appointment_id' => nil, 'appointment' => nil)
    end

    it 'scopes contact and appointment preload SQL queries by account_id on task show' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account, name: 'Foreign Contact Leak')
      foreign_appointment = create(
        :scheduling_appointment,
        account: other_account,
        contact: foreign_contact,
        client_name: 'Foreign Appointment Leak'
      )
      task = create(:crm_task, account: account, title: 'Inconsistent show links')
      task.update_columns(contact_id: foreign_contact.id, appointment_id: foreign_appointment.id) # rubocop:disable Rails/SkipsModelValidations

      queries = []
      callback = ->(*, event) { queries << event[:sql] if event[:name] != 'SCHEMA' && !event[:cached] }
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        get "#{path}/#{task.id}", headers: headers, as: :json
      end

      expect(response).to have_http_status(:ok)
      entity_queries = queries.grep(/FROM "?(?:contacts|scheduling_appointments)"?/i)
      expect(entity_queries.size).to eq(2)
      expect(entity_queries).to all(match(/"account_id"\s*=\s*/i))
      expect(response.parsed_body.fetch('payload')).to include(
        'contact_id' => nil,
        'contact' => nil,
        'appointment_id' => nil,
        'appointment' => nil
      )
    end

    it 'preserves untouched pre-existing inconsistent links when renaming a task via PATCH, and clears them only when explicitly sent' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account, contact: foreign_contact)
      task = create(:crm_task, account: account, title: 'Original title')
      task.update_columns(contact_id: foreign_contact.id, appointment_id: foreign_appointment.id) # rubocop:disable Rails/SkipsModelValidations

      patch "#{path}/#{task.id}",
            params: { title: 'Renamed title', lock_version: task.reload.lock_version },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to include(
        'title' => 'Renamed title',
        'contact_id' => nil,
        'contact' => nil,
        'appointment_id' => nil,
        'appointment' => nil
      )
      expect(task.reload).to have_attributes(
        title: 'Renamed title',
        contact_id: foreign_contact.id,
        appointment_id: foreign_appointment.id
      )

      patch "#{path}/#{task.id}",
            params: { contact_id: nil, appointment_id: nil, lock_version: task.lock_version },
            headers: headers,
            as: :json

      expect(response).to have_http_status(:ok)
      expect(task.reload).to have_attributes(contact_id: nil, appointment_id: nil)
    end
  end

  describe 'archived and include_archived filtering' do
    it 'returns kept and archived tasks for include_archived=true while preserving archived=true' do
      todo = account.crm_task_statuses.find_by!(code: 'todo')
      done = account.crm_task_statuses.find_by!(code: 'done')
      active_task = create(:crm_task, account: account, status: todo, title: 'Active kept')
      completed_task = create(
        :crm_task,
        account: account,
        status: done,
        title: 'Completed kept',
        completed_at: 1.hour.ago
      )
      archived_task = create(
        :crm_task,
        account: account,
        status: todo,
        title: 'Archived task',
        archived_at: 1.hour.ago
      )

      get path, params: { task_state: 'all' }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload').pluck('id')).to contain_exactly(active_task.id, completed_task.id)

      get path, params: { task_state: 'all', include_archived: true }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload').pluck('id')).to contain_exactly(
        active_task.id,
        completed_task.id,
        archived_task.id
      )

      get path, params: { task_state: 'all', archived: true }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload').pluck('id')).to contain_exactly(archived_task.id)
    end
  end
end
