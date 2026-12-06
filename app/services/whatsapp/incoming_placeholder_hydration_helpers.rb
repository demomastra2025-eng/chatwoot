module Whatsapp::IncomingPlaceholderHydrationHelpers
  MEDIA_MESSAGE_TYPES = %w[audio document image sticker video].freeze

  private

  def recoverable_follow_up?(message)
    !outgoing_echo && !@history_import && message.present? && !unsupported_whatsapp_message?(message) && !error_webhook_event?(message)
  end

  def hydrate_recoverable_placeholder(placeholder, message)
    return false unless placeholder_hydratable?(placeholder, message)

    extras = message_type == 'contacts' ? hydrate_contacts_placeholder(placeholder, message) : hydrate_single_placeholder(placeholder, message)
    return false unless extras

    @message = placeholder
    @message_persisted_for_downstream = true
    [placeholder, *extras].each { |msg| ActiveRecord.after_all_transactions_commit { after_message_persisted(msg) } }
    true
  end

  def placeholder_hydratable?(placeholder, message)
    return false unless placeholder&.whatsapp_recoverable_placeholder? && recoverable_follow_up?(message)

    set_contact if @contact.blank?
    @contact.present? && !@contact.blocked? && !placeholder_sender_blocked?(placeholder)
  end

  def locked_contacts_admitted?(placeholder = nil)
    ids = admission_contact_ids(placeholder)
    return false if ids.empty?

    contacts = Contact.where(id: ids).order(:id).lock('FOR SHARE').to_a
    contacts.size == ids.size && contacts.none?(&:blocked?)
  end

  def admission_contact_ids(msg)
    ([@contact&.id, @conversation&.contact_id] + (msg ? placeholder_contact_ids(msg) : [])).compact.uniq.sort
  end

  def placeholder_contact_ids(msg)
    [(msg.sender_id if msg.sender_type == 'Contact'), Conversation.where(id: msg.conversation_id).pick(:contact_id)]
  end

  def with_locked_placeholder(placeholder) = placeholder.with_lock { locked_ready?(placeholder) ? yield : nil }
  def locked_ready?(msg) = msg.whatsapp_recoverable_placeholder? && msg.attachments.empty? && locked_contacts_admitted?(msg)

  def hydrate_single_placeholder(placeholder, message)
    return nil if (media = prepare_hydration_media(message)) == :invalid || (message_type == 'location' && message['location'].blank?)

    with_locked_placeholder(placeholder) { apply_single_placeholder_hydration!(placeholder, message, media) }
  end

  def apply_single_placeholder_hydration!(placeholder, message, media)
    blob = upload_hydration_blob!(placeholder, media) if media
    assign_hydrated_attributes(placeholder, message, media_caption: media&.fetch(:caption, nil))
    attach_hydration_media(placeholder, blob)
    defer_hydration_update_if_needed(placeholder, message)
    placeholder.save!
    []
  rescue StandardError
    placeholder.purge_pending_hydration_blob!
    @deferred_hydration_update_message = nil
    raise
  end

  def upload_hydration_blob!(placeholder, media)
    rewind_io(media[:file])
    blob = ActiveStorage::Blob.build_after_unfurling(io: media[:file], filename: attachment_filename(media[:payload], media[:file]),
                                                     content_type: attachment_content_type(media[:payload], media[:file]))
    placeholder.register_pending_hydration_blob(blob)
    rewind_io(media[:file])
    blob.upload_without_unfurling(media[:file])
    blob.save! && blob
  end

  def hydrate_contacts_placeholder(placeholder, message)
    return nil if (contacts = Array(message['contacts'])).blank?

    with_locked_placeholder(placeholder) do
      assign_hydrated_attributes(placeholder, contact_payload(message, contacts.first), reply_source: message)
      attach_contact(contacts.first, placeholder)
      placeholder.save!
      create_remaining_contact_cards!(placeholder, message, contacts)
    end
  end

  def create_remaining_contact_cards!(placeholder, message, contacts)
    @conversation = placeholder.conversation
    contacts.drop(1).each_with_index.filter_map do |contact, offset|
      card_source_id = contact_message_source_id(message, offset + 1, contacts.size)
      next if inbox.messages.exists?(source_id: card_source_id)

      create_message(contact_payload(message, contact), source_id: card_source_id)
      @message.preserve_conversation_activity = true
      attach_contact(contact, @message)
      @message.save! && @message
    end
  end

  def prepare_hydration_media(message)
    return nil unless MEDIA_MESSAGE_TYPES.include?(message_type)

    payload = message[message_type.to_sym]
    file = payload.is_a?(Hash) && payload.present? ? download_attachment_file(payload) : nil
    file.present? ? { payload: payload, file: file, caption: payload[:caption] } : :invalid
  end

  def attach_hydration_media(target, blob)
    return attach_location(target) if blob.blank? && message_type == 'location'
    return if blob.blank?

    target.attachments.new(account_id: target.account_id, file_type: file_content_type(message_type), file: blob).skip_storage_limit_validation!
  end

  def assign_hydrated_attributes(placeholder, message, media_caption: nil, reply_source: message)
    process_in_reply_to(reply_source)
    new_attrs = message_content_attributes(message).merge(in_reply_to_external_id: @in_reply_to_external_id.presence).compact
    content = normalized_greeting_content(message, new_attrs)
    placeholder.apply_whatsapp_placeholder_hydration(content: content.nil? ? media_caption : content, attributes: new_attrs,
                                                     provider_time: provider_message_time(message))
  end

  def placeholder_sender_blocked?(placeholder) = placeholder.sender.is_a?(Contact) && placeholder.sender.blocked?
  def contact_payload(message, contact) = contact.to_h.with_indifferent_access.merge(timestamp: message[:timestamp], type: 'contacts')
  def defer_hydration_update_if_needed(_placeholder, _message) = nil
  def rewind_io(io) = (io.rewind if io.respond_to?(:rewind) && (!io.respond_to?(:closed?) || !io.closed?))
end
