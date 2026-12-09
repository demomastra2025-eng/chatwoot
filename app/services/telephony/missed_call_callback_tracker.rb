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
      return :noop if call_session.blank? || call_session.conversation.blank?

      result = sync_callback_state!(call_session)
      settle_thread_after_call!(call_session) unless result == :missed_marked
      result
    rescue StandardError => e
      Rails.logger.warn(
        "TELEPHONY_MISSED_CALL_TRACKER_ERROR call_ref=#{call_session&.external_call_ref} " \
        "error=#{e.class.name}: #{e.message}"
      )
      :error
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

    def mark_waiting_for_callback!(call_session)
      conversation = call_session.conversation
      return false if conversation.blank? || !Telephony::CallContactIdentity.dialable_caller?(call_session)

      custom = (conversation.custom_attributes || {}).deep_dup
      additional = (conversation.additional_attributes || {}).deep_dup

      custom['waiting_for_callback'] = true
      additional['waiting_for_callback'] = true
      additional['last_missed_call_ref'] = call_session.external_call_ref
      additional['last_missed_call_at'] = (call_session.ended_at || Time.current).iso8601

      conversation.update!(custom_attributes: custom, additional_attributes: additional)
      refresh_thread_if_present!(conversation)
      true
    end

    def clear_for_contact!(account:, contact_id:, primary_conversation: nil, answered_before: nil)
      return false if account.blank?

      conversations = waiting_conversations_for_contact(account, contact_id, primary_conversation)
      conversations = conversations.reject { |conv| missed_call_after?(conv, answered_before) } if answered_before.present?
      return false if conversations.empty?

      conversations.each { |conv| clear_conversation_callback!(conv) }

      true
    end

    def clear_for_suppressed_missed_call!(call_session)
      conversations = conversations_referencing_missed_call(call_session)
      return false if conversations.empty?

      conversations.each { |conv| clear_conversation_callback!(conv, clear_ref: true) }
      true
    end

    private

    def waiting_conversations_for_contact(account, contact_id, primary_conversation)
      waiting_sql = "COALESCE(conversations.additional_attributes ->> 'waiting_for_callback', " \
                    "conversations.custom_attributes ->> 'waiting_for_callback') = 'true'"
      if contact_id.present?
        account.conversations.where(contact_id: contact_id).where(waiting_sql).to_a
      elsif primary_conversation.present? && waiting_for_callback?(primary_conversation)
        [primary_conversation]
      else
        []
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

    def conversations_referencing_missed_call(call_session)
      ref = call_session&.external_call_ref
      account = call_session&.account
      return [] if account.blank? || ref.blank?

      scope = missed_call_conversations_scope(account, call_session)
      convs = scope.where("additional_attributes ->> 'last_missed_call_ref' = ?", ref).to_a
      session_conv = call_session.conversation
      convs << session_conv if session_conv&.additional_attributes.to_h['last_missed_call_ref'] == ref
      convs.uniq(&:id)
    end

    def missed_call_conversations_scope(account, call_session)
      cid = call_session.contact_id || call_session.conversation&.contact_id
      cid.present? ? account.conversations.where(contact_id: cid) : account.conversations
    end

    def clear_conversation_callback!(conv, clear_ref: false)
      custom = (conv.custom_attributes || {}).deep_dup.merge('waiting_for_callback' => false)
      additional = (conv.additional_attributes || {}).deep_dup.merge('waiting_for_callback' => false)
      additional.delete('last_missed_call_ref') if clear_ref
      additional.delete('last_missed_call_at') if clear_ref
      conv.update!(custom_attributes: custom, additional_attributes: additional)
      clear_voice_messages_waiting_flag!(conv)
      refresh_thread_if_present!(conv)
    end

    def sync_callback_state!(call_session)
      if pending_callback_for?(call_session)
        mark_waiting_for_callback!(call_session)
        :missed_marked
      elsif answered_call?(call_session)
        clear_for_contact!(account: call_session.account, contact_id: call_session.contact_id || call_session.conversation&.contact_id,
                           primary_conversation: call_session.conversation, answered_before: call_session.ended_at)
        :callback_cleared
      else
        clear_for_suppressed_missed_call!(call_session) if unanswered_inbound_terminal_leg?(call_session) &&
                                                           !Telephony::CallContactIdentity.dialable_caller?(call_session)
        :noop
      end
    end

    # While a call lasts no conversation of the thread is closed in favour of another one (the single open dialog rule leaves
    # a live call alone), so the dialog of the person is decided when the call is over. A missed call has refreshed the thread
    # by itself when it was marked.
    def settle_thread_after_call!(call_session) = call_session.terminal? && refresh_thread_if_present!(call_session.conversation)

    def unanswered_logical_group_terminal?(call_session)
      return true unless call_session.respond_to?(:logical_group_sessions)

      group_sessions = Array(call_session.logical_group_sessions)
      group_sessions.none? { |session| session_answered?(session) } && group_sessions.all?(&:terminal?)
    end

    def session_answered?(session) = session.answered_at.present? || ANSWERED_STATUSES.include?(session.canonical_status.to_s)

    def clear_voice_messages_waiting_flag!(conversation)
      conversation.messages.voice_calls.find_each do |msg|
        raw = msg.content_attributes
        attrs = raw.is_a?(Hash) ? raw.deep_dup.deep_stringify_keys : {}
        next unless attrs.dig('data', 'waiting_for_callback') == true

        attrs['data']['waiting_for_callback'] = false
        msg.update!(content_attributes: attrs)
      end
    end

    def refresh_thread_if_present!(conversation)
      # Call intake can still update sibling conversations after this callback.
      ActiveRecord.after_all_transactions_commit do
        conversation.refresh_communication_thread!
      rescue StandardError
        # A failed projection must leave the committed call state intact.
      end
    end
  end
end
