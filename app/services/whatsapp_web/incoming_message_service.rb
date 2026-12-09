class WhatsappWeb::IncomingMessageService < Whatsapp::IncomingMessageBaseService
  INCOMING_MESSAGE_TYPE_BY_KEY = {
    conversation: 'text',
    extendedTextMessage: 'text',
    imageMessage: 'image',
    videoMessage: 'video',
    ptvMessage: 'video',
    audioMessage: 'audio',
    documentMessage: 'document',
    stickerMessage: 'sticker',
    locationMessage: 'location',
    reactionMessage: 'reaction'
  }.freeze

  STANZA_ID_MESSAGE_KEYS = %i[
    extendedTextMessage imageMessage videoMessage ptvMessage audioMessage documentMessage stickerMessage
  ].freeze

  def perform
    normalizer = WhatsappWeb::ProviderPayloadNormalizer
    return if normalizer.encrypted_message_edit?(params)

    revoke_source_id = normalizer.extract_protocol_revoke_source_id(params)
    if revoke_source_id.present?
      WhatsappWeb::MessageSoftDeleteService.call(inbox: inbox, source_id: revoke_source_id)
      return
    end

    edit = normalizer.normalize_message_edit(params)
    return WhatsappWeb::MessageEditService.new(inbox: inbox, edit: edit).perform if edit

    @persisted_messages = []
    super
    Array(@persisted_messages).each { |msg| WhatsappWeb::MessageSoftDeleteService.apply_pending_revoke!(msg) if msg&.persisted? }
  end

  private

  def after_message_persisted(message)
    super

    return if message.blank? || message.source_id.blank?

    track_message_for_pending_revoke(message)
    return if WhatsappWeb::MessageSoftDeleteService.apply_pending_revoke!(message)

    pending_status = WhatsappWeb::PendingMessageStatusCache.new(
      inbox_id: inbox.id,
      source_id: message.source_id
    ).consume
    WhatsappWeb::ProviderPayloadNormalizer.apply_message_status!(message, pending_status) if pending_status.present?
    enqueue_media_attachment_backfill(message)
  end

  def replay_pending_message_mutations(message)
    super
    track_message_for_pending_revoke(message)
  end

  def track_message_for_pending_revoke(message)
    return if message.blank? || message.source_id.blank?

    @persisted_messages ||= []
    @persisted_messages << message unless @persisted_messages.include?(message)
  end

  def create_message(message, source_id: nil)
    super.tap do |created_message|
      created_message.preserve_initial_pending_status = true if @preserve_initial_pending_status
      if group_message? && !outgoing_echo && group_sender_attributes.present?
        created_message.content_attributes = (created_message.content_attributes || {}).merge(
          'group_sender' => group_sender_attributes
        )
      end
    end
  end

  def set_conversation
    return super unless stale_outgoing_echo?

    @conversation = conversation_from_reply_context || existing_contact_conversation
    return if @conversation

    @contact_inbox.with_lock do
      @contact_identity_conversations = nil
      @conversation = existing_contact_conversation || create_stale_echo_conversation!
    end
  end

  def conversation_params
    pending = pending_initial_conversation?
    @preserve_initial_pending_status = pending && !outgoing_echo
    base_params = super.merge(status: initial_conversation_status(pending)).merge(provider_conversation_timestamps)
    return base_params unless group_message?

    base_params.merge(
      additional_attributes: (base_params[:additional_attributes] || {}).merge(
        'is_group' => true,
        'chat_type' => 'group',
        'chat_title' => group_subject
      ).compact
    )
  end

  def pending_initial_conversation?
    inbox.channel.conversation_pending? && !group_message? && !stale_outgoing_echo?
  end

  def initial_conversation_status(pending)
    return :resolved if stale_outgoing_echo?

    pending ? :pending : :open
  end

  def create_stale_echo_conversation!
    ::Conversation.new(conversation_params).tap do |conversation|
      conversation.skip_runtime_events = true
      conversation.historical_import = true
      conversation.save!
    end
  end

  def stale_outgoing_echo?
    return false unless outgoing_echo

    provider_created_at = provider_message_time(messages_data&.first || {})
    provider_created_at.present? && provider_created_at < Message::LIVE_ECHO_MAX_AGE.ago
  end

  def provider_conversation_timestamps
    provider_created_at = provider_message_time(messages_data&.first || {})
    provider_created_at ? { created_at: provider_created_at, last_activity_at: provider_created_at } : {}
  end

  def processed_params
    @processed_params ||= begin
      transformed = transformed_message
      {
        contacts: [transformed[:contact]],
        messages: [transformed[:message]]
      }.with_indifferent_access
    end
  end

  def transformed_message
    remote_identity = contact_remote_identity
    message_type = extract_message_type

    {
      contact: {
        wa_id: remote_identity,
        profile: {
          name: contact_display_name(remote_identity)
        }
      },
      message: {
        id: params.dig(:key, :id).to_s,
        type: message_type,
        timestamp: raw_message_timestamp,
        context: reply_context
      }.compact.merge(direction_payload(remote_identity))
        .merge(message_payload_for(message_type))
    }
  end

  def direction_payload(remote_identity)
    return { to: remote_identity } if outgoing_echo

    {
      from: remote_identity,
      from_user_id: (group_participant_jid if group_message?(remote_identity)),
      from_name: incoming_sender_display_name(remote_identity)
    }.compact
  end

  def incoming_sender_display_name(remote_identity)
    return group_sender_attributes&.dig('name').presence if group_message?(remote_identity)

    params[:pushName].to_s.strip.presence
  end

  def set_contact_from_echo
    set_contact_from_whatsapp_web_identity
  end

  def set_contact_from_message
    set_contact_from_whatsapp_web_identity
  end

  def existing_contact_conversation
    current_conversation = super
    return if @contact.blank?

    latest_contact_conversation = inbox.conversations.where(contact_id: @contact.id).order(last_activity_at: :desc, id: :desc).first
    return latest_contact_conversation if current_conversation.blank?
    return current_conversation if latest_contact_conversation.blank?

    [current_conversation, latest_contact_conversation].max_by do |conversation|
      [conversation.last_activity_at, conversation.id]
    end
  end

  def set_contact_from_whatsapp_web_identity
    contact_inbox = WhatsappWeb::ContactSyncService.new(
      channel: inbox.channel,
      contact_payload: {
        remoteJid: params.dig(:key, :remoteJid),
        remoteJidAlt: params.dig(:key, :remoteJidAlt),
        remoteLid: params.dig(:key, :remoteLid),
        pushName: group_message? ? nil : params[:pushName],
        name: group_message? ? group_subject : nil
      },
      trust_payload_display_name: group_message? ? group_subject.present? : !outgoing_echo
    ).perform
    return if contact_inbox.blank?

    @contact_inbox = contact_inbox
    @contact = contact_inbox.contact
  end

  def contact_remote_identity
    key = params[:key].to_h.deep_symbolize_keys

    WhatsappWeb::ProviderPayloadNormalizer.canonical_remote_jid(
      key[:remoteJid],
      key[:remoteJidAlt],
      key[:remoteLid]
    ).presence || key[:remoteJid].to_s.presence || key[:remoteJidAlt].to_s.presence || key[:remoteLid].to_s
  end

  def contact_display_name(remote_identity)
    return group_display_name(remote_identity) if group_message?(remote_identity)
    return params[:pushName].presence if params[:pushName].present?
    return "+#{remote_identity.split('@').first}" if remote_identity.to_s.end_with?('@s.whatsapp.net')
    return remote_identity if remote_identity.to_s.include?('@')

    "+#{remote_identity}"
  end

  def group_display_name(remote_identity)
    group_subject.presence || @contact&.name.presence || "Group #{remote_identity.to_s.split('@').first}"
  end

  def group_message?(remote_identity = contact_remote_identity)
    remote_identity.to_s.end_with?('@g.us')
  end

  def group_subject
    params[:groupSubject].presence ||
      params.dig(:groupMetadata, :subject).presence ||
      params[:subject].presence ||
      params[:chatName].presence
  end

  def group_sender_attributes
    participant_jid = group_participant_jid
    phone_number = group_participant_phone(participant_jid)
    display_name = params[:pushName].to_s.strip.presence || phone_number || participant_jid.to_s.split('@').first.presence
    return if display_name.blank? && participant_jid.blank?

    {
      'id' => participant_jid || display_name,
      'name' => display_name,
      'phone_number' => phone_number
    }.compact
  end

  def group_participant_jid
    key = params[:key].to_h.deep_symbolize_keys
    (key[:participant] || key[:participantAlt] || params[:participant]).to_s.presence
  end

  def group_participant_phone(participant_jid)
    return unless participant_jid.to_s.end_with?('@s.whatsapp.net')

    digits = participant_jid.to_s.split('@').first.to_s.split(':').first.to_s.gsub(/\D/, '')
    "+#{digits}" if digits.present?
  end

  def unwrapped_message
    @unwrapped_message ||= WhatsappWeb::MediaMimeNormalizer.unwrap_message_container(params[:message])
  end

  def message_payload_for(message_type)
    case message_type
    when 'text'
      {
        text: {
          body: extracted_text_body
        }
      }
    when 'image', 'video', 'audio', 'document', 'sticker'
      {
        message_type.to_sym => attachment_payload_for(message_type)
      }
    when 'location'
      {
        location: location_payload
      }
    when 'reaction'
      reaction_payload
    else
      {
        text: {
          body: ''
        }
      }
    end
  end

  def attachment_payload_for(message_type)
    payload = attachment_message_payload(attachment_message_key(message_type))
    raw_name = payload[:fileName] || payload[:name]
    stripped_name = WhatsappWeb::MediaMimeNormalizer.strip_enc_filename(raw_name)
    normalized_mime = normalized_payload_mime(payload[:mimetype], stripped_name, message_type)

    {
      media_kind: message_type,
      caption: payload[:caption],
      mimetype: normalized_mime,
      mime_type: normalized_mime,
      raw_file_name: raw_name,
      fileName: stripped_name,
      filename: stripped_name,
      base64: params.dig(:message, :base64) || unwrapped_message[:base64] || payload[:base64]
    }.merge(encryption_fields_for(payload)).compact
  end

  def normalized_payload_mime(raw_mime, stripped_name, message_type)
    return if raw_mime.blank? && stripped_name.blank?

    WhatsappWeb::MediaMimeNormalizer.normalize_mime_type(raw_mime, filename: stripped_name, media_kind: message_type)
  end

  def encryption_fields_for(payload)
    resolved_url = WhatsappWeb::MediaDecryptor.resolve_media_url(payload[:mediaUrl] || payload[:url], payload[:directPath])
    {
      url: payload[:url],
      mediaUrl: resolved_url,
      directPath: payload[:directPath],
      mediaKey: payload[:mediaKey],
      fileSha256: payload[:fileSha256],
      fileEncSha256: payload[:fileEncSha256],
      fileLength: payload[:fileLength]
    }
  end

  def attachment_message_key(message_type)
    {
      'image' => :imageMessage,
      'video' => :videoMessage,
      'audio' => :audioMessage,
      'document' => :documentMessage,
      'sticker' => :stickerMessage
    }.fetch(message_type)
  end

  def attachment_message_payload(message_key)
    message = unwrapped_message
    direct = message[message_key].to_h.deep_symbolize_keys
    return direct if direct.present?

    message[:ptvMessage].to_h.deep_symbolize_keys if message_key == :videoMessage && message[:ptvMessage].present?
  end

  def location_payload
    payload = unwrapped_message[:locationMessage].to_h.deep_symbolize_keys

    {
      latitude: payload[:degreesLatitude] || payload[:latitude],
      longitude: payload[:degreesLongitude] || payload[:longitude],
      name: payload[:name],
      address: payload[:address],
      url: payload[:url]
    }.compact
  end

  def reply_context
    stanza_id = extract_stanza_id
    return {} if stanza_id.blank?

    { id: stanza_id }
  end

  def extract_stanza_id
    top_message = params[:message].to_h.deep_symbolize_keys
    message = unwrapped_message
    candidates = [params.dig(:contextInfo, :stanzaId), top_message.dig(:contextInfo, :stanzaId), message.dig(:contextInfo, :stanzaId)]
    candidates.concat(STANZA_ID_MESSAGE_KEYS.map { |key| message.dig(key, :contextInfo, :stanzaId) })
    candidates.compact_blank.first
  end

  def extract_message_type
    message = unwrapped_message
    matched_key = INCOMING_MESSAGE_TYPE_BY_KEY.keys.find { |key| message[key].present? }
    matched_key ? INCOMING_MESSAGE_TYPE_BY_KEY.fetch(matched_key) : 'unsupported'
  end

  def provider_message_time(message)
    super || Whatsapp::ProviderTimestamp.time_any(*Whatsapp::ProviderTimestamp.record_candidates(params))
  end

  def raw_message_timestamp
    normalize_raw_timestamp(*Whatsapp::ProviderTimestamp.record_candidates(params))
  end

  def normalize_raw_timestamp(*candidates)
    normalized = Whatsapp::ProviderTimestamp.normalize_any(*candidates)
    return normalized.to_s if normalized.present?

    candidates.find(&:present?)&.to_s
  end

  def reaction_payload
    payload = unwrapped_message[:reactionMessage].to_h.deep_symbolize_keys

    {
      timestamp: normalize_raw_timestamp(payload[:senderTimestampMs], *Whatsapp::ProviderTimestamp.record_candidates(params)),
      reaction: {
        message_id: payload.dig(:key, :id).to_s,
        emoji: payload[:text].to_s
      }
    }.compact
  end

  def extracted_text_body
    message = unwrapped_message

    message[:conversation].presence ||
      message.dig(:extendedTextMessage, :text).presence ||
      ''
  end

  def download_attachment_file(attachment_payload)
    @pending_media_attachment_backfill = false
    source_id = messages_data.first[:id]
    allow_existing = @message&.persisted? == true
    return if abort_live_attachment_download?(source_id, allow_existing_message: allow_existing)

    result = WhatsappWeb::MediaAttachmentResolver.new(
      channel: inbox.channel, record: params, source_id: source_id, allow_existing_message: allow_existing
    ).resolve(attachment_payload)
    @pending_media_attachment_backfill = result.pending_backfill
    result.file
  end

  def abort_live_attachment_download?(source_id, allow_existing_message:)
    return true if WhatsappWeb::MessageSoftDeleteService.revoked?(
      inbox_id: inbox.id, account_id: inbox.account_id, source_id: source_id
    )

    !allow_existing_message && source_id.present? && inbox.messages.exists?(source_id: source_id.to_s)
  end

  def attachment_content_type(attachment_payload, attachment_file)
    file_mime = attachment_file.respond_to?(:content_type) ? attachment_file.content_type : nil
    payload_mime = attachment_payload_value(attachment_payload, :mime_type)
    chosen = WhatsappWeb::MediaMimeNormalizer.concrete_mime?(file_mime) ? file_mime : payload_mime
    WhatsappWeb::MediaMimeNormalizer.normalize_mime_type(
      chosen,
      filename: attachment_payload_value(attachment_payload, :filename),
      media_kind: attachment_payload_value(attachment_payload, :media_kind) || message_type
    )
  end

  def attachment_filename(attachment_payload, attachment_file)
    resolved_mime = attachment_content_type(attachment_payload, attachment_file)
    media_kind = attachment_payload_value(attachment_payload, :media_kind) || message_type
    file_name = attachment_file.original_filename if attachment_file.respond_to?(:original_filename)
    payload_name = attachment_payload_value(attachment_payload, :filename)
    raw_name = WhatsappWeb::MediaMimeNormalizer.synthesized_filename?(payload_name) ? (file_name.presence || payload_name) : payload_name
    WhatsappWeb::MediaMimeNormalizer.sanitize_filename(raw_name, mime_type: resolved_mime, media_kind: media_kind)
  end

  def enqueue_media_attachment_backfill(message)
    return unless @pending_media_attachment_backfill
    return if message.attachments.any?

    Channels::WhatsappWeb::MediaAttachmentBackfillJob.set(wait: 5.seconds).perform_later(
      inbox.channel.id,
      message.source_id,
      params.to_h.deep_stringify_keys,
      1
    )
  end
end
