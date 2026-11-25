class WhatsappWeb::MediaAttachmentResolver
  Result = Struct.new(:file, :pending_backfill, keyword_init: true)

  def initialize(channel:, record:, source_id:, allow_existing_message: false)
    @channel = channel
    @record = record.to_h.deep_symbolize_keys
    @source_id = source_id.to_s
    @allow_existing_message = allow_existing_message
    @provider_media_unavailable = false
    @transient_media_failure = false
  end

  def resolve(attachment_payload)
    return Result.new(file: nil, pending_backfill: false) if abort_media_download?

    resolved_file = resolve_attachment_candidate(attachment_payload.to_h.deep_symbolize_keys)
    return finalize_resolved_file(resolved_file) if resolved_file.present?

    Result.new(file: nil, pending_backfill: !abort_media_download? && (@transient_media_failure || !@provider_media_unavailable))
  end

  private

  attr_reader :channel, :record, :source_id

  def resolve_attachment_candidate(payload)
    file_from_base64(payload) || download_provider_attachment(payload) || decrypt_encrypted_attachment(payload) || download_remote_attachment(payload)
  end

  def finalize_resolved_file(resolved_file)
    return Result.new(file: resolved_file, pending_backfill: false) unless abort_media_download?

    resolved_file.close! if resolved_file.respond_to?(:close!)
    Result.new(file: nil, pending_backfill: false)
  end

  def file_from_base64(attachment_payload)
    return if attachment_payload[:base64].blank?

    tempfile_from_base64(
      attachment_payload[:base64],
      filename: attachment_payload[:fileName] || attachment_payload[:filename],
      content_type: attachment_payload[:mimetype] || attachment_payload[:mime_type],
      media_kind: media_kind_for(attachment_payload)
    )
  end

  def download_provider_attachment(attachment_payload)
    provider_file = provider_file_from(record, attachment_payload)
    return provider_file if provider_file.present?
    return if @provider_media_unavailable && complete_encryption_metadata?(attachment_payload)

    refetched = refetched_provider_message
    return if refetched.blank?
    return if @provider_media_unavailable && !refetched_remote_jid_changed?(refetched)

    @provider_media_unavailable = false
    provider_file_from(refetched, attachment_payload, fallback_record: refetched)
  end

  def complete_encryption_metadata?(attachment_payload)
    meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record, attachment_payload: attachment_payload)
    meta[:url].present? && meta[:media_key].present?
  end

  def refetched_remote_jid_changed?(refetched)
    initial_jid = record.dig(:key, :remoteJid).to_s
    refetched_jid = refetched.dig(:key, :remoteJid).to_s
    refetched_jid.present? && refetched_jid != initial_jid
  end

  def decrypt_encrypted_attachment(attachment_payload)
    return if abort_media_download?

    meta = encryption_metadata_for(attachment_payload)
    return if meta[:url].blank? || meta[:media_key].blank? || abort_media_download?

    WhatsappWeb::MediaDecryptor.decrypt_remote_media(url: meta[:url], media_key: meta[:media_key], metadata: meta)
  rescue WhatsappWeb::MediaDecryptor::DecryptionError, Down::Error => e
    @transient_media_failure = true
    Rails.logger.warn("[WHATSAPP WEB] Native media decryption failed for #{source_id}: #{e.class}: #{e.message}")
    nil
  end

  def download_remote_attachment(attachment_payload)
    media_url = attachment_payload[:mediaUrl] || attachment_payload[:url]
    return if media_url.blank? || abort_media_download? || encrypted_attachment_payload?(attachment_payload, media_url)

    downloaded = Down.download(media_url)
    reject_encrypted_download(downloaded)
  rescue Down::Error => e
    Rails.logger.warn("[WHATSAPP WEB] Skipping unavailable media attachment #{source_id}: #{e.message}")
    nil
  end

  def reject_encrypted_download(downloaded)
    return downloaded unless downloaded.respond_to?(:original_filename) && downloaded.original_filename.to_s.match?(/\.enc\z/i)

    downloaded.close! if downloaded.respond_to?(:close!)
    Rails.logger.warn("[WHATSAPP WEB] Blocked raw .enc remote attachment for #{source_id}")
    nil
  end

  def encrypted_attachment_payload?(attachment_payload, media_url)
    raw_meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record)
    return true if WhatsappWeb::MediaDecryptor.encrypted_media_payload?(raw_meta)

    meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record, attachment_payload: attachment_payload)
    WhatsappWeb::MediaDecryptor.encrypted_media_payload?(
      url: media_url,
      media_key: meta[:media_key],
      direct_path: meta[:direct_path],
      filename: attachment_payload[:raw_file_name] || attachment_payload[:fileName] || attachment_payload[:filename]
    )
  end

  def encryption_metadata_for(attachment_payload)
    meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record, attachment_payload: attachment_payload)
    return meta if meta[:url].present? && meta[:media_key].present?
    return meta if refetched_provider_message.blank?

    refetched_meta = WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: refetched_provider_message)
    WhatsappWeb::MediaDecryptor.merge_encryption_metadata(meta, refetched_meta)
  end

  def provider_file_from(provider_record, attachment_payload, fallback_record: nil)
    provider_payload = fetch_provider_attachment_payload(provider_record)
    if provider_attachment_available?(provider_payload)
      return build_provider_attachment_file(provider_payload, attachment_payload, fallback_record: fallback_record)
    end
    return mark_provider_media_unavailable if provider_attachment_unavailable?(provider_payload)

    nil
  end

  def abort_media_download?
    inbox_id = channel&.inbox&.id
    return false if inbox_id.blank? || source_id.blank?
    return true if WhatsappWeb::MessageSoftDeleteService.revoked?(inbox_id: inbox_id, account_id: channel.account_id, source_id: source_id)

    !@allow_existing_message && Message.exists?(inbox_id: inbox_id, source_id: source_id)
  end

  def fetch_provider_attachment_payload(provider_record)
    return if provider_record.blank? || abort_media_download?

    channel.provider_service.fetch_message_media(record: provider_record)
  rescue StandardError => e
    Rails.logger.info("[WHATSAPP WEB] Live provider media fetch failed for #{source_id}: #{e.message}")
    nil
  end

  def refetched_provider_message
    return @refetched_provider_message if defined?(@refetched_provider_message)

    @refetched_provider_message = perform_provider_message_refetch
  end

  def perform_provider_message_refetch
    return if source_id.blank? || abort_media_download?

    key = record[:key].to_h.deep_symbolize_keys
    channel.provider_service.fetch_message_by_source_id(
      source_id: source_id,
      remote_jid: WhatsappWeb::ProviderPayloadNormalizer.provider_lookup_remote_jid(key[:remoteJid]),
      from_me: ActiveModel::Type::Boolean.new.cast(key[:fromMe])
    ).to_h.deep_symbolize_keys.presence
  rescue StandardError => e
    Rails.logger.info("[WHATSAPP WEB] Live provider message lookup failed for #{source_id}: #{e.message}")
    nil
  end

  def provider_attachment_available?(provider_payload)
    payload = provider_payload.to_h.deep_symbolize_keys
    payload.present? && payload[:unavailable] != true && payload[:base64].present?
  end

  def provider_attachment_unavailable?(provider_payload)
    provider_payload.to_h.deep_symbolize_keys[:unavailable] == true
  end

  def build_provider_attachment_file(provider_payload, attachment_payload, fallback_record: nil)
    payload = provider_payload.to_h.deep_symbolize_keys
    merged_meta = WhatsappWeb::MediaDecryptor.merge_encryption_metadata(
      WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: record, attachment_payload: attachment_payload),
      WhatsappWeb::MediaDecryptor.extract_encryption_metadata(record: fallback_record)
    )
    tempfile_from_base64(
      payload[:base64],
      filename: payload[:fileName].presence || merged_meta[:filename],
      content_type: payload[:mimetype].presence || merged_meta[:mime_type],
      media_kind: merged_meta[:media_kind] || media_kind_for(attachment_payload)
    )
  end

  def mark_provider_media_unavailable
    @provider_media_unavailable = true
    nil
  end

  def media_kind_for(attachment_payload)
    attachment_payload[:media_kind] || WhatsappWeb::MediaMimeNormalizer.extract_media_node(record)[:media_kind]
  end

  def tempfile_from_base64(base64, filename:, content_type:, media_kind: nil)
    normalized_type = WhatsappWeb::MediaMimeNormalizer.normalize_mime_type(content_type, filename: filename, media_kind: media_kind)
    sanitized_name = WhatsappWeb::MediaMimeNormalizer.sanitize_filename(filename, mime_type: normalized_type, media_kind: media_kind)
    tempfile = Tempfile.new(['whatsapp-web', File.extname(sanitized_name)])
    tempfile.binmode
    tempfile.write(Base64.decode64(base64))
    tempfile.rewind
    tempfile.define_singleton_method(:original_filename) { sanitized_name }
    tempfile.define_singleton_method(:content_type) { normalized_type }
    tempfile
  end
end
