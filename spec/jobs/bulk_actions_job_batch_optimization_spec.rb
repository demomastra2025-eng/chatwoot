require 'rails_helper'

RSpec.describe BulkActionsJob do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:assignee) { create(:user, account: account, role: :agent) }
  let(:inbox) { create(:inbox, account: account) }

  before { create(:inbox_member, inbox: inbox, user: agent) }

  def dialog(contact: nil, channel_inbox: inbox, **attributes)
    contact ||= create(:contact, account: account)
    create(:conversation, account: account, contact: contact, inbox: channel_inbox, **attributes)
  end

  def run_bulk(dialogs, **changes, &after_first)
    params = changes.merge(type: 'Conversation', record_ids: dialogs.map(&:id))
    job = described_class.new(account: account, user: agent, params: params, selection_count: dialogs.size)
    if after_first
      allow(job).to receive(:process_conversation).and_wrap_original do |original, conversation|
        original.call(conversation)
        Thread.new { ActiveRecord::Base.connection_pool.with_connection(&after_first) }.value if conversation.id == dialogs.first.id
      end
    end
    job.perform_now
  end

  def count_sql(&)
    count = 0
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record', &)
    count
  end

  describe 'SQL budgets for six conversations' do
    # Base counts for resolve, assign, add and remove were 293, 371, 301 and 305.
    let(:dialogs) { Array.new(6) { dialog } }

    before do
      account.disable_features!('communication_threads')
      dialogs
    end

    it 'closes the selected dialogs with fewer queries' do
      expect(count_sql { run_bulk(dialogs, fields: { status: 'resolved' }) }).to be <= 170
      expect(dialogs.map { |conversation| conversation.reload.status }).to all(eq('resolved'))
    end

    it 'assigns the selected dialogs and their contacts with fewer queries' do
      create(:inbox_member, inbox: inbox, user: assignee)
      team = create(:team, account: account, allow_auto_assign: false)
      create(:team_member, team: team, user: assignee)

      expect(count_sql { run_bulk(dialogs, fields: { assignee_id: assignee.id, team_id: team.id }) }).to be <= 255
      expect(dialogs.map { |conversation| conversation.reload.assignee_id }).to all(eq(assignee.id))
      expect(dialogs.map { |conversation| conversation.contact.reload.owner_id }).to all(eq(assignee.id))
    end

    it 'adds a label to the dialogs and their contacts with fewer queries' do
      expect(count_sql { run_bulk(dialogs, labels: { add: ['vip'] }) }).to be <= 235
      expect(dialogs.map { |conversation| conversation.reload.cached_label_list }).to all(eq('vip'))
      expect(dialogs.map { |conversation| conversation.contact.reload.label_list }).to all(eq(['vip']))
    end

    it 'removes a label from the dialogs and their contacts with fewer queries' do
      dialogs.each { |conversation| Labels::UnifiedAssignmentService.add(contact: conversation.contact, labels: %w[vip keep], silent: true) }

      expect(count_sql { run_bulk(dialogs, labels: { remove: ['vip'] }) }).to be <= 240
      expect(dialogs.map { |conversation| conversation.reload.cached_label_list }).to all(eq('keep'))
      expect(dialogs.map { |conversation| conversation.contact.reload.label_list }).to all(eq(['keep']))
    end
  end

  it 'closes the older open dialog when a label is applied after thread backfill' do
    account.disable_features!('communication_threads')
    older = dialog(created_at: 1.day.ago, last_activity_at: 1.day.ago)
    current = dialog(contact: older.contact, channel_inbox: create(:inbox, account: account))
    create(:inbox_member, inbox: current.inbox, user: agent)
    account.enable_features!('communication_threads')
    CommunicationThreads::BackfillJob.perform_now(account_id: account.id, dry_run: false)
    expect(older.reload).to be_open
    expect(older.communication_thread).to eq(current.reload.communication_thread)

    run_bulk([current], labels: { add: ['vip'] })

    expect([older.reload.status, current.reload.status]).to eq(%w[resolved open])
    expect([older.cached_label_list, current.cached_label_list]).to eq(%w[vip vip])
  end

  it 'restores the primary phone record and normalizes legacy email when changing a label' do
    contact = create(:contact, account: account, phone_number: '+12025550123')
    conversation = dialog(contact: contact)
    contact.contact_phones.destroy_all
    contact.update_column(:email, 'LEGACY@EXAMPLE.TEST') # rubocop:disable Rails/SkipsModelValidations

    run_bulk([conversation], labels: { add: ['vip'] })

    expect(contact.contact_phones.where(primary: true).pluck(:phone_number)).to eq([contact.phone_number])
    expect(contact.reload.email).to eq('legacy@example.test')
  end

  it 'delivers canonical updates to the dashboard and verified widget sessions and queues the thread refresh' do
    account.enable_features!('communication_threads')
    conversation = dialog
    conversation.contact_inbox.update!(hmac_verified: true)
    verified = create(:contact_inbox, contact: conversation.contact, inbox: inbox, hmac_verified: true)
    verified.update_column(:pubsub_token, nil) # rubocop:disable Rails/SkipsModelValidations
    unverified = create(:contact_inbox, contact: conversation.contact, inbox: inbox)
    thread = conversation.reload.communication_thread
    deliveries = Hash.new { |hash, token| hash[token] = [] }
    allow(ActionCable.server).to receive(:broadcast) do |token, payload|
      deliveries[token] << payload[:data] if payload[:event] == 'conversation.status_changed'
    end
    clear_enqueued_jobs

    expect { run_bulk([conversation], fields: { status: 'resolved' }) }
      .to have_enqueued_job(CommunicationThreads::RealtimeUpdateJob).with(
        communication_thread_id: thread.id, source_conversation_id: conversation.id, source_event: 'conversation.status_changed',
        performer_id: agent.id
      )
    conversation.contact.update!(name: 'Name after enqueue')
    perform_enqueued_jobs(only: ActionCableBroadcastJob)

    conversation.reload
    expect(deliveries.keys).to contain_exactly(agent.pubsub_token, conversation.contact_inbox.pubsub_token, verified.reload.pubsub_token)
    expect(deliveries[agent.pubsub_token]).to eq([conversation.push_event_data.merge(account_id: account.id)])
    expect(deliveries[verified.pubsub_token]).to eq([conversation.external_push_event_data.merge(account_id: account.id)])
    expect(deliveries).not_to have_key(unverified.pubsub_token)
  end

  it 'discards only bulk updates after deleting the conversation' do
    conversation = dialog
    admin = create(:user, account: account, role: :administrator)
    updates = lambda do
      enqueued_jobs.select { |job| job[:job] == ActionCableBroadcastJob && job[:args].second == Events::Types::CONVERSATION_UPDATED }
    end
    clear_enqueued_jobs
    conversation.update!(priority: :high)
    ordinary_updates = updates.call
    clear_enqueued_jobs
    run_bulk([conversation], fields: { priority: 'urgent' })
    bulk_updates = updates.call
    expect(ordinary_updates).not_to be_empty
    expect(bulk_updates).not_to be_empty

    run = Conversations::DeletionService.new(account: account, user: admin).create(
      conversations: [conversation], conversation_ids: [conversation.display_id], request_key: SecureRandom.uuid
    )
    Conversations::DeletionJob.perform_now(run.id)
    expect(Conversation.exists?(conversation.id)).to be(false)
    expect(ActionCable.server).not_to receive(:broadcast)
    ordinary_updates.each { |job| expect { ActiveJob::Base.execute(job) }.to raise_error(ActiveRecord::RecordNotFound) }
    discarded = []
    subscriber = ->(event) { discarded << event.payload.fetch(:error) }
    ActiveSupport::Notifications.subscribed(subscriber, 'discard.active_job') { bulk_updates.each { |job| ActiveJob::Base.execute(job) } }
    expect(discarded.size).to eq(bulk_updates.size)
    expect(discarded).to all(be_a(ActiveJob::DeserializationError))
  end

  { inbox: { status: 'resolved' }, account: { priority: 'urgent' } }.each do |target, fields|
    it "discards queued bulk broadcasts after deleting the #{target}" do
      conversation = dialog
      clear_enqueued_jobs
      run_bulk([conversation], fields: fields)
      events = ActionCableBroadcastJob::CONVERSATION_UPDATE_EVENTS
      broadcasts = enqueued_jobs.select { |job| job[:job] == ActionCableBroadcastJob && events.include?(job.fetch(:args).second) }
      expect(broadcasts).not_to be_empty

      deleted_record = public_send(target)
      DeleteObjectJob.perform_now(deleted_record)
      expect(deleted_record.class.exists?(deleted_record.id)).to be(false)
      expect(Conversation.exists?(conversation.id)).to be(false)
      expect(ActionCable.server).not_to receive(:broadcast)
      discarded = []
      subscriber = ->(event) { discarded << event.payload.fetch(:error) }
      ActiveSupport::Notifications.subscribed(subscriber, 'discard.active_job') { broadcasts.each { |job| ActiveJob::Base.execute(job) } }
      expect(discarded.size).to eq(broadcasts.size)
      expect(discarded).to all(be_a(ActiveJob::DeserializationError))
    end
  end

  context 'when another transaction commits between dialogs' do
    self.use_transactional_tests = false

    before { create(:inbox_member, inbox: inbox, user: assignee) }

    it 'uses fresh contact names and cities and skips an owner update already made by another transaction' do
      first, owned, pending = Array.new(3) { dialog }
      pending.contact.update_column(:additional_attributes, { 'city' => 'Before' }) # rubocop:disable Rails/SkipsModelValidations
      names = Hash.new { |hash, id| hash[id] = [] }
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |original, event, time, data = {}|
        names[data[:contact].id] << data[:contact].name if event == 'contact.updated'
        original.call(event, time, data)
      end

      run_bulk([first, owned, pending], fields: { assignee_id: assignee.id }) do
        Contact.find(owned.contact_id).update!(owner_id: assignee.id, name: 'Already assigned')
        Contact.find(pending.contact_id).update!(name: 'Fresh name', additional_attributes: { 'city' => 'After' })
      end

      expect(owned.contact.reload.owner_id).to eq(assignee.id)
      expect(pending.contact.reload).to have_attributes(owner_id: assignee.id, name: 'Fresh name', location: 'After')
      expect(names[owned.contact_id]).to eq(['Already assigned'])
      expect(names[pending.contact_id]).to eq(['Fresh name', 'Fresh name'])
    end

    it 'does not assign a dialog or its contact to an agent removed from the team' do
      team = create(:team, account: account, allow_auto_assign: false)
      create(:team_member, team: team, user: assignee)
      first, second = Array.new(2) { dialog }

      run_bulk([first, second], fields: { assignee_id: assignee.id, team_id: team.id }) do
        Team.find(team.id).remove_members([assignee.id])
      end

      expect(first.reload.assignee_id).to eq(assignee.id)
      expect(first.contact.reload.owner_id).to eq(assignee.id)
      expect(second.reload.assignee_id).to be_nil
      expect(second.contact.reload.owner_id).to be_nil
    end
  end
end
