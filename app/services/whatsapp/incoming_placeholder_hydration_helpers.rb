module Whatsapp::IncomingPlaceholderHydrationHelpers
  MEDIA_MESSAGE_TYPES = %w[audio document image sticker video].freeze

  private

  def recoverable_follow_up?(message)
    !outgoing_echo && !@history_import && message.present? && !unsupported_whatsapp_message?(message) && !error_webhook_event?(message)
  end

  def hydrate_recoverable_placeholder(placeholder, message)
    return false unless placeholder&.whatsapp_recoverable_placeholder? && recoverable_follow_up?(message)
    return false unless admitted_for_placeholder_hydration?(placeholder)

    hydrated = message_type == 'contacts' ? hydrate_contacts_placeholder(placeholder, message) : hydrate_single_placeholder(placeholder, message)
    return false unless hydrated

    @message = placeholder
    ActiveRecord.after_all_transactions_commit { after_message_persisted(placeholder) }
    true
  end

  def admitted_for_placeholder_hydration?(placeholder)
    set_contact if @contact.blank?
    @contact.present? && !@contact.blocked? && !(placeholder.sender.is_a?(Contact) && placeholder.sender.blocked?)
  end

  def hydrate_single_placeholder(placeholder, message)
    media = prepare_hydration_media(message)
    return false if media == :invalid || (message_type == 'location' && message['location'].blank?)

    placeholder.with_lock do
      next false unless placeholder.whatsapp_recoverable_placeholder? && placeholder.attachments.empty?

      apply_single_placeholder_hydration!(placeholder, message, media)
    end
  end

  def apply_single_placeholder_hydration!(placeholder, message, media)
    blob = upload_hydration_blob!(media) if media
    assign_hydrated_attributes(placeholder, message, media_caption: media&.[](:caption))
    attach_hydration_attachment(placeholder, blob)
    placeholder.save!
    true
  rescue StandardError
    purge_uploaded_blob_object(blob)
    raise
  end

  def hydrate_contacts_placeholder(placeholder, message)
    contacts = Array(message['contacts'])
    return false if contacts.blank?

    extras = []
    hydrated = placeholder.with_lock do
      next false unless placeholder.whatsapp_recoverable_placeholder? && placeholder.attachments.empty?

      assign_hydrated_attributes(placeholder, contact_payload(message, contacts.first), reply_source: message)
      attach_contact(contacts.first, placeholder)
      placeholder.save!
      extras = create_remaining_contact_cards!(placeholder, message, contacts)
      true
    end
    extras.each { |extra| ActiveRecord.after_all_transactions_commit { after_message_persisted(extra) } } if hydrated
    hydrated
  end

  def create_remaining_contact_cards!(placeholder, message, contacts)
    @conversation = placeholder.conversation
    contacts.drop(1).each_with_index.filter_map do |contact, offset|
      card_source_id = contact_message_source_id(message, offset + 1, contacts.size)
      next if inbox.messages.exists?(source_id: card_source_id)

      create_message(contact_payload(message, contact), source_id: card_source_id)
      attach_contact(contact, @message)
      @message.save!
      @message
    end
  end

  def contact_payload(message, contact)
    contact.to_h.with_indifferent_access.merge(timestamp: message[:timestamp], type: 'contacts')
  end

  def prepare_hydration_media(message)
    return nil unless MEDIA_MESSAGE_TYPES.include?(message_type)

    payload = message[message_type.to_sym]
    return :invalid unless payload.is_a?(Hash) && payload.present?

    file = download_attachment_file(payload)
    file.present? ? { payload: payload, file: file, caption: payload[:caption] } : :invalid
  end

  def upload_hydration_blob!(media)
    rewind_io(media[:file])
    ActiveStorage::Blob.create_and_upload!(
      io: media[:file], filename: attachment_filename(media[:payload], media[:file]),
      content_type: attachment_content_type(media[:payload], media[:file])
    )
  end

  def attach_hydration_attachment(target, blob)
    return attach_location(target) if blob.blank? && message_type == 'location'
    return if blob.blank?

    target.attachments.new(account_id: target.account_id, file_type: file_content_type(message_type), file: blob).skip_storage_limit_validation!
  end

  def assign_hydrated_attributes(placeholder, message, media_caption: nil, reply_source: message)
    process_in_reply_to(reply_source)
    new_attrs = message_content_attributes(message)
    new_attrs[:in_reply_to_external_id] = @in_reply_to_external_id if @in_reply_to_external_id.present?
    content = normalized_greeting_content(message, new_attrs)
    content = media_caption if content.nil? && media_caption.present?
    placeholder.apply_whatsapp_placeholder_hydration(content: content, attributes: new_attrs, provider_time: provider_message_time(message))
  end

  def purge_uploaded_blob_object(blob)
    blob&.service&.delete(blob.key)
  rescue StandardError
    nil
  end

  def rewind_io(io)
    io.rewind if io.respond_to?(:rewind) && (!io.respond_to?(:closed?) || !io.closed?)
  end
end
