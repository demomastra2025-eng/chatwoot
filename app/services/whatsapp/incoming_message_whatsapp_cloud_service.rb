# https://docs.360dialog.com/whatsapp-api/whatsapp-api/media
# https://developers.facebook.com/docs/whatsapp/api/media/

class Whatsapp::IncomingMessageWhatsappCloudService < Whatsapp::IncomingMessageBaseService
  class PreparedAttachmentError < StandardError; end

  attr_reader :prepared_attachment

  # rubocop:disable Metrics/ParameterLists
  def initialize(
    inbox:,
    params:,
    outgoing_echo: nil,
    prepared_attachment: nil,
    require_prepared_attachment: false,
    history_import: false
  )
    @prepared_attachment = prepared_attachment
    @require_prepared_attachment = require_prepared_attachment
    @history_import = history_import == true
    super(inbox: inbox, params: params, outgoing_echo: outgoing_echo)
  end
  # rubocop:enable Metrics/ParameterLists

  def perform
    super
    process_inbound_flow_response
  ensure
    flush_deferred_hydration_update_event
    @fallback_prepared_attachment&.close
  end

  private

  def message_content_attributes(message)
    attributes = super
    return attributes unless @history_import

    history_status = message.dig(:history_context, :status).presence || message[:status]
    attributes.merge(
      imported_history: true,
      whatsapp_history_import: true,
      whatsapp_history_status: history_status,
      whatsapp_history_original_type: message[:type]
    ).compact
  end

  def process_statuses
    status_payload = @processed_params[:statuses]&.first
    status_payload[:status] = 'read' if status_payload&.[](:status) == 'played'
    super
    log_failed_status_error(status_payload)
  end

  def log_failed_status_error(status_payload)
    return unless status_payload.is_a?(Hash) && status_payload[:status].to_s == 'failed'

    error = Array(status_payload[:errors]).first
    return unless error.is_a?(Hash)

    formatted = Whatsapp::CloudErrorLogFormatter.format(
      error: error,
      channel: inbox.channel,
      context: { event: 'delivery_status_failed', inbox_id: inbox.id, message_id: @message&.id }
    )
    Rails.logger.warn(formatted) if formatted.present?
  end

  def after_message_persisted(message)
    super
    return unless resolve_confirmation_reply?(message)

    Confirmations::WhatsappReplyResolver.new(
      account: inbox.account,
      conversation: message.conversation,
      message: message
    ).perform
  rescue StandardError => e
    Rails.logger.warn("[WhatsApp Cloud] Confirmation reply resolution failed: #{e.class}: #{e.message}")
  end

  def resolve_confirmation_reply?(message)
    @message_persisted_for_downstream && !Current.suppress_runtime_events && !outgoing_echo &&
      message&.incoming? && !message.whatsapp_recoverable_placeholder?
  end

  def process_inbound_flow_response
    return if skip_inbound_flow_processing?

    Whatsapp::Flows::InboundResponseProcessor.new(inbox: inbox, message: @message).perform
  rescue StandardError => e
    Rails.logger.warn("[WhatsApp Cloud] Inbound Flow response processing failed: #{e.class}: #{e.message}")
  end

  def skip_inbound_flow_processing?
    return true if @history_import || Current.suppress_runtime_events || outgoing_echo
    return true unless incoming_flow_response_payload?

    @message.blank? || !@message.incoming? || Message.attributes_hash(@message.content_attributes)['whatsapp_flow_response'].blank?
  end

  def incoming_flow_response_payload?(message = messages_data&.first)
    message.is_a?(Hash) && message[:type].to_s == 'interactive' &&
      (message.dig(:interactive, :type).to_s == 'nfm_reply' || message.dig(:interactive, :nfm_reply).present?)
  end

  def defer_hydration_update_if_needed(placeholder, message)
    return if @history_import || Current.suppress_runtime_events || outgoing_echo || !incoming_flow_response_payload?(message)
    return if Message.attributes_hash(placeholder.content_attributes)['whatsapp_flow_response'].blank?

    (@deferred_hydration_update_message = placeholder).defer_next_update_event!
  end

  def flush_deferred_hydration_update_event
    msg = @deferred_hydration_update_message
    @deferred_hydration_update_message = nil
    return if msg.blank?
    return msg.defer_update_event = false if msg.defer_update_event
    return unless deferred_hydration_update_needed?(msg)

    msg.send_update_event
  end

  def deferred_hydration_update_needed?(msg)
    return false if msg.update_event_dispatched? || Current.suppress_runtime_events || msg.skip_runtime_events

    attrs = Message.attributes_hash(Message.where(id: msg.id).pick(:content_attributes))
    attrs['whatsapp_flow_booking'].blank? && attrs['whatsapp_flow_intake'].blank?
  end

  def contact_message_source_id(message, index, _contacts_count = nil)
    index.zero? ? message[:id].to_s : "#{message[:id]}:contact:#{index}"
  end

  def processed_params
    @processed_params ||= params[:entry].try(:first).try(:[], 'changes').try(:first).try(:[], 'value')
  end

  def update_message_with_status(message, status)
    super { assign_delivery_metadata(message, status) }
    # The usage insert takes an account FK lock. Captain locks the account before the reminder.
    ActiveRecord.after_all_transactions_commit do
      Whatsapp::RecordUsageDeliveryService.new(inbox: inbox, message: message, status: status).perform
    end
  end

  def assign_delivery_metadata(message, status)
    status = status.to_h.with_indifferent_access
    delivery_metadata = normalized_delivery_metadata(status)
    return if delivery_metadata.empty?

    content_attributes = Message.attributes_hash(message.content_attributes).deep_stringify_keys
    existing_delivery_metadata = Message.attributes_hash(content_attributes['whatsapp_delivery']).deep_stringify_keys
    updated_delivery_metadata = existing_delivery_metadata.merge(delivery_metadata)
    message.content_attributes = content_attributes.merge('whatsapp_delivery' => updated_delivery_metadata)
  end

  def normalized_delivery_metadata(status)
    metadata = { 'status' => status[:status], 'timestamp' => status[:timestamp] }.compact
    timestamp = status[:timestamp]
    metadata['delivered_timestamp'] = timestamp if status[:status].to_s == 'delivered' && timestamp.present?

    pricing = status[:pricing].to_h.with_indifferent_access.slice(:billable, :category, :type, :pricing_model)
    metadata['pricing'] = pricing.deep_stringify_keys if pricing.present?

    origin_type = status.dig(:conversation, :origin, :type)
    metadata['conversation_origin_type'] = origin_type if origin_type.present?
    metadata
  end

  def download_attachment_file(attachment_payload)
    download = prepared_attachment || @fallback_prepared_attachment || prepare_fallback_attachment!
    raise PreparedAttachmentError, 'Prepared WhatsApp media did not match the attachment' unless download.matches?(attachment_payload)
    raise PreparedAttachmentError, 'Prepared WhatsApp media file is unavailable' if download.file.blank?

    rewind_io(download.file)
    download.file
  end

  def prepare_fallback_attachment!
    raise PreparedAttachmentError, 'Prepared WhatsApp media is required for live webhook dispatch' if @require_prepared_attachment

    @fallback_prepared_attachment = Whatsapp::CloudMediaDownload.prepare(
      channel: inbox.channel,
      params: params,
      outgoing_echo: outgoing_echo
    )
    raise PreparedAttachmentError, 'WhatsApp media payload could not be prepared' if @fallback_prepared_attachment.blank?

    @fallback_prepared_attachment.download!
    @fallback_prepared_attachment
  end
end
