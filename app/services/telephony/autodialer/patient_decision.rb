class Telephony::Autodialer::PatientDecision
  def initialize(attempt, appointment)
    @attempt = attempt
    @appointment = appointment
  end

  def perform(digit)
    return 'already_decided' if Telephony::Autodialer::Attempt::DECISIONS.include?(@attempt.status)
    return stale! unless @attempt.current_version?(@appointment)
    return @attempt.status unless @attempt.answered?

    eligibility = Telephony::Autodialer::Eligibility.new(@appointment)
    return stale! if eligibility.decision_blocked?

    conversation = linked_conversation
    return stale! unless conversation

    digit == '1' ? confirm!(conversation) : request_reschedule!(conversation, eligibility.admin)
  end

  private

  def linked_conversation
    Conversation.find_by(id: @attempt.conversation_id, account_id: @attempt.account_id, contact_id: @attempt.contact_id)
  end

  def stale!
    @attempt.finish!('stale', reason: 'appointment_or_context_changed')
    'stale'
  end

  def confirm!(conversation)
    Scheduling::Appointments::MutationGuard.ensure_assignable!({ status: 'confirmed' })
    @appointment.update!(status: 'confirmed')
    complete!('confirmed', '1', conversation, 'Пациент подтвердил визит в автоматическом звонке.')
  end

  def request_reschedule!(conversation, admin)
    return stale! unless admin && @appointment.account.feature_enabled?('crm_tasks')

    text = 'Пациент запросил перенос визита в автоматическом звонке.'
    create_task!(conversation, admin, text)
    complete!('reschedule_requested', '2', conversation, text)
  end

  def create_task!(conversation, admin, text)
    Crm::Tasks::UpsertService.new(
      account: @appointment.account,
      params: {
        title: 'Уточнить время визита', description: "#{text} Визит #{visit_time}.",
        activity_type: 'task', due_at: @appointment.starts_at, assignee_id: admin.id, deal_id: @appointment.crm_deal_id,
        originating_conversation_id: conversation.id, idempotency_key: "autodialer:#{@attempt.idempotency_key}"
      }
    ).perform
  end

  def complete!(status, digit, conversation, text)
    conversation.messages.create!(
      account_id: @attempt.account_id, inbox_id: conversation.inbox_id, message_type: :outgoing, private: true, skip_send_reply: true,
      content: "#{text} Визит #{visit_time}.", content_attributes: { 'autodialer_decision' => status, 'source' => 'dtmf' }
    )
    @attempt.finish!(status, dtmf_digit: digit)
    status
  end

  def visit_time
    @appointment.starts_at.in_time_zone(Telephony::Autodialer::Setting::TIMEZONE).strftime('%d.%m.%Y %H:%M')
  end
end
