module Scheduling::PayloadBuilder
  module_function

  def appointment(appointment, dialog_context: nil, medelement_cancellation_modes: nil)
    conversation = available_conversation(appointment.conversation)
    explicit_communication_thread = conversation&.communication_thread
    legacy_chat_conversation = conversation || appointment_chat_conversation(appointment, dialog_context)
    legacy_communication_thread = appointment_communication_thread(appointment, legacy_chat_conversation, dialog_context)

    {
      id: appointment.id,
      account_id: appointment.account_id,
      resource_id: appointment.resource_id,
      resource_name: appointment.resource&.name,
      contact_id: appointment.contact_id,
      crm_deal_id: appointment.crm_deal_id,
      attendance_confirmed_at: appointment.attendance_confirmed_at&.iso8601,
      actual_attended: Crm::Appointments::Facts.attended?(appointment),
      patient_contact_id: appointment.patient_contact_id,
      patient_context_contact_id: appointment.patient_contact_id || appointment.contact_id,
      patient_contact_name: [appointment.patient_contact&.name, appointment.patient_contact&.last_name,
                             appointment.patient_contact&.middle_name].compact_blank.join(' ').presence,
      service_id: appointment.service_id,
      service_ids: appointment.custom_attributes['service_ids'].presence || Array(appointment.service_id).compact,
      services: appointment.custom_attributes['services'].presence || [],
      company_id: appointment.company_id,
      conversation_id: conversation&.id,
      conversation_display_id: conversation&.display_id,
      appointment_conversation_id: conversation&.id,
      appointment_conversation_display_id: conversation&.display_id,
      appointment_communication_thread_id: explicit_communication_thread&.id,
      appointment_communication_thread_display_id: explicit_communication_thread&.display_id,
      conversation_creation_supported: true,
      external_conversation_creation_supported: true,
      communication_thread_id: legacy_communication_thread&.id,
      communication_thread_display_id: legacy_communication_thread&.display_id,
      chat_conversation_id: legacy_chat_conversation&.id,
      chat_conversation_display_id: legacy_chat_conversation&.display_id,
      created_by_id: appointment.created_by_id,
      owner_id: appointment.owner_id,
      service_name_snapshot: appointment.service_name_snapshot,
      service_type_snapshot: appointment.service_type_snapshot,
      service_duration_min_snapshot: appointment.service_duration_min_snapshot,
      starts_at: appointment.starts_at&.iso8601,
      ends_at: appointment.ends_at&.iso8601,
      duration_min: appointment.duration_min,
      status: appointment.status,
      appointment_type: appointment.appointment_type,
      client_first_name: appointment.client_first_name,
      client_last_name: appointment.client_last_name,
      client_middle_name: appointment.client_middle_name,
      client_name: appointment.client_name,
      client_phone: appointment.client_phone,
      client_identifier: Contacts::IinPrivacy.mask_identifier(appointment.client_identifier),
      client_birth_date: appointment.client_birth_date&.iso8601,
      client_gender: appointment.client_gender,
      client_comment: appointment.client_comment,
      source: appointment.source,
      external_ref: appointment.external_ref,
      idempotency_key: appointment.idempotency_key,
      service_amount: appointment.service_amount,
      custom_attributes: Contacts::IinPrivacy.mask_attributes_hash(appointment.custom_attributes),
      created_at: appointment.created_at&.iso8601,
      updated_at: appointment.updated_at&.iso8601
    }.merge(appointment_compatibility_fields)
      .merge(
        Integrations::Medelement::AppointmentProviderStatus.payload(appointment),
        Integrations::Medelement::AppointmentMoveState.payload(appointment)
      ).tap do |payload|
      receipt = Integrations::Medelement::ProviderCommandReceiptBuilder.build(
        command: appointment.medelement_provider_command_receipt
      )
      payload[:provider_command_receipt] = receipt if receipt.present?
      crm_link_result = appointment.custom_attributes.to_h[Crm::Appointments::LinkService::RESULT_ATTRIBUTE]
      payload[:crm_link_result] = crm_link_result if crm_link_result.present?
      cancellation_mode = medelement_cancellation_mode(appointment, medelement_cancellation_modes)
      payload[:medelement_cancellation_mode] = cancellation_mode if cancellation_mode
      reception_code = Integrations::Medelement::LocalCancellation.reception_code(appointment) ||
                       receipt&.dig(:command, :provider_reception_code).presence
      payload[:medelement_reception_code] = reception_code.to_s if reception_code.present?
    end
  end

  def appointments(records)
    dialog_context = Scheduling::AppointmentDialogContextLoader.new(records).perform
    cancellation_modes = {}
    records.map do |record|
      appointment(record, dialog_context: dialog_context, medelement_cancellation_modes: cancellation_modes)
    end
  end

  # Tells the UI whether cancelling this MedElement-linked appointment removes the reception there
  # ('provider_removal') or stays in OneLink ('local_only'); the hook setting is read once per account.
  def medelement_cancellation_mode(appointment, cache = nil)
    local_cancellation = Integrations::Medelement::LocalCancellation
    return unless local_cancellation.linked?(appointment)

    cache ||= {}
    remove = cache.fetch(appointment.account_id) do
      cache[appointment.account_id] = local_cancellation.remove_reception_on_cancel?(appointment.account_id)
    end
    local_cancellation.cancellation_mode(appointment, remove_reception_on_cancel: remove)
  end

  def available_conversation(conversation)
    conversation if conversation&.inbox.present?
  end

  def appointment_chat_conversation(appointment, dialog_context = nil)
    return dialog_context.dig(appointment.id, :chat_conversation) if dialog_context&.key?(appointment.id)

    thread = appointment_communication_thread(appointment, nil)
    return thread_primary_conversation(thread) if thread.present?

    return if appointment.contact_id.blank?

    appointment.account.conversations
               .where(contact_id: appointment.contact_id)
               .order(last_activity_at: :desc, id: :desc)
               .first
  end

  def appointment_communication_thread(appointment, chat_conversation, dialog_context = nil)
    return dialog_context.dig(appointment.id, :communication_thread) if dialog_context&.key?(appointment.id)

    return appointment.conversation.communication_thread if appointment.conversation.present?
    return chat_conversation.communication_thread if chat_conversation&.communication_thread.present?
    return if chat_conversation.present?
    return if appointment.contact_id.blank?

    CommunicationThread
      .where(account_id: appointment.account_id, contact_id: appointment.contact_id)
      .order(last_activity_at: :desc, id: :desc)
      .first
  end

  def thread_primary_conversation(thread)
    return if thread.blank?

    link = thread.communication_thread_conversations
                 .includes(:conversation)
                 .order(primary: :desc, id: :desc)
                 .first
    link&.conversation
  end

  def break_rule(rule)
    {
      id: rule.id,
      account_id: rule.account_id,
      resource_id: rule.resource_id,
      weekday: rule.weekday,
      start_minute: rule.start_minute,
      end_minute: rule.end_minute,
      title: rule.title,
      active: rule.active,
      created_at: rule.created_at&.iso8601,
      updated_at: rule.updated_at&.iso8601
    }
  end

  def calendar(payload)
    {
      view: payload[:view],
      range: payload[:range],
      resources: payload[:resources].map { |item| resource(item) },
      work_rules: payload[:work_rules].map { |item| work_rule(item) },
      break_rules: payload[:break_rules].map { |item| break_rule(item) },
      holidays: payload[:holidays].map { |item| holiday(item) },
      workday_overrides: payload[:workday_overrides].map { |item| workday_override(item) },
      time_offs: payload[:time_offs].map { |item| time_off(item) },
      appointments: appointments(payload[:appointments]),
      slots: payload[:slots]
    }.merge(calendar_compatibility_fields)
  end

  def contact(contact)
    {
      id: contact.id,
      account_id: contact.account_id,
      company_id: contact.company_id,
      full_name: [contact.name, contact.last_name, contact.middle_name].compact_blank.join(' '),
      first_name: contact.name,
      last_name: contact.last_name,
      middle_name: contact.middle_name,
      phone: contact.phone_number,
      identifier: if contact.identifier.present?
                    Contacts::IinPrivacy.mask_identifier(contact.identifier)
                  else
                    Contacts::IinPrivacy.mask_explicit_iin_value(contact.custom_attributes['iin'])
                  end,
      birth_date: contact.custom_attributes['birth_date'],
      gender: contact.custom_attributes['gender'],
      notifications_muted: contact.notifications_muted,
      custom_attributes: Contacts::IinPrivacy.mask_attributes_hash(contact.custom_attributes),
      created_at: contact.created_at&.iso8601,
      updated_at: contact.updated_at&.iso8601
    }
  end

  def holiday(holiday)
    {
      id: holiday.id,
      account_id: holiday.account_id,
      date: holiday.date&.iso8601,
      title: holiday.title,
      recurring_yearly: holiday.recurring_yearly,
      working_day_override: holiday.working_day_override,
      custom_attributes: holiday.custom_attributes,
      created_at: holiday.created_at&.iso8601,
      updated_at: holiday.updated_at&.iso8601
    }
  end

  def public_resource(resource, provider_schedule: nil)
    resource(resource, provider_schedule: provider_schedule, public_names: true)
  end

  def resource(resource, provider_schedule: nil, public_names: false)
    attrs = resource.custom_attributes
    attrs = attrs.to_h.except(*Scheduling::Resource::PUBLIC_DISPLAY_NAME_KEYS) if public_names && attrs.is_a?(Hash)

    {
      id: resource.id,
      account_id: resource.account_id,
      user_id: resource.user_id,
      name: public_names ? resource.public_display_name : resource.name,
      specialty: resource.specialty,
      photo_url: resource.photo_url,
      description: resource.description,
      color: resource.color,
      timezone: resource.timezone,
      inherit_working_hours_from_account: resource.inherit_working_hours_from_account?,
      slot_duration_min: resource.slot_duration_min,
      active: resource.active,
      custom_attributes: attrs,
      created_at: resource.created_at&.iso8601,
      updated_at: resource.updated_at&.iso8601
    }.merge(compensation_compatibility_fields)
      .tap { |payload| payload[:provider_schedule] = provider_schedule if provider_schedule }
  end

  def product(product)
    {
      id: product.id,
      account_id: product.account_id,
      name: product.name,
      item_type: product.item_type,
      code: product.code,
      article: product.article,
      category: product.category,
      uom: product.uom,
      description: product.description,
      price: product.price,
      wholesale_price: product.wholesale_price,
      kaspi_price: product.kaspi_price,
      buy_price: product.buy_price,
      min_price: product.min_price,
      currency: product.currency,
      stock: product.stock.to_f,
      reserve: product.reserve.to_f,
      in_transit: product.in_transit.to_f,
      quantity: product.quantity.to_f,
      available_now: product.available_now,
      active: product.active,
      external_source: product.external_source,
      external_id: product.external_id,
      parent_external_id: product.parent_external_id,
      barcodes: product.barcodes || [],
      characteristics: product.characteristics || [],
      sale_prices: product.sale_prices || [],
      store_stocks: product.store_stocks || [],
      custom_attributes: product.custom_attributes || {},
      synced_at: product.synced_at&.iso8601,
      created_at: product.created_at&.iso8601,
      updated_at: product.updated_at&.iso8601
    }
  end

  def service(service, prices: nil)
    {
      id: service.id,
      account_id: service.account_id,
      name: service.name,
      base_price: service.base_price,
      duration_min: service.duration_min,
      category: service.category,
      direction: service.direction,
      service_type: service.service_type,
      description: service.description,
      active: service.active,
      custom_attributes: service.custom_attributes,
      prices: Array(prices || service.try(:prices)).map { |item| service_price(item) },
      created_at: service.created_at&.iso8601,
      updated_at: service.updated_at&.iso8601
    }
  end

  def service_price(price)
    {
      id: price.id,
      account_id: price.account_id,
      service_id: price.service_id,
      resource_id: price.resource_id,
      price: price.price,
      active: price.active,
      created_at: price.created_at&.iso8601,
      updated_at: price.updated_at&.iso8601
    }.merge(compensation_compatibility_fields)
  end

  def appointment_compatibility_fields
    return {} unless Scheduling::FinanceApiCompatibility.active?

    {
      compensation_type_snapshot: nil,
      compensation_value_snapshot: 0,
      compensation_percent_snapshot: 0,
      prepaid_amount: 0,
      prepaid_payment_method: nil,
      settlement_amount: 0,
      settlement_payment_method: nil,
      payments: [],
      expense: nil
    }
  end

  def compensation_compatibility_fields
    return {} unless Scheduling::FinanceApiCompatibility.active?

    {
      compensation_type: nil,
      compensation_value: 0,
      compensation_percent: 0
    }
  end

  def calendar_compatibility_fields
    return {} unless Scheduling::FinanceApiCompatibility.active?

    { payments: [], expenses: [] }
  end

  def time_off(time_off)
    {
      id: time_off.id,
      account_id: time_off.account_id,
      resource_id: time_off.resource_id,
      kind: time_off.kind,
      starts_at: time_off.starts_at&.iso8601,
      ends_at: time_off.ends_at&.iso8601,
      title: time_off.title,
      notes: time_off.notes,
      custom_attributes: time_off.custom_attributes,
      created_at: time_off.created_at&.iso8601,
      updated_at: time_off.updated_at&.iso8601
    }
  end

  def work_rule(rule)
    {
      id: rule.id,
      account_id: rule.account_id,
      resource_id: rule.resource_id,
      weekday: rule.weekday,
      start_minute: rule.start_minute,
      end_minute: rule.end_minute,
      active: rule.active,
      created_at: rule.created_at&.iso8601,
      updated_at: rule.updated_at&.iso8601
    }
  end

  def workday_override(item)
    {
      id: item.id,
      account_id: item.account_id,
      resource_id: item.resource_id,
      date: item.date&.iso8601,
      start_minute: item.start_minute,
      end_minute: item.end_minute,
      break_start_minute: item.break_start_minute,
      break_end_minute: item.break_end_minute,
      break_title: item.break_title,
      custom_attributes: item.custom_attributes,
      created_at: item.created_at&.iso8601,
      updated_at: item.updated_at&.iso8601
    }
  end
end
