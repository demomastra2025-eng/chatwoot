require 'rails_helper'

RSpec.describe Contacts::OwnerSyncService do
  let(:account) { create(:account) }
  let(:owner) { create(:user, account: account, role: :agent) }
  let(:other_agent) { create(:user, account: account, role: :agent) }
  let(:contact) { create(:contact, account: account, owner: nil) }

  describe '#perform' do
    it 'syncs a contact owner to existing conversations, communication thread, and primary deal', :aggregate_failures do
      conversation_without_assignee = create(:conversation, account: account, contact: contact, assignee: nil)
      conversation_with_other_assignee = create(:conversation, account: account, contact: contact, assignee: other_agent)
      other_contact_conversation = create(:conversation, account: account, assignee: other_agent)
      create(:inbox_member, inbox: conversation_without_assignee.inbox, user: owner)
      create(:inbox_member, inbox: conversation_with_other_assignee.inbox, user: owner)
      thread = create(:communication_thread, account: account, contact: contact, assignee: nil)
      other_contact_thread = create(:communication_thread, account: account, assignee: other_agent)
      deal = create(:crm_deal, account: account, owner: nil)
      other_contact_deal = create(:crm_deal, account: account, owner: other_agent)
      create(:crm_deal_contact, account: account, deal: deal, contact: contact, primary: true)
      create(:crm_deal_contact, account: account, deal: other_contact_deal, contact: other_contact_thread.contact, primary: true)
      task = create(:crm_task, account: account, deal: deal, assignee: nil)
      appointment = create(:scheduling_appointment, account: account, contact: contact, owner: nil)
      ownership = create(:assignment_client_ownership,
                         account: account,
                         contact: contact,
                         user: other_agent,
                         assignment_policy: create(:assignment_policy, account: account))
      reminder = create(:reminder, account: account, touch_conversation: conversation_without_assignee)
      task.update!(assignee: other_agent)
      appointment.update!(owner: other_agent)
      reminder.update!(owner: other_agent)

      contact.update!(owner: owner)

      expect(conversation_without_assignee.reload.assignee).to eq(owner)
      expect(conversation_with_other_assignee.reload.assignee).to eq(owner)
      expect(thread.reload.assignee).to eq(owner)
      expect(deal.reload.owner).to eq(owner)
      expect(task.reload.assignee).to eq(owner)
      expect(appointment.reload.owner).to eq(owner)
      expect(ownership.reload.user).to eq(owner)
      expect(reminder.reload.owner).to eq(owner)
      expect(other_contact_conversation.reload.assignee).to eq(other_agent)
      expect(other_contact_thread.reload.assignee).to eq(other_agent)
      expect(other_contact_deal.reload.owner).to eq(other_agent)
    end

    it 'does not assign a conversation to the contact owner when that owner cannot access the inbox' do
      inaccessible_owner = owner
      inaccessible_owner_conversation = create(:conversation, account: account, contact: contact, assignee: other_agent)
      inaccessible_owner_conversation.inbox.inbox_members.where(user: inaccessible_owner).destroy_all

      contact.update!(owner: inaccessible_owner)

      expect(inaccessible_owner_conversation.reload.assignee).to eq(other_agent)
      expect(contact.reload.owner).to eq(inaccessible_owner)
    end

    it 'clears synced owners when the contact owner is cleared' do
      contact.update!(owner: owner)
      conversation = create(:conversation, account: account, contact: contact, assignee: owner)
      thread = create(:communication_thread, account: account, contact: contact, assignee: owner)
      deal = create(:crm_deal, account: account, owner: owner)
      create(:crm_deal_contact, account: account, deal: deal, contact: contact, primary: true)
      task = create(:crm_task, account: account, deal: deal, assignee: owner)
      appointment = create(:scheduling_appointment, account: account, contact: contact, owner: owner)
      ownership = create(:assignment_client_ownership,
                         account: account,
                         contact: contact,
                         user: owner,
                         assignment_policy: create(:assignment_policy, account: account))
      reminder = create(:reminder, account: account, touch_conversation: conversation)
      reminder.update!(owner: owner)

      contact.update!(owner: nil)

      expect(conversation.reload.assignee).to be_nil
      expect(thread.reload.assignee).to be_nil
      expect(deal.reload.owner).to be_nil
      expect(task.reload.assignee).to be_nil
      expect(appointment.reload.owner).to be_nil
      expect(AssignmentClientOwnership.exists?(id: ownership.id)).to be(false)
      expect(reminder.reload.owner).to be_nil
    end

    it 'does not sync deals where the contact is not primary' do
      non_primary_deal = create(:crm_deal, account: account, owner: other_agent)
      create(:crm_deal_contact, account: account, deal: non_primary_deal, contact: contact, primary: false)

      contact.update!(owner: owner)

      expect(non_primary_deal.reload.owner).to eq(other_agent)
    end

    it 'syncs historical CRM tasks whose catalog outcome later enabled requires_note without outcome_note' do
      conversation = create(:conversation, account: account, contact: contact, assignee: other_agent)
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
        originating_conversation: conversation,
        task_type: call_type,
        activity_type: 'call',
        task_outcome: answered_outcome,
        outcome: 'answered',
        outcome_note: nil,
        status: done_status,
        completed_at: 2.days.ago,
        assignee: other_agent
      )
      answered_outcome.update!(requires_note: true)

      expect { contact.update!(owner: owner) }.not_to raise_error
      expect(historical_task.reload.assignee).to eq(owner)
    end

    it 'isolates corrupted historical CRM tasks via savepoint without aborting owner sync' do
      conversation = create(:conversation, account: account, contact: contact, assignee: other_agent)
      valid_task = create(:crm_task, account: account, originating_conversation: conversation, assignee: other_agent)
      corrupted_task = create(:crm_task, account: account, originating_conversation: conversation, assignee: other_agent)
      # rubocop:disable Rails/SkipsModelValidations -- Simulates corrupted historical row failing unrelated validation.
      corrupted_task.update_columns(title: '')
      # rubocop:enable Rails/SkipsModelValidations

      expect { contact.update!(owner: owner) }.not_to raise_error
      expect(contact.reload.owner).to eq(owner)
      expect(valid_task.reload.assignee).to eq(owner)
      expect(corrupted_task.reload.assignee).to eq(other_agent)
    end
  end
end
