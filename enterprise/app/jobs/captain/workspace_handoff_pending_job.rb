# frozen_string_literal: true

class Captain::WorkspaceHandoffPendingJob < ApplicationJob
  queue_as :default
  self.enqueue_after_transaction_commit = :always

  def perform(account_id, actor_user_id = nil)
    account = Account.find_by(id: account_id)
    return if account.nil? || account.captain_ai_enabled?

    pending_scope(account).find_each(batch_size: 100) do |conversation|
      break if handoff(account, conversation, actor_user_id) == :ai_enabled
    end
  end

  private

  def pending_scope(account)
    account.conversations.pending
           .joins(:inbox, :contact_inbox, :contact)
           .where(inboxes: { account_id: account.id, deleting_at: nil }, contacts: { account_id: account.id })
           .where('contact_inboxes.inbox_id = conversations.inbox_id AND contact_inboxes.contact_id = conversations.contact_id')
           .includes(:account, :inbox, :communication_thread, :contact, :contact_inbox)
  end

  def handoff(account, conversation, actor_user_id)
    account.with_lock do
      return :ai_enabled if account.captain_ai_enabled?

      # Keep this a system handoff so it does not register as an emergency operator takeover.
      conversation.bot_handoff!(
        actor: nil, source: 'system',
        audit: { metadata: { trigger: 'workspace_ai_disabled', requested_by_user_id: actor_user_id }.compact }
      )
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    Rails.logger.warn("[Captain::WorkspaceHandoffPendingJob] Skipped conversation=#{conversation.id} account=#{conversation.account_id}: #{e.class}")
  end
end
