# frozen_string_literal: true

class Telephony::MissedCallCallbackTracker
  UNANSWERED_TERMINAL_STATUSES = %w[missed no_answer no-answer busy cancelled canceled failed rejected declined].freeze
  ANSWERED_STATUSES = %w[in_progress in-progress completed].freeze

  class << self
    def unanswered_inbound_terminal?(call_session)
      return false unless unanswered_inbound_terminal_leg?(call_session)
      return false unless unanswered_logical_group_terminal?(call_session)

      Telephony::OverlappingAnsweredSiblingMatcher.find_for(call_session).blank?
    end

    def pending_callback_for?(call_session)
      Telephony::CallContactIdentity.dialable_caller?(call_session) &&
        unanswered_inbound_terminal?(call_session) && !resolved_by_newer_answered_call?(call_session)
    end

    def resolved_by_newer_answered_call?(call_session)
      Telephony::MissedCallCallbackTracker::NewerAnsweredCallChecker.resolved?(call_session)
    end

    def answered_call?(call_session)
      return false if call_session.blank?
      return false if call_session.end_reason.to_s == Telephony::SiblingLegCloser::END_REASON

      session_answered?(call_session)
    end

    def waiting_for_callback?(conversation)
      return false if conversation.blank?

      custom = conversation.custom_attributes.to_h
      additional = conversation.additional_attributes.to_h
      ActiveModel::Type::Boolean.new.cast(custom['waiting_for_callback']) == true ||
        ActiveModel::Type::Boolean.new.cast(additional['waiting_for_callback']) == true
    end

    def sync_for_call_session!(call_session)
      return :noop unless call_session&.persisted?

      after_call_commit(call_session, deferred: :deferred, failed: :error) do |committed_call|
        next :noop if committed_call&.conversation.blank?

        result = sync_callback_state!(committed_call)
        committed_call.conversation.refresh_communication_thread! if committed_call.terminal? && result != :missed_marked
        result
      end
    end

    def clear_on_outgoing_message!(message)
      return false if message.blank? || message.private? || !message.outgoing? || message.voice_call?
      return false if message.automated_outbound_message?
      return false if ActiveModel::Type::Boolean.new.cast(message.additional_attributes.to_h['missed_call_whatsapp_followup'])

      conversation = message.conversation
      return false if conversation.blank?

      contact_id = conversation.contact_id
      clear_for_contact!(account: message.account, contact_id: contact_id, primary_conversation: conversation)
    rescue StandardError => e
      Rails.logger.warn(
        "TELEPHONY_MISSED_CALL_CLEAR_ON_MESSAGE_ERROR message_id=#{message&.id} " \
        "error=#{e.class.name}: #{e.message}"
      )
      false
    end

    def mark_waiting_for_callback!(call_session, verify_pending: false)
      conversation = call_session.conversation
      return false if conversation.blank? || !Telephony::CallContactIdentity.dialable_caller?(call_session)

      conversation.with_lock do
        next false if verify_pending && !callback_still_pending?(call_session, conversation.id)

        custom = conversation.custom_attributes.to_h.merge('waiting_for_callback' => true)
        additional = conversation.additional_attributes.to_h.merge(
          'waiting_for_callback' => true,
          'last_missed_call_ref' => call_session.external_call_ref,
          'last_missed_call_at' => (call_session.ended_at || call_session.created_at).iso8601
        )
        conversation.update!(custom_attributes: custom, additional_attributes: additional)
        true
      end
    rescue ActiveRecord::RecordNotFound
      false
    end

    def clear_for_contact!(account:, contact_id:, primary_conversation: nil, answered_before: nil)
      return false if account.blank?

      waiting_sql = "COALESCE(conversations.additional_attributes ->> 'waiting_for_callback', " \
                    "conversations.custom_attributes ->> 'waiting_for_callback') = 'true'"
      scope = contact_id.present? ? account.conversations.where(contact_id: contact_id) : account.conversations.where(id: primary_conversation&.id)
      clear_callbacks!(scope.where(waiting_sql), answered_before: answered_before)
    end

    def clear_for_suppressed_missed_call!(call_session)
      return false unless call_session&.persisted?

      after_call_commit(call_session, deferred: false, failed: false) do |committed_call|
        next false if committed_call.nil?

        scope = committed_call.account.conversations
        contact_id = committed_call.contact_id || committed_call.conversation&.contact_id
        scope = scope.where(contact_id: contact_id) if contact_id.present?
        clear_callbacks!(scope.where("additional_attributes ->> 'last_missed_call_ref' = ?", committed_call.external_call_ref), clear_ref: true)
      end
    end

    private

    def callback_still_pending?(call_session, conversation_id)
      call_session.reload.conversation_id == conversation_id && pending_callback_for?(call_session)
    end

    # Call intake can still write rows of other conversations before its outermost commit.
    def after_call_commit(call_session, deferred:, failed:)
      call_id = call_session.id
      result = deferred
      ActiveRecord.after_all_transactions_commit do
        result = Telephony::CallSession.uncached { yield Telephony::CallSession.find_by(id: call_id) }
      rescue StandardError => e
        Rails.logger.warn("TELEPHONY_MISSED_CALL_TRACKER_ERROR call_session_id=#{call_id} error=#{e.class.name}: #{e.message}")
        result = failed
      end
      result
    end

    def clear_callbacks!(scope, answered_before: nil, clear_ref: false)
      Conversation.transaction do
        conversations = scope.order(:id).lock.to_a
        conversations.reject! { |conv| missed_call_after?(conv, answered_before) } if answered_before
        conversations.each { |conv| clear_conversation_callback!(conv, clear_ref: clear_ref) }
        conversations.any?
      end
    end

    def missed_call_after?(conversation, cutoff)
      missed_time = recorded_missed_call_time(conversation)
      return missed_time >= cutoff if missed_time.present?

      parsed = parsed_last_missed_call_at(conversation)
      parsed.present? && parsed > cutoff
    end

    def recorded_missed_call_time(conversation)
      ref = conversation.additional_attributes.to_h['last_missed_call_ref'].to_s.strip.presence
      return if ref.blank? || conversation.account.blank?

      missed = conversation.account.telephony_call_sessions.find_by(external_call_ref: ref)
      missed&.started_at || missed&.ended_at || missed&.created_at
    end

    def parsed_last_missed_call_at(conversation)
      raw = conversation.additional_attributes.to_h['last_missed_call_at']
      Time.zone.parse(raw.to_s) if raw.present?
    rescue ArgumentError, TypeError then nil
    end

    def unanswered_inbound_terminal_leg?(call_session)
      return false if call_session.blank? || call_session.direction.to_s != 'inbound' || !call_session.terminal?
      return false if call_session.answered_at.present? || call_session.end_reason.to_s == Telephony::SiblingLegCloser::END_REASON

      UNANSWERED_TERMINAL_STATUSES.include?(call_session.canonical_status.to_s)
    end

    def clear_conversation_callback!(conv, clear_ref:)
      custom = conv.custom_attributes.to_h.merge('waiting_for_callback' => false)
      additional = conv.additional_attributes.to_h.merge('waiting_for_callback' => false)
      additional.except!('last_missed_call_ref', 'last_missed_call_at') if clear_ref
      conv.update!(custom_attributes: custom, additional_attributes: additional)
      clear_voice_messages_waiting_flag!(conv)
    end

    def sync_callback_state!(call_session)
      if answered_call?(call_session)
        contact_id = call_session.contact_id || call_session.conversation.contact_id
        answered_before = call_session.ended_at || call_session.answered_at
        clear_for_contact!(account: call_session.account, contact_id: contact_id,
                           primary_conversation: call_session.conversation, answered_before: answered_before)
        return :callback_cleared
      end

      return :noop unless unanswered_inbound_terminal_leg?(call_session)
      return :missed_marked if mark_waiting_for_callback!(call_session, verify_pending: true)

      clear_for_suppressed_missed_call!(call_session) unless Telephony::CallContactIdentity.dialable_caller?(call_session)
      :noop
    end

    def unanswered_logical_group_terminal?(call_session)
      return true unless call_session.respond_to?(:logical_group_sessions)

      group_sessions = Array(call_session.logical_group_sessions)
      group_sessions.none? { |session| session_answered?(session) } && group_sessions.all?(&:terminal?)
    end

    def session_answered?(session) = session.answered_at.present? || ANSWERED_STATUSES.include?(session.canonical_status.to_s)

    def clear_voice_messages_waiting_flag!(conversation)
      content = Message.attributes_json_object_sql('content_attributes', Message.table_name)
      conversation.messages.voice_calls.where("#{content} #>> '{data,waiting_for_callback}' = 'true'").lock.find_each do |msg|
        raw = msg.content_attributes
        attrs = raw.is_a?(Hash) ? raw.deep_dup.deep_stringify_keys : {}
        next unless attrs.dig('data', 'waiting_for_callback') == true

        attrs['data']['waiting_for_callback'] = false
        msg.update!(content_attributes: attrs)
      end
    end
  end
end
