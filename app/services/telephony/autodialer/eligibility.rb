class Telephony::Autodialer::Eligibility
  WA_CHANNELS = %w[Channel::Whatsapp Channel::WhatsappWeb].freeze
  WA_IN_FLIGHT = %w[materialized provider_unknown retry_scheduled].freeze
  WA_DECISIONS = %w[confirmed declined reschedule_requested].freeze
  NORMALIZED_CONTENT_ATTRIBUTES_SQL = <<~SQL.squish.freeze
    (CASE
      WHEN messages.content_attributes IS NULL THEN '{}'::jsonb
      WHEN json_typeof(messages.content_attributes) = 'object' THEN messages.content_attributes::jsonb
      WHEN json_typeof(messages.content_attributes) = 'string'
        AND (messages.content_attributes #>> '{}') IS JSON OBJECT
        THEN (messages.content_attributes #>> '{}')::jsonb
      ELSE '{}'::jsonb
    END)
  SQL

  def initialize(appointment)
    @appointment = appointment
  end

  def reason(setting)
    local_reason || recipient_reason(setting) || whatsapp_reason
  end

  def decision_blocked?
    local_reason.present? || whatsapp_decided?
  end

  def provider_reason
    return unless provider_visit?

    verification = Integrations::Medelement::AppointmentFreshnessVerifier.new(appointment: @appointment, required_status: 'scheduled').perform
    'provider_not_fresh' unless verification.status == 'fresh'
  end

  def provider_visit?
    @appointment.source == 'medelement' || @appointment.external_ref.to_s.start_with?('medelement:reception:') ||
      @appointment.custom_attributes.to_h['medelement_reception_code'].present? ||
      @appointment.resource.custom_attributes.to_h['medelement_specialist_code'].present?
  end

  def contact
    @contact ||= @appointment.patient_contact || @appointment.contact
  end

  def number
    @number ||= Contacts::PhoneNumberNormalizer.normalize(contact&.phone_number, default_country: 'KZ')
  end

  def conversation
    return unless contact&.account_id == @appointment.account_id

    scope = contact.conversations.where(account_id: @appointment.account_id)
    @conversation ||= scope.find_by(id: @appointment.conversation_id) ||
                      scope.joins(:inbox).where(inboxes: { channel_type: Reminders::PatientSubjectGuard::PHONE_DELIVERY_CHANNELS })
                           .order(id: :desc).first
  end

  def admin
    @admin ||= @appointment.account.administrators.find_by(id: @appointment.owner_id) ||
               @appointment.account.administrators.order(:id).first
  end

  def language
    preferred = contact&.preferred_client_language
    return preferred if Telephony::Autodialer::Setting::LANGUAGES.include?(preferred)

    @appointment.account.locale.to_s.start_with?('kk') ? 'kk' : 'ru'
  end

  private

  def local_reason
    return 'appointment_not_open' unless @appointment.status == 'scheduled' && @appointment.starts_at.future?
    return 'provider_move_open' if Integrations::Medelement::AppointmentMoveState.open?(@appointment)
    return 'provider_command_open' if provider_command_open?

    nil
  end

  def provider_command_open?
    Integrations::Medelement::ProviderCommand.unfinished.exists?(account_id: @appointment.account_id, appointment_id: @appointment.id)
  end

  def recipient_reason(setting)
    return 'missing_recipient' unless recipient_available?
    return 'suppressed_contact' if suppressed?
    return 'ambiguous_phone' if ambiguous_phone?
    return 'number_not_allowlisted' unless setting.allows_number?(number)
    return 'missing_admin_context' unless admin_context?

    nil
  end

  def recipient_available?
    contact&.account_id == @appointment.account_id && number.present?
  end

  def admin_context?
    conversation && admin && @appointment.account.feature_enabled?('crm_tasks')
  end

  def suppressed?
    Reminders::SuppressedContactPolicy.suppressed_contact_for(@appointment).present? ||
      Reminders::BooleanParam.truthy?(contact.custom_attributes.to_h['outbound_opt_out'])
  end

  def ambiguous_phone?
    appointment_phone = Contacts::PhoneNumberNormalizer.normalize(@appointment.client_phone, default_country: 'KZ')
    return true if @appointment.client_phone.present? && appointment_phone != number
    return true if Reminders::PatientSubjectGuard.separate_patient?(@appointment) && @appointment.patient_contact_id.blank?

    account_id = @appointment.account_id
    Contacts::SharedPhone.primary_holder(account_id: account_id, phone: number, excluding: contact.id).present? ||
      ContactPhone.shared_links.exists?(account_id: account_id, phone_number: number)
  end

  def whatsapp_reason
    return 'whatsapp_decided' if whatsapp_decided?
    return 'waiting_for_whatsapp' if whatsapp_in_flight?

    nil
  end

  def whatsapp_decided?
    related_requests.exists?(status: WA_DECISIONS) ||
      touches.where("metadata ->> 'cancelled_via' = 'incoming_reply'").exists? ||
      whatsapp_reply?
  end

  def whatsapp_reply?
    delivery_key = Reminder::DELIVERY_MATERIALIZED_MESSAGE_ID_KEY
    materialized_ids = touches.pluck(Arel.sql("metadata ->> '#{delivery_key}'")).compact.map(&:to_i)
    confirmation_ids = related_requests.where.not(delivery_message_id: nil).pluck(:delivery_message_id)
    return false if materialized_ids.empty? && confirmation_ids.empty?

    messages = Message.where(account_id: @appointment.account_id, private: false)
    sent_ids, conversations = messages.joins(:inbox).where(id: materialized_ids | confirmation_ids, inboxes: { channel_type: WA_CHANNELS })
                                      .pluck(:id, :conversation_id).transpose
    return false if sent_ids.blank?

    attributes = NORMALIZED_CONTENT_ATTRIBUTES_SQL
    messages.incoming.where(sender_type: 'Contact', conversation_id: conversations)
            .exists?(["#{attributes} ->> 'in_reply_to' IN (?)", sent_ids.map(&:to_s)])
  end

  def related_requests
    scope = ConfirmationRequest.where(account_id: @appointment.account_id)
    scope.where(reminder_id: touches.select(:id)).or(
      scope.where(subject: @appointment).where("COALESCE(metadata ->> 'medelement_provider_command_id', '') = ''")
    )
  end

  def whatsapp_in_flight?
    touches.where(scheduled_at: ..Time.current).includes(:target_inbox, conversation: :inbox).any? { |touch| sending_whatsapp?(touch) }
  end

  def sending_whatsapp?(touch)
    return false unless whatsapp_channel?(touch)

    touch.processing? || WA_IN_FLIGHT.include?(touch.delivery_stage) || (touch.pending? && touch.delivery_stage.blank?)
  end

  def whatsapp_channel?(touch)
    inbox = touch.target_inbox || touch.conversation&.inbox
    WA_CHANNELS.include?(inbox&.channel_type)
  end

  def touches
    @touches ||= Reminder.where(account_id: @appointment.account_id, remindable_type: @appointment.class.name)
                         .where("remindable_id = :id OR metadata -> 'coalesced_appointment_ids' @> :ids",
                                id: @appointment.id, ids: [@appointment.id].to_json)
  end
end
