require 'rails_helper'

RSpec.describe Crm::Task do
  it 'keeps an existing old-writer row at position zero valid and editable' do
    account = create(:account)
    task = create(:crm_task, account: account)
    # rubocop:disable Rails/SkipsModelValidations -- Simulates a mixed-version SQL writer.
    task.update_columns(position: 0)
    # rubocop:enable Rails/SkipsModelValidations

    expect(described_class.columns_hash.fetch('position').default.to_i).to eq(0)
    expect(task.reload).to be_valid
    expect(task.update(title: 'Updated by the current writer')).to be(true)
    expect(task.reload.position).to eq(0)
  end

  %i[completed_by cancelled_by].each do |attribute|
    it "rejects a foreign #{attribute} on create and update" do
      account = create(:account)
      member = create(:user, account: account)
      foreign_actor = create(:user, account: create(:account))
      task = build(:crm_task, { :account => account, attribute => foreign_actor })
      expect(task).not_to be_valid
      expect(task.errors[attribute]).to include('must belong to the current account')

      task.public_send("#{attribute}=", member)
      task.save!
      expect(task.update(attribute => foreign_actor)).to be(false)
      expect(task.errors[attribute]).to include('must belong to the current account')
    end
  end

  describe 'task context' do
    let(:account) { create(:account) }
    let(:deal) { create(:crm_deal, account: account) }

    it 'infers a persisted context for legacy callers that omit it' do
      personal_task = build(:crm_task, account: account)
      sales_task = build(:crm_task, account: account, deal: deal)

      expect(personal_task).to be_valid
      expect(personal_task.context_kind).to eq('personal')
      expect(personal_task.custom_field_context).to eq('standalone_task')
      expect(sales_task).to be_valid
      expect(sales_task.context_kind).to eq('sales')
      expect(sales_task.custom_field_context).to eq('deal_task')
    end

    it 'exposes inferred expand fields for a row committed by an old writer' do
      task = create(:crm_task, account: account, activity_type: 'task')
      task_type = task.task_type
      # The contract schema forbids NULL; hydrate a historical expand-schema row.
      task = described_class.instantiate(task.attributes.merge('task_type_id' => nil, 'context_kind' => nil))

      expect(task.effective_context_kind).to eq('personal')
      expect(task.effective_task_type).to eq(task_type)
      expect(task.custom_field_context).to eq('standalone_task')
      expect(Crm::PayloadBuilder.task(task)).to include(context_kind: 'personal', task_type_id: task_type.id)
    end

    it 'allows an explicitly personal task to remain linked to a deal' do
      task = build(:crm_task, account: account, context_kind: 'personal', deal: deal)

      expect(task).to be_valid
      expect(task.context_kind).to eq('personal')
      expect(task.custom_field_context).to eq('standalone_task')
    end

    it 'requires a deal for a sales task' do
      task = build(:crm_task, account: account, context_kind: 'sales', deal: nil)

      expect(task).not_to be_valid
      expect(task.errors[:deal_id]).to include('is required for sales tasks')
    end

    it 'enforces the sales deal invariant without rejecting legacy rows on unrelated updates' do
      task = create(:crm_task, account: account, context_kind: 'personal')
      # rubocop:disable Rails/SkipsModelValidations -- Simulates an old row with position zero.
      task.update_columns(position: 0)
      # rubocop:enable Rails/SkipsModelValidations

      expect(task.update(context_kind: 'sales')).to be(false)
      expect(task.errors[:deal_id]).to include('is required for sales tasks')
      expect(task.reload).to have_attributes(context_kind: 'personal', position: 0)
      expect(task.update(title: 'Legacy row remains editable')).to be(true)
      expect(task.reload).to have_attributes(title: 'Legacy row remains editable', position: 0)
    end
  end

  describe 'activity type and outcome' do
    let(:account) { create(:account) }

    it 'accepts configured CRM task activity types and outcomes' do
      task = build(:crm_task, account: account, activity_type: 'task', outcome: 'not_done', outcome_note: 'Client did not join')

      expect(task).to be_valid
    end

    it 'normalizes blank outcome notes' do
      task = build(:crm_task, account: account, outcome_note: '   ')

      task.valid?

      expect(task.outcome_note).to be_nil
    end

    it 'requires a reason for not done outcomes' do
      task = build(:crm_task, account: account, outcome: 'not_done', outcome_note: '   ')

      expect(task).not_to be_valid
      expect(task.errors[:outcome_note]).to be_present
    end

    it 'accepts account-configured custom task activity types' do
      task_type = create(:crm_task_type, account: account, code: 'appointment')
      task = build(:crm_task, account: account, activity_type: 'appointment', task_type: task_type)

      expect(task).to be_valid
      expect(task.activity_type).to eq('appointment')
    end
  end

  describe 'deadline updates' do
    let(:account) { create(:account) }

    it 'rejects an all-day task without a calendar date' do
      task = build(:crm_task, account: account, all_day: true, due_on: nil, due_at: nil)

      expect(task).not_to be_valid
      expect(task.errors[:due_on]).to be_present
    end

    it 'clears the exact start time for an all-day task' do
      task = build(:crm_task, account: account, all_day: true, due_on: Date.new(2026, 9, 4), start_at: Time.zone.now)

      task.valid?

      expect(task.start_at).to be_nil
      expect(task.due_at).to be_nil
      expect(task.schedule_timezone).to eq(Crm::WorkspaceTimezone.resolve(account))
    end

    it 'converts a legacy all-day timestamp into the task schedule timezone' do
      task = build(
        :crm_task,
        account: account,
        all_day: true,
        due_at: Time.iso8601('2026-09-03T23:30:00Z'),
        schedule_timezone: 'Asia/Almaty'
      )

      task.valid?

      expect(task.due_on).to eq(Date.new(2026, 9, 4))
      expect(task.due_at).to be_nil
      expect(task.effective_due_at).to eq(Time.find_zone('Asia/Almaty').local(2026, 9, 4).end_of_day)
    end

    it 'keeps the canonical due_on when a legacy timestamp is also supplied' do
      task = build(
        :crm_task,
        account: account,
        all_day: true,
        due_on: Date.new(2026, 9, 5),
        due_at: Time.iso8601('2026-09-03T23:30:00Z'),
        schedule_timezone: 'Asia/Almaty'
      )

      task.valid?

      expect(task.due_on).to eq(Date.new(2026, 9, 5))
      expect(task.due_at).to be_nil
    end

    it 'allows an unrelated deadline update when a legacy creator no longer belongs to the account' do
      creator = create(:user, account: account)
      task = create(:crm_task, account: account, creator: creator)
      account.account_users.find_by!(user: creator).destroy!

      expect(task.reload.update(due_at: 1.day.from_now)).to be(true)
    end

    it 'still rejects assigning a creator from another account' do
      task = create(:crm_task, account: account)
      other_creator = create(:user, account: create(:account))

      task.creator = other_creator

      expect(task).not_to be_valid
      expect(task.errors[:creator]).to include('must belong to the current account')
    end
  end

  describe 'relationship ownership' do
    let(:account) { create(:account) }
    let(:owner) { create(:user, account: account, role: :agent) }
    let(:new_owner) { create(:user, account: account, role: :agent) }
    let(:contact) { create(:contact, account: account, owner: owner) }

    it 'allows changing the executor without transferring the primary deal contact' do
      deal = create(:crm_deal, account: account, owner: owner)
      create(:crm_deal_contact, account: account, deal: deal, contact: contact, primary: true)
      task = create(:crm_task, account: account, deal: deal, assignee: owner)

      task.update!(assignee: new_owner)

      expect(contact.reload.owner).to eq(owner)
    end

    it 'allows changing the executor without transferring the originating conversation contact' do
      conversation = create(:conversation, account: account, contact: contact, assignee: owner)
      task = create(:crm_task, account: account, originating_conversation: conversation, assignee: owner)

      task.update!(assignee: new_owner)

      expect(contact.reload.owner).to eq(owner)
    end
  end

  describe 'outcome_note validation on historical vs active outcome changes' do
    let(:account) { create(:account) }
    let(:agent) { create(:user, account: account, role: :agent) }
    let(:new_agent) { create(:user, account: account, role: :agent) }
    let(:call_type) { create(:crm_task_type, account: account, code: 'call', name: 'Call') }
    let(:answered_outcome) do
      create(:crm_task_outcome, account: account, task_type: call_type, code: 'answered', name: 'Answered', requires_note: false)
    end
    let(:done_status) { create(:crm_task_status, account: account, code: 'done', name: 'Done', category: 'done') }

    it 'allows assignee and metadata updates on a persisted task after requires_note is enabled in catalog' do
      task = create(
        :crm_task,
        account: account,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: answered_outcome,
        outcome: 'answered',
        outcome_note: nil,
        status: done_status,
        completed_at: 1.day.ago,
        assignee: agent
      )
      answered_outcome.update!(requires_note: true)

      expect(task.reload.update(assignee: new_agent, title: 'Updated call follow-up')).to be(true)
      expect(task.reload.assignee).to eq(new_agent)
    end

    it 'allows legacy task_outcome_id hydration when outcome code matches the historical snapshot' do
      task = create(
        :crm_task,
        account: account,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: answered_outcome,
        outcome: 'answered',
        outcome_note: nil,
        status: done_status,
        completed_at: 1.day.ago,
        assignee: agent
      )
      # rubocop:disable Rails/SkipsModelValidations -- Simulates pre-catalog historical row with NULL task_outcome_id.
      task.update_columns(task_outcome_id: nil)
      # rubocop:enable Rails/SkipsModelValidations
      answered_outcome.update!(requires_note: true)

      reloaded = task.reload
      reloaded.task_outcome = answered_outcome
      reloaded.assignee = new_agent

      expect(reloaded.save).to be(true)
      expect(reloaded.reload.assignee).to eq(new_agent)
      expect(reloaded.task_outcome).to eq(answered_outcome)
    end

    it 'enforces outcome_note when creating or selecting a note-required outcome' do
      answered_outcome.update!(requires_note: true)

      new_task = build(:crm_task, account: account, task_type: call_type, task_outcome: answered_outcome, outcome_note: nil)
      expect(new_task).not_to be_valid
      expect(new_task.errors[:outcome_note]).to be_present

      open_task = create(:crm_task, account: account, task_type: call_type, activity_type: 'call', assignee: agent)
      expect(open_task.update(task_outcome: answered_outcome, outcome_note: '')).to be(false)
      expect(open_task.errors[:outcome_note]).to be_present
    end

    it 'enforces outcome_note when clearing an existing note or completing an open task' do
      answered_outcome.update!(requires_note: true)
      noted_task = create(
        :crm_task,
        account: account,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: answered_outcome,
        outcome_note: 'Confirmed appointment',
        status: done_status,
        completed_at: Time.current
      )
      expect(noted_task.update(outcome_note: '   ')).to be(false)
      expect(noted_task.errors[:outcome_note]).to be_present

      historical_open = create(:crm_task, account: account, task_type: call_type, activity_type: 'call')
      # rubocop:disable Rails/SkipsModelValidations -- Simulates open row carrying historical outcome without note.
      historical_open.update_columns(task_outcome_id: answered_outcome.id, outcome: 'answered', outcome_note: nil)
      # rubocop:enable Rails/SkipsModelValidations
      expect(historical_open.reload.update(status: done_status, completed_at: Time.current)).to be(false)
      expect(historical_open.errors[:outcome_note]).to be_present
    end

    it 'enforces outcome_note when changing task_type on a legacy nil-outcome_id row even if outcome code matches' do
      call_cancelled = create(
        :crm_task_outcome,
        account: account,
        task_type: call_type,
        code: 'cancelled',
        name: 'Cancelled Call',
        requires_note: false
      )
      meeting_type = create(:crm_task_type, account: account, code: 'meeting', name: 'Meeting')
      meeting_cancelled = create(
        :crm_task_outcome,
        account: account,
        task_type: meeting_type,
        code: 'cancelled',
        name: 'Cancelled Meeting',
        requires_note: true
      )

      legacy_task = create(
        :crm_task,
        account: account,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: call_cancelled,
        outcome: 'cancelled',
        outcome_note: nil,
        status: done_status,
        completed_at: 1.day.ago,
        assignee: agent
      )
      # rubocop:disable Rails/SkipsModelValidations -- Simulates pre-catalog row with NULL task_outcome_id.
      legacy_task.update_columns(task_outcome_id: nil)
      # rubocop:enable Rails/SkipsModelValidations

      expect(legacy_task.reload.update(assignee: new_agent)).to be(true)
      expect(
        legacy_task.reload.update(task_type: meeting_type, task_outcome: meeting_cancelled, outcome_note: nil)
      ).to be(false)
      expect(legacy_task.errors[:outcome_note]).to be_present

      expect(
        legacy_task.reload.update(
          task_type: meeting_type,
          task_outcome: meeting_cancelled,
          outcome_note: 'Client moved meeting to next week'
        )
      ).to be(true)
    end
  end

  describe 'contact and appointment bindings' do
    let(:account) { create(:account) }
    let(:other_account) { create(:account) }
    let(:contact) { create(:contact, account: account) }
    let(:appointment) { create(:scheduling_appointment, account: account, contact: contact) }

    it 'persists same-account contact and appointment bindings' do
      task = create(:crm_task, account: account, contact: contact, appointment: appointment)
      expect(task.reload.contact).to eq(contact)
      expect(task.appointment).to eq(appointment)
      expect(contact.crm_tasks).to include(task)
      expect(appointment.crm_tasks).to include(task)
    end

    it 'rejects a contact from another account' do
      foreign_contact = create(:contact, account: other_account)
      task = build(:crm_task, account: account, contact: foreign_contact)

      expect(task).not_to be_valid
      expect(task.errors[:contact]).to include('must belong to the current account')
    end

    it 'rejects an appointment from another account' do
      foreign_appointment = create(:scheduling_appointment, account: other_account)
      task = build(:crm_task, account: account, appointment: foreign_appointment)

      expect(task).not_to be_valid
      expect(task.errors[:appointment]).to include('must belong to the current account')
    end

    it 'scopes contact and appointment reads by account_id and rejects foreign foreign keys without loading foreign rows' do
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account, contact: foreign_contact)
      task = build(:crm_task, account: account, contact_id: foreign_contact.id, appointment_id: foreign_appointment.id)

      queries = []
      callback = ->(*, event) { queries << event[:sql] if event[:name] != 'SCHEMA' && !event[:cached] }
      valid = ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') { task.valid? }

      entity_queries = queries.grep(/FROM "?(?:contacts|scheduling_appointments)"?/i)
      expect(valid).to be(false)
      expect(task.errors[:contact]).to include('must belong to the current account')
      expect(task.errors[:appointment]).to include('must belong to the current account')
      expect(entity_queries.size).to eq(2)
      expect(entity_queries).to all(match(/"account_id"\s*=\s*/i))
    end

    it 'consistently rejects foreign contact_id and appointment_id across repeated valid? calls and save!' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account, contact: foreign_contact)
      task = build(:crm_task, account: account, contact_id: foreign_contact.id, appointment_id: foreign_appointment.id)

      expect([task.valid?, task.valid?]).to eq([false, false])
      expect(task.errors[:contact]).to include('must belong to the current account')
      expect(task.errors[:appointment]).to include('must belong to the current account')
      expect { task.save! }.to raise_error(ActiveRecord::RecordInvalid)
    end

    it 'still rejects foreign links after reading associations first, and recovers once reassigned to same-account links' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account, contact: foreign_contact)
      task = build(:crm_task, account: account, contact_id: foreign_contact.id, appointment_id: foreign_appointment.id)

      expect([task.contact, task.appointment]).to eq([nil, nil])
      expect(task.valid?).to be(false)
      expect { task.save! }.to raise_error(ActiveRecord::RecordInvalid)

      task.contact_id = contact.id
      task.appointment_id = appointment.id
      expect([task.contact, task.appointment]).to eq([contact, appointment])
      expect(task.valid?).to be(true)
    end

    it 'invalidates preloaded associations when contact_id or appointment_id changes and keeps queries account-scoped' do
      other_account = create(:account)
      foreign_contact = create(:contact, account: other_account)
      foreign_appointment = create(:scheduling_appointment, account: other_account, contact: foreign_contact)
      task = create(:crm_task, account: account, contact: contact, appointment: appointment)
      reloaded = described_class.preload(:contact, :appointment).find(task.id)

      expect([reloaded.contact, reloaded.appointment]).to eq([contact, appointment])

      reloaded.contact_id = foreign_contact.id
      reloaded.appointment_id = foreign_appointment.id

      queries = []
      callback = ->(*, event) { queries << event[:sql] if event[:name] != 'SCHEMA' && !event[:cached] }
      loaded_pair = ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        [reloaded.contact, reloaded.appointment]
      end

      entity_queries = queries.grep(/FROM "?(?:contacts|scheduling_appointments)"?/i)
      expect(loaded_pair).to eq([nil, nil])
      expect(entity_queries.size).to eq(2)
      expect(entity_queries).to all(match(/"account_id"\s*=\s*/i))
      expect([reloaded.valid?, reloaded.valid?]).to eq([false, false])
      expect { reloaded.save! }.to raise_error(ActiveRecord::RecordInvalid)
    end

    it 'nullifies contact_id and appointment_id when the linked entity is deleted' do
      task = create(:crm_task, account: account, contact: contact, appointment: appointment)

      appointment.destroy!
      expect(task.reload.appointment_id).to be_nil

      contact.destroy!
      expect(task.reload.contact_id).to be_nil
    end

    it 'auto-derives context_kind when deal_id is added or removed' do
      deal = create(:crm_deal, account: account)
      task = create(:crm_task, account: account)
      expect(task.context_kind).to eq('personal')

      task.update!(deal: deal)
      expect(task.reload.context_kind).to eq('sales')

      task.update!(deal: nil)
      expect(task.reload.context_kind).to eq('personal')
    end

    it 'preserves explicit context_kind when attaching a deal and resumes auto-derivation on later updates' do
      deal = create(:crm_deal, account: account)
      other_deal = create(:crm_deal, account: account)
      task = create(:crm_task, account: account, context_kind: 'personal')

      task.update!(deal: deal, context_kind: 'personal')
      expect(task.reload).to have_attributes(deal_id: deal.id, context_kind: 'personal')

      task.update!(deal: other_deal)
      expect(task.reload).to have_attributes(deal_id: other_deal.id, context_kind: 'sales')
    end
  end
end
