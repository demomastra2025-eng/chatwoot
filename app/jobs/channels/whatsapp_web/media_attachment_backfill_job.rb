class Channels::WhatsappWeb::MediaAttachmentBackfillJob < MutexApplicationJob
  MAX_ATTEMPTS = 3
  RETRY_DELAY = 30.seconds

  queue_as :whatsappweb_history

  retry_on ActiveRecord::ConnectionTimeoutError, wait: 3.seconds, attempts: 10
  retry_on ActiveRecord::Deadlocked, wait: 2.seconds, attempts: 8

  def perform(channel_id, source_id, record_payload = {}, attempt_number = 1)
    return if source_id.blank?

    lock_key = "WHATSAPP_WEB_MEDIA_BACKFILL_MUTEX::#{channel_id}::#{Digest::SHA256.hexdigest(source_id.to_s)}"
    with_lock(lock_key, 3.minutes) { backfill(channel_id, source_id, record_payload, attempt_number) }
  end

  private

  def backfill(channel_id, source_id, record_payload, attempt_number)
    channel = eligible_channel(channel_id)
    return if channel.blank? || source_revoked?(channel, source_id)

    message = find_backfill_message(channel, source_id, record_payload, attempt_number)
    return if message.blank?

    identity = Messages::HistoryMediaIdentity.new(message)
    return unless identity.current?(message)

    record = provider_media_record(channel, source_id.to_s, record_payload, message: message)
    return if message_revoked?(message)

    attachment_payload = extract_attachment_payload(record)
    return retry_later(channel, source_id, record_payload, attempt_number) if attachment_payload.blank?

    attach_or_retry(channel: channel, message: message, identity: identity, attachment_payload: attachment_payload,
                    record: record, source_id: source_id, record_payload: record_payload, attempt_number: attempt_number)
  end

  def find_backfill_message(channel, source_id, record_payload, attempt_number)
    return if source_revoked?(channel, source_id)

    message = Message.find_by(source_id: source_id.to_s, inbox_id: channel.inbox.id)
    return retry_later(channel, source_id, record_payload, attempt_number) && nil if message.blank?

    message unless message.attachments.any? || message_revoked?(message)
  end

  def eligible_channel(channel_id)
    channel = Channel::WhatsappWeb.find_by(id: channel_id)
    return if channel.blank? || channel.inbox.blank? || channel.inbox.deleting? || channel.lifecycle_state == 'deleting'
    return unless channel.account.active?

    channel
  end

  def attach_or_retry(context)
    provider_payload, active_record = resolve_provider_media(context)
    if provider_attachment_available?(provider_payload)
      return attach_provider_media!(context, extract_attachment_payload(active_record), provider_payload)
    end
    return if message_revoked?(context[:message])

    decrypted_file, file_type, attempted_decryption = decrypt_backfill_media(context)
    return save_backfill_attachment!(context, file_type, decrypted_file) if decrypted_file.present?
    return if message_revoked?(context[:message]) || (provider_attachment_unavailable?(provider_payload) && !attempted_decryption)

    retry_later(context[:channel], context[:source_id], context[:record_payload], context[:attempt_number])
  end

  def resolve_provider_media(context)
    payload = fetch_provider_media(context[:channel], context[:record], context[:source_id], message: context[:message])
    return [payload, context[:record]] if skip_provider_media_refetch?(context, payload)

    refetched = memoized_refetched_record(context)
    return [payload, context[:record]] unless retry_with_refetched_record?(context, payload, refetched)

    [fetch_provider_media(context[:channel], refetched, context[:source_id], message: context[:message]), refetched]
  end

  def skip_provider_media_refetch?(context, payload)
    message_revoked?(context[:message]) || provider_attachment_available?(payload) ||
      (provider_attachment_unavailable?(payload) && complete_record_encryption_metadata?(context[:record]))
  end

  def retry_with_refetched_record?(context, payload, refetched)
    refetched.present? && !message_revoked?(context[:message]) &&
      (!provider_attachment_unavailable?(payload) || refetched_remote_jid_changed?(context[:record], refetched))
  end

  def complete_record_encryption_metadata?(record)
    meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record)
    meta[:url].present? && meta[:media_key].present?
  end

  def refetched_remote_jid_changed?(initial_record, refetched)
    initial_jid = initial_record.to_h.deep_symbolize_keys.dig(:key, :remoteJid).to_s
    refetched_jid = refetched.to_h.deep_symbolize_keys.dig(:key, :remoteJid).to_s
    refetched_jid.present? && refetched_jid != initial_jid
  end

  def decrypt_backfill_media(context)
    return [nil, nil, false] if message_revoked?(context[:message])

    meta = backfill_encryption_metadata(context)
    return [nil, nil, false] if meta[:url].blank? || meta[:media_key].blank? || message_revoked?(context[:message])

    file_type = WhatsappWeb::MediaMimeNormalizer.file_type_for(media_kind: meta[:media_kind], mime_type: meta[:mime_type]).to_sym
    file = WhatsappWeb::MediaDecryptor.decrypt_remote_media(url: meta[:url], media_key: meta[:media_key], metadata: meta)
    [file, file_type, true]
  rescue WhatsappWeb::MediaDecryptor::DecryptionError, Down::Error => e
    Rails.logger.warn("[WHATSAPP WEB] Backfill native media decryption failed for #{context[:source_id]}: #{e.class}: #{e.message}")
    [nil, nil, true]
  end

  def backfill_encryption_metadata(context)
    raw_meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: context[:record])
    return raw_meta if raw_meta[:url].present? && raw_meta[:media_key].present?

    refetched = memoized_refetched_record(context)
    return raw_meta if refetched.blank?

    WhatsappWeb::MediaDecryptor.merge_encryption_metadata(raw_meta, WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: refetched))
  end

  def memoized_refetched_record(context)
    return context[:refetched_record] if context.key?(:refetched_record)

    context[:refetched_record] = refetch_provider_message(context[:channel], context[:source_id].to_s, context[:record], message: context[:message])
  end

  def provider_media_record(channel, source_id, record_payload, message:)
    record = record_payload.to_h
    return record if extract_attachment_payload(record).present?

    refetch_provider_message(channel, source_id, record, message: message) || record
  end

  def refetch_provider_message(channel, source_id, record, message:)
    return if message_revoked?(message)

    jid = WhatsappWeb::ProviderPayloadNormalizer.provider_lookup_remote_jid(record.to_h.deep_symbolize_keys.dig(:key, :remoteJid))
    channel.provider_service.fetch_message_by_source_id(source_id: source_id, remote_jid: jid, from_me: message.outgoing?)
  rescue StandardError => e
    Rails.logger.info("[WHATSAPP WEB] Media attachment provider message lookup failed for #{source_id}: #{e.message}")
    nil
  end

  def fetch_provider_media(channel, record, source_id, message:)
    return if message_revoked?(message)

    channel.provider_service.fetch_message_media(record: record)
  rescue StandardError => e
    Rails.logger.info("[WHATSAPP WEB] Media attachment provider fetch failed for #{source_id}: #{e.message}")
    nil
  end

  def message_revoked?(message)
    WhatsappWeb::MessageSoftDeleteService.revoked_for?(message)
  end

  def source_revoked?(channel, source_id)
    WhatsappWeb::MessageSoftDeleteService.revoked?(inbox_id: channel.inbox.id, account_id: channel.account_id, source_id: source_id)
  end

  def attach_provider_media!(context, attachment_payload, provider_payload)
    payload = provider_payload.to_h.deep_symbolize_keys
    media_kind = attachment_payload[:media_kind]
    raw_name = payload[:fileName].presence || attachment_payload[:raw_file_name] || attachment_payload[:file_name]
    raw_mime = payload[:mimetype].presence || attachment_payload[:raw_mimetype] || attachment_payload[:mimetype]
    mime = WhatsappWeb::MediaMimeNormalizer.normalize_mime_type(raw_mime, filename: raw_name, media_kind: media_kind)
    attachment_payload[:mimetype] = mime
    attachment_payload[:file_name] = WhatsappWeb::MediaMimeNormalizer.sanitize_filename(raw_name, mime_type: mime, media_kind: media_kind)
    save_backfill_attachment!(context, attachment_payload[:file_type], file_from_provider_payload(payload, attachment_payload))
  end

  def save_backfill_attachment!(context, file_type, file)
    message = context[:message]
    message.with_lock do
      return unless context[:identity].current?(message)
      return if message_revoked?(message) || message.attachments.reload.any?

      attachment = message.attachments.new(account_id: message.account_id, file_type: file_type,
                                           file: { io: file, filename: file.original_filename, content_type: file.content_type })
      attachment.skip_storage_limit_validation!
      attachment.save!
    end
  ensure
    file.close! if file.respond_to?(:close!)
  end

  def file_from_provider_payload(provider_payload, attachment_payload)
    Tempfile.new(['whatsapp-web-media-backfill', File.extname(attachment_payload[:file_name].to_s)]).tap do |tf|
      tf.binmode && tf.write(Base64.decode64(provider_payload[:base64])) && tf.rewind
      tf.define_singleton_method(:original_filename) { attachment_payload[:file_name] }
      tf.define_singleton_method(:content_type) { attachment_payload[:mimetype] }
    end
  end

  def retry_later(channel, source_id, record_payload, attempt_number)
    return if source_revoked?(channel, source_id)

    if attempt_number.to_i < MAX_ATTEMPTS
      return self.class.set(wait: RETRY_DELAY).perform_later(channel.id, source_id.to_s, record_payload.to_h.deep_stringify_keys,
                                                             attempt_number.to_i + 1)
    end

    Rails.logger.warn("[WHATSAPP WEB] Media attachment backfill exhausted for channel=#{channel.id} source_id=#{source_id}")
  end

  def extract_attachment_payload(record)
    node, media_kind = WhatsappWeb::MediaMimeNormalizer.extract_media_node(record)&.values_at(:node, :media_kind)
    return {} if node.blank?

    raw_name = node[:fileName] || node[:name]
    mime = WhatsappWeb::MediaMimeNormalizer.normalize_mime_type(node[:mimetype], filename: raw_name, media_kind: media_kind)
    { media_kind: media_kind, raw_file_name: raw_name, raw_mimetype: node[:mimetype], mimetype: mime,
      file_type: WhatsappWeb::MediaMimeNormalizer.file_type_for(media_kind: media_kind, mime_type: mime).to_sym,
      file_name: WhatsappWeb::MediaMimeNormalizer.sanitize_filename(raw_name, mime_type: mime, media_kind: media_kind) }
  end

  def provider_attachment_available?(provider_payload)
    payload = provider_payload.to_h.deep_symbolize_keys
    payload.present? && payload[:unavailable] != true && payload[:base64].present?
  end

  def provider_attachment_unavailable?(provider_payload)
    provider_payload.to_h.deep_symbolize_keys[:unavailable] == true
  end
end
