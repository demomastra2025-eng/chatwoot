# frozen_string_literal: true

# User-scoped because approval cards and permissions belong to the requesting manager.
class Captain::ReplySuggestion::BackgroundDraft
  MAX_AGE = 6.hours
  CALENDAR = [Captain::Assistant, Scheduling::Appointment, Scheduling::Resource, Scheduling::Service, Scheduling::ServicePrice,
              Scheduling::WorkRule, Scheduling::BreakRule, Scheduling::Holiday, Scheduling::TimeOff,
              Scheduling::WorkdayOverride].freeze

  def self.key(conversation, user_id)
    "captain:background_draft:#{conversation.account_id}:#{conversation.id}:#{user_id}"
  end

  def self.messages(conversation)
    Captain::Conversation::ControlService.messages_scope(conversation)
  end

  def self.stamp(conversation)
    CALENDAR.map do |model|
      scope = model.where(account_id: conversation.account_id)
      [scope.count, scope.maximum(:updated_at)&.utc&.iso8601(6)]
    end
  end

  def self.store(record, calendar:, last_message_id:)
    return unless record['status'] == 'draft'

    conversation = Conversation.find(record['conversation_id'])
    payload = { 'record' => record, 'calendar' => calendar, 'last_message_id' => last_message_id }
    Redis::Alfred.set(key(conversation, record['user_id']), JSON.generate(payload), ex: MAX_AGE.to_i)
  end

  def self.read(conversation, user_id)
    raw = Redis::Alfred.get(key(conversation, user_id))
    JSON.parse(raw) if raw.present?
  rescue JSON::ParserError
    nil
  end

  def self.fresh(conversation, user_id)
    return unless Captain::ShadowTraining::Eligibility.allowed?(conversation.account)
    return if Compliance::ExplicitAiConsentGate.blocked?(conversation)

    cached = read(conversation, user_id)
    return unless cached

    record = cached.fetch('record')
    return unless reusable?(cached, conversation)
    return unless slots_fresh?(record, conversation)

    record
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][BackgroundDraft] cache miss: #{e.class}")
    nil
  end

  def self.reusable?(cached, conversation)
    record = cached.fetch('record')
    cards_fresh?(record, conversation) && !Captain::ReplySuggestion::RequestStore.consumed?(record['id']) &&
      messages(conversation).maximum(:id) == cached['last_message_id'] && context_fresh?(cached, conversation)
  end

  def self.cards_fresh?(record, conversation)
    cards = Array(record.dig('result', 'pending_actions')) + Array(record.dig('result', 'suggestion_meta', 'pending_actions'))
    return true if cards.empty?
    return false if Time.current - Time.iso8601(record.fetch('created_at')) > 20.minutes

    live = Captain::ReplySuggestion::ActionApprovalService.pending_for(
      account_id: conversation.account_id, conversation_id: conversation.id, request_id: record['id']
    ).pluck('action_id')
    cards.all? { |card| card['action_id'].present? && live.include?(card['action_id']) }
  end

  def self.context_fresh?(cached, conversation)
    age = Time.current - Time.iso8601(cached.fetch('record').fetch('created_at'))
    age <= lifetime(conversation) && cached['calendar'] == stamp(conversation)
  end

  def self.slots_fresh?(record, conversation)
    slots = Array(record.dig('result', 'suggestion_meta', 'background_slots'))
    named_times = Captain::ReplySuggestion::DraftTimes.times(record.dig('result', 'message'))
    return named_times.empty? if slots.empty?

    slots.all? do |slot|
      next false if slot['ambiguous']

      start = Time.iso8601(slot.fetch('starts_at'))
      next false unless start > Time.current

      result = Scheduling::AvailableSlotSearchService.new(account: conversation.account, from: start, to: start,
                                                          resource_ids: [slot.fetch('resource_id')], service_id: slot['service_id'],
                                                          duration_min: slot['duration_min'], limit: 1).perform
      Array(result[:slots]).any? { |live| Time.iso8601(live.fetch(:starts_at)) == start }
    end
  end

  def self.lifetime(conversation)
    activity = Message.where(account_id: conversation.account_id).where('created_at > ?', 1.hour.ago).limit(101).count
    bookings = Scheduling::Appointment.where(account_id: conversation.account_id).where('updated_at > ?', 1.hour.ago).limit(21).count
    return 5.minutes if activity >= 100 || bookings >= 20
    return 30.minutes if activity >= 20 || bookings >= 5

    MAX_AGE
  end
end
