# frozen_string_literal: true

# The request record (RequestStore) as the manager's UI reads it: SuggestionState. It is the only shape the UI reads, in the POST
# answer, in the GET answer and in the `captain.reply_suggestion.result` cable event.
class Captain::ReplySuggestion::StatePresenter
  class << self
    # New customer messages arrived after the suggestion was requested, in any conversation of the person.
    def stale?(record)
      based_on = record['based_on_message_id']
      return false if based_on.blank? || record['conversation_id'].blank?

      conversation = Conversation.find_by(id: record['conversation_id'])
      return false unless conversation

      auth = record_authorization(record, conversation)
      return false if auth.nil?

      customer_messages(conversation, **auth).exists?(['messages.id > ?', based_on])
    end

    # The public messages of the customer over the whole person: every conversation of the communication thread visible to the
    # requesting operator (see BackgroundDraft.visible_messages_scope / HistoryBuilder). A message that came to another accessible
    # channel of the same person also makes a suggestion stale and moves the message it is based on.
    def customer_messages(conversation, user: nil, account_user: nil, require_user_authorization: false)
      Captain::ReplySuggestion::BackgroundDraft.visible_messages_scope(
        conversation, user: user, account_user: account_user, require_user_authorization: require_user_authorization
      ).where(message_type: :incoming, private: false)
    end

    private

    def record_authorization(record, conversation)
      return {} if record['user_id'].blank?

      user = User.find_by(id: record['user_id'])
      return nil unless user

      { user: user, account_user: matching_current_account_user(user, conversation), require_user_authorization: true }
    end

    def matching_current_account_user(user, conversation)
      current_au = Current.account_user
      current_au if current_au&.user_id == user.id && current_au.account_id == conversation.account_id
    end
  end

  def initialize(record, reused: nil)
    @record = record
    @reused = reused
  end

  def as_json(*)
    payload = {
      suggestion_request_id: @record['id'],
      status: status,
      engine: @record['engine'],
      conversation_id: @record['conversation_display_id'],
      conversation_record_id: @record['conversation_id'],
      created_at: @record['created_at'],
      started_at: @record['started_at'],
      finished_at: @record['finished_at'],
      deadline_at: @record['deadline_at'],
      budget_seconds: @record['budget_seconds'],
      duration_ms: @record['duration_ms'],
      stale: self.class.stale?(@record),
      progress: active? ? @record['progress'] : nil,
      result: result
    }
    # Only the POST answer has it.
    payload[:reused] = @reused unless @reused.nil?
    payload
  end

  private

  def status
    @record['status']
  end

  def active?
    Captain::ReplySuggestion::RequestStore::ACTIVE_STATUSES.include?(status)
  end

  # null while queued, running and cancelled.
  def result
    return if active? || status == 'cancelled'

    @record['result']
  end
end
