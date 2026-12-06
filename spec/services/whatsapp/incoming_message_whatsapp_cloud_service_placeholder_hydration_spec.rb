require 'rails_helper'

RSpec.describe Whatsapp::IncomingMessageWhatsappCloudService do
  let!(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:inbox) { whatsapp_channel.inbox }
  let(:account) { inbox.account }
  let(:wa_id) { '77015551234' }

  after do
    Redis::Alfred.scan_each(match: 'MESSAGE_SOURCE_KEY::*') { |key| Redis::Alfred.delete(key) }
  end

  def webhook_params(contact_name: 'Aigerim', **message_payload)
    {
      phone_number: whatsapp_channel.phone_number,
      object: 'whatsapp_business_account',
      entry: [{
        changes: [{
          value: {
            contacts: [{ profile: { name: contact_name }, wa_id: wa_id }],
            messages: [message_payload.merge(from: wa_id)]
          }
        }]
      }]
    }.with_indifferent_access
  end

  def unsupported_payload(source_id:, code: 131_060, title: 'Message unavailable', timestamp: '1700000000')
    error = { title: title }
    error[:code] = code if code
    webhook_params(id: source_id, type: 'unsupported', timestamp: timestamp, errors: [error])
  end

  def prepared_media_double(media_id:, content: 'binary-payload', filename: 'sample.bin', content_type: 'application/octet-stream')
    io = StringIO.new(content)
    io.define_singleton_method(:original_filename) { filename }
    io.define_singleton_method(:content_type) { content_type }
    instance_double(Whatsapp::CloudMediaDownload, matches?: true, file: io, close: nil).tap do |dbl|
      allow(dbl).to receive(:matches?) { |payload| payload.to_h.with_indifferent_access[:id].to_s == media_id }
    end
  end

  def ingest(params, prepared_attachment: nil, require_prepared_attachment: false)
    described_class.new(
      inbox: inbox,
      params: params,
      prepared_attachment: prepared_attachment,
      require_prepared_attachment: require_prepared_attachment
    ).perform
  end

  describe 'Message#whatsapp_recoverable_placeholder? and guard boundaries' do
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }

    it 'accepts 131060 and safe legacy placeholders while rejecting 131051, deleted, edited, history, and echo rows' do
      recoverable_int = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming,
                                        content_attributes: { whatsapp_unavailable_message: true, whatsapp_error_code: 131_060 })
      recoverable_legacy = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming,
                                           content_attributes: { whatsapp_unavailable_message: true, whatsapp_error_title: 'Unavailable' })
      permanent_code = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming,
                                       content_attributes: { whatsapp_unavailable_message: true, whatsapp_error_code: 131_051 })
      permanent_legacy = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming,
                                         content_attributes: { whatsapp_unavailable_message: true,
                                                               whatsapp_error_title: 'Message type is not currently supported' })
      history_placeholder = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :incoming,
                                            content_attributes: { whatsapp_unavailable_message: true, whatsapp_error_code: 131_060,
                                                                  whatsapp_history_original_type: 'media_placeholder' })
      echo_placeholder = build(:message, conversation: conversation, inbox: inbox, account: account, message_type: :outgoing,
                                         content_attributes: { whatsapp_unavailable_message: true, whatsapp_error_code: 131_060,
                                                               external_echo: true })

      expect(recoverable_int.whatsapp_recoverable_placeholder?).to be(true)
      expect(recoverable_legacy.whatsapp_recoverable_placeholder?).to be(true)
      expect(permanent_code.whatsapp_recoverable_placeholder?).to be(false)
      expect(permanent_legacy.whatsapp_recoverable_placeholder?).to be(false)
      expect(history_placeholder.whatsapp_recoverable_placeholder?).to be(false)
      expect(echo_placeholder.whatsapp_recoverable_placeholder?).to be(false)
    end

    it 'never hydrates permanent 131051, deleted (boolean/string), or edited placeholders' do
      ingest(unsupported_payload(source_id: 'wamid.perm', code: 131_051, title: 'Message type is not currently supported'))
      ingest(webhook_params(id: 'wamid.perm', type: 'text', timestamp: '1700000005', text: { body: 'Should not hydrate' }))
      expect(inbox.messages.find_by!(source_id: 'wamid.perm').content).not_to eq('Should not hydrate')

      [true, 'true'].each_with_index do |deleted_value, idx|
        sid = "wamid.del.#{idx}"
        ingest(unsupported_payload(source_id: sid))
        msg = inbox.messages.find_by!(source_id: sid)
        msg.update!(content_attributes: msg.content_attributes.merge('deleted' => deleted_value))
        ingest(webhook_params(id: sid, type: 'text', timestamp: '1700000005', text: { body: 'Overwritten?' }))
        expect(msg.reload.content).not_to eq('Overwritten?')
      end

      ingest(unsupported_payload(source_id: 'wamid.edited'))
      edited = inbox.messages.find_by!(source_id: 'wamid.edited')
      edited.update!(content: 'Edited body', content_attributes: edited.content_attributes.merge('edited_at' => '1700000010'))
      ingest(webhook_params(id: 'wamid.edited', type: 'text', timestamp: '1700000005', text: { body: 'Stale real' }))
      expect(edited.reload.content).to eq('Edited body')
    end

    it 'enforces blocked-contact admission before hydrating and leaves late 131060 on real messages untouched' do
      ingest(unsupported_payload(source_id: 'wamid.blocked'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.blocked')
      placeholder.sender.update!(blocked: true)
      ingest(webhook_params(id: 'wamid.blocked', type: 'text', timestamp: '1700000005', text: { body: 'Blocked reply' }))
      expect(placeholder.reload.whatsapp_recoverable_placeholder?).to be(true)

      placeholder.sender.update!(blocked: false)
      ingest(webhook_params(id: 'wamid.real', type: 'text', timestamp: '1700000010', text: { body: 'Already real' }))
      real_msg = inbox.messages.find_by!(source_id: 'wamid.real')
      ingest(unsupported_payload(source_id: 'wamid.real', timestamp: '1700000012'))
      expect(real_msg.reload.content).to eq('Already real')
      expect(real_msg.content_attributes['whatsapp_unavailable_message']).to be_nil
    end
  end

  describe 'in-place hydration across payload types' do
    it 'hydrates text in place preserving id/created_at/last_activity_at, advancing newer external_created_at, and emitting message.updated' do
      ingest(unsupported_payload(source_id: 'wamid.text', timestamp: '1700000000'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.text')
      original_created_at = placeholder.created_at
      original_activity = placeholder.conversation.reload.last_activity_at

      dispatched = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *rest|
        dispatched << event_name
        orig.call(event_name, *rest)
      end

      ingest(webhook_params(id: 'wamid.text', type: 'text', timestamp: '1700000003', text: { body: 'Hello hydrated' }))
      hydrated = inbox.messages.find_by!(source_id: 'wamid.text')

      expect(inbox.messages.where(source_id: 'wamid.text').count).to eq(1)
      expect(hydrated).to have_attributes(id: placeholder.id, content: 'Hello hydrated', created_at: original_created_at)
      expect(hydrated.conversation.reload.last_activity_at).to eq(original_activity)
      expect(hydrated.content_attributes).to include(
        'whatsapp_message_type' => 'text',
        'whatsapp_recovered_from_unavailable' => true,
        'whatsapp_recovered_error_code' => 131_060,
        'external_created_at' => Time.zone.at(1_700_000_003).iso8601
      )
      expect(hydrated.content_attributes.keys).not_to include('whatsapp_unavailable_message', 'is_unsupported', 'whatsapp_error_code')
      expect(dispatched).to include(Events::Types::MESSAGE_UPDATED)
    end

    it 'hydrates media types (image, audio, video, document, sticker) cleanly with verified blobs' do
      cases = [
        { type: 'image', media_id: 'img-1', mime: 'image/jpeg', filename: 'pic.jpg', caption: 'Photo caption', file_type: :image },
        { type: 'audio', media_id: 'aud-1', mime: 'audio/ogg', filename: 'voice.ogg', caption: nil, file_type: :audio },
        { type: 'video', media_id: 'vid-1', mime: 'video/mp4', filename: 'clip.mp4', caption: 'Video caption', file_type: :video },
        { type: 'document', media_id: 'doc-1', mime: 'application/pdf', filename: 'invoice.pdf', caption: 'Doc caption', file_type: :file },
        { type: 'sticker', media_id: 'stk-1', mime: 'image/webp', filename: 'sticker.webp', caption: nil, file_type: :image }
      ]

      cases.each do |spec_case|
        sid = "wamid.#{spec_case[:type]}"
        ingest(unsupported_payload(source_id: sid))
        media_obj = { id: spec_case[:media_id], mime_type: spec_case[:mime] }
        media_obj[:filename] = spec_case[:filename] if spec_case[:type] == 'document'
        media_obj[:caption] = spec_case[:caption] if spec_case[:caption]
        prepared = prepared_media_double(
          media_id: spec_case[:media_id], content: "data-#{spec_case[:type]}",
          filename: spec_case[:filename], content_type: spec_case[:mime]
        )

        payload = webhook_params(id: sid, type: spec_case[:type], timestamp: '1700000004', **{ spec_case[:type].to_sym => media_obj })
        ingest(payload, prepared_attachment: prepared)
        hydrated = inbox.messages.find_by!(source_id: sid)

        expect(hydrated.whatsapp_recoverable_placeholder?).to be(false)
        expect(hydrated.content).to eq(spec_case[:caption])
        expect(hydrated.attachments.count).to eq(1)
        expect(hydrated.attachments.first.file_type.to_sym).to eq(spec_case[:file_type])
        expect(hydrated.attachments.first.file.blob.download).to eq("data-#{spec_case[:type]}")
      end
    end

    it 'hydrates location, button, interactive, and order payloads' do
      ingest(unsupported_payload(source_id: 'wamid.loc'))
      ingest(webhook_params(id: 'wamid.loc', type: 'location', timestamp: '1700000002',
                            location: { latitude: 43.2389, longitude: 76.8897, name: 'Clinic', address: 'Almaty' }))
      loc = inbox.messages.find_by!(source_id: 'wamid.loc')
      expect(loc.attachments.first).to have_attributes(file_type: 'location', coordinates_lat: 43.2389)

      ingest(unsupported_payload(source_id: 'wamid.btn'))
      ingest(webhook_params(id: 'wamid.btn', type: 'button', timestamp: '1700000002', button: { text: 'Confirm', payload: 'yes_payload' }))
      expect(inbox.messages.find_by!(source_id: 'wamid.btn').content).to eq('Confirm')

      ingest(unsupported_payload(source_id: 'wamid.int'))
      ingest(webhook_params(id: 'wamid.int', type: 'interactive', timestamp: '1700000002',
                            interactive: { type: 'button_reply', button_reply: { id: 'btn_1', title: 'Yes' } }))
      expect(inbox.messages.find_by!(source_id: 'wamid.int').content_attributes['interactive_reply_id']).to eq('btn_1')

      ingest(unsupported_payload(source_id: 'wamid.order'))
      ingest(webhook_params(id: 'wamid.order', type: 'order', timestamp: '1700000002',
                            order: { catalog_id: 'cat-1', text: 'Order #99', product_items: [{ product_retailer_id: 'sku-1', quantity: 1 }] }))
      order_msg = inbox.messages.find_by!(source_id: 'wamid.order')
      expect(order_msg.content).to eq('Order #99')
      expect(order_msg.content_attributes.dig('whatsapp_order', 'catalog_id')).to eq('cat-1')
    end

    it 'handles multi-contact arrays cleanly in both orderings without duplicating card 0 or creating extra placeholders' do
      contacts_list = [
        { name: { formatted_name: 'Alice', first_name: 'Alice' }, phones: [{ phone: '+77010000001' }] },
        { name: { formatted_name: 'Bob', first_name: 'Bob' }, phones: [{ phone: '+77010000002' }] }
      ]

      ingest(unsupported_payload(source_id: 'wamid.mc1'))
      ingest(webhook_params(id: 'wamid.mc1', type: 'contacts', timestamp: '1700000003', contacts: contacts_list))
      ingest(webhook_params(id: 'wamid.mc1', type: 'contacts', timestamp: '1700000003', contacts: contacts_list))
      ingest(unsupported_payload(source_id: 'wamid.mc1', timestamp: '1700000005'))
      mc1_msgs = inbox.messages.where("source_id LIKE 'wamid.mc1%'").order(:id)
      expect(mc1_msgs.pluck(:source_id, :content)).to eq([['wamid.mc1', 'Alice'], ['wamid.mc1:contact:1', 'Bob']])

      ingest(webhook_params(id: 'wamid.mc2', type: 'contacts', timestamp: '1700000003', contacts: contacts_list))
      ingest(unsupported_payload(source_id: 'wamid.mc2', timestamp: '1700000005'))
      ingest(webhook_params(id: 'wamid.mc2', type: 'contacts', timestamp: '1700000003', contacts: contacts_list))
      mc2_msgs = inbox.messages.where("source_id LIKE 'wamid.mc2%'").order(:id)
      expect(mc2_msgs.pluck(:source_id, :content)).to eq([['wamid.mc2', 'Alice'], ['wamid.mc2:contact:1', 'Bob']])
    end
  end

  describe 'media safety, dedup scoping, and conflict recovery' do
    it 'keeps placeholder recoverable with 0 orphan attachments when media payload is missing' do
      ingest(unsupported_payload(source_id: 'wamid.missing-media'))
      ingest(webhook_params(id: 'wamid.missing-media', type: 'image', timestamp: '1700000003'))
      missing = inbox.messages.find_by!(source_id: 'wamid.missing-media')
      expect(missing.whatsapp_recoverable_placeholder?).to be(true)
      expect(missing.attachments.count).to eq(0)
    end

    it 'rolls back with 0 orphan attachments/blobs on upload IOError and hydrates cleanly on retry' do
      ingest(unsupported_payload(source_id: 'wamid.io-fail'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.io-fail')
      payload = webhook_params(id: 'wamid.io-fail', type: 'image', timestamp: '1700000004',
                               image: { id: 'img-fail', mime_type: 'image/jpeg', caption: 'Retry me' })
      prepared = prepared_media_double(media_id: 'img-fail', content: 'jpeg-bytes', filename: 'a.jpg', content_type: 'image/jpeg')
      blob_count_before = ActiveStorage::Blob.count

      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(IOError, 'storage failure')
      expect { ingest(payload, prepared_attachment: prepared) }.to raise_error(IOError, 'storage failure')
      expect(placeholder.reload.whatsapp_recoverable_placeholder?).to be(true)
      expect(placeholder.attachments.count).to eq(0)
      expect(ActiveStorage::Blob.count).to eq(blob_count_before)

      allow(ActiveStorage::Blob.service).to receive(:upload).and_call_original
      ingest(payload, prepared_attachment: prepared)
      expect(placeholder.reload).to have_attributes(whatsapp_recoverable_placeholder?: false, content: 'Retry me')
      expect(placeholder.attachments.count).to eq(1)
    end

    it 'scopes unsupported dedup key so follow-up is not blocked, and rewinds prepared IO on RecordNotUnique conflict' do
      ingest(unsupported_payload(source_id: 'wamid.dedup'))
      unsupported_lock = Whatsapp::MessageDedupLock.new(inbox_id: inbox.id, source_id: 'wamid.dedup:unsupported')
      expect(unsupported_lock.acquire!).to be(true)

      ingest(webhook_params(id: 'wamid.dedup', type: 'text', timestamp: '1700000003', text: { body: 'Not blocked' }))
      expect(inbox.messages.find_by!(source_id: 'wamid.dedup').content).to eq('Not blocked')

      ingest(unsupported_payload(source_id: 'wamid.race-io'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.race-io')
      prepared = prepared_media_double(media_id: 'img-race', content: 'rewound-bytes', filename: 'r.jpg', content_type: 'image/jpeg')
      payload = webhook_params(id: 'wamid.race-io', type: 'image', timestamp: '1700000004',
                               image: { id: 'img-race', mime_type: 'image/jpeg', caption: 'After conflict' })

      race_lookups = 0
      service = described_class.new(inbox: inbox, params: payload, prepared_attachment: prepared)
      allow(service).to receive(:find_message_by_source_id).and_wrap_original do |orig, sid|
        race_lookups += 1
        race_lookups == 1 ? nil : orig.call(sid)
      end
      allow(service).to receive(:process_concurrently_created_message?).and_return(false)

      service.perform
      expect(placeholder.reload.content).to eq('After conflict')
      expect(placeholder.attachments.count).to eq(1)
      expect(placeholder.attachments.first.file.blob.download).to eq('rewound-bytes')
    end
  end

  describe 'downstream hooks suppressed on 131060 and fired strictly once after hydration' do
    it 'suppresses listeners and jobs on 131060 placeholder' do
      ingest(unsupported_payload(source_id: 'wamid.suppress'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.suppress')
      event = Events::Base.new('message.created', Time.zone.now, message: placeholder)

      resolver_result = Confirmations::InboundTextResolver.new(
        account: account, conversation: placeholder.conversation, message: placeholder
      ).perform
      expect(resolver_result[:reason]).to eq('unavailable_placeholder')
      expect(Reminders::IncomingReplyCancellationService.customer_incoming_message?(placeholder)).to be(false)
      expect(AutomationRuleListener.instance.send(:ignore_message_created_event?, event)).to be(true)
      expect(Captain::ReplySuggestion::DismissalTracker).not_to receive(:message_created)
      CaptainListener.instance.message_created(event)
      expect(Captain::Labels::SmartTaggingService).not_to receive(:new)
      Captain::Labels::AutoTagConversationJob.new.perform(placeholder.conversation_id, trigger_message_id: placeholder.id)
    end

    it 'fires async message.created, confirmations, auto-tag, and audio transcription strictly once after hydration' do
      account.enable_features!('audio_transcriptions')
      confirm_calls = 0
      allow(Confirmations::InboundTextResolver).to receive(:new).and_wrap_original do |orig, **kwargs|
        resolver = orig.call(**kwargs)
        allow(resolver).to receive(:perform).and_wrap_original do |perf|
          result = perf.call
          confirm_calls += 1 unless result[:reason] == 'unavailable_placeholder'
          result
        end
        resolver
      end
      allow(Captain::Labels::SmartTaggingService).to receive(:enabled_for_account?).and_return(true)

      enqueued_async_events = []
      allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch) do |event_name, _ts, data|
        enqueued_async_events << [event_name, data[:message].id] if event_name == Events::Types::MESSAGE_CREATED
      end

      ingest(unsupported_payload(source_id: 'wamid.hooks'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.hooks')
      expect(enqueued_async_events).to be_empty

      audio = prepared_media_double(media_id: 'aud-once', content: 'ogg-audio', filename: 'voice.ogg', content_type: 'audio/ogg')
      expect do
        ingest(
          webhook_params(id: 'wamid.hooks', type: 'audio', timestamp: '1700000005',
                         audio: { id: 'aud-once', mime_type: 'audio/ogg', caption: 'Да, подтверждаю запись' }),
          prepared_attachment: audio
        )
      end.to have_enqueued_job(Messages::AudioTranscriptionJob).once
         .and have_enqueued_job(Captain::Labels::AutoTagConversationJob).once

      expect(confirm_calls).to eq(1)
      expect(enqueued_async_events).to eq([[Events::Types::MESSAGE_CREATED, placeholder.id]])
      expect(Reminders::IncomingReplyCancellationService.customer_incoming_message?(placeholder.reload)).to be(true)
    end

    it 'removes orphan file from DiskService when upload writes bytes and then raises IOError (M3)' do
      ingest(unsupported_payload(source_id: 'wamid.disk-orphan'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.disk-orphan')
      payload = webhook_params(id: 'wamid.disk-orphan', type: 'image', timestamp: '1700000004',
                               image: { id: 'img-disk', mime_type: 'image/jpeg', caption: 'Disk retry' })
      prepared = prepared_media_double(media_id: 'img-disk', content: 'real-disk-bytes', filename: 'd.jpg', content_type: 'image/jpeg')

      written_key = nil
      allow(ActiveStorage::Blob.service).to receive(:upload).and_wrap_original do |orig, key, io, **opts|
        orig.call(key, io, **opts)
        written_key = key
        expect(ActiveStorage::Blob.service.exist?(key)).to be(true)
        raise IOError, 'post-write disk failure'
      end

      expect { ingest(payload, prepared_attachment: prepared) }.to raise_error(IOError, 'post-write disk failure')
      expect(written_key).to be_present
      expect(ActiveStorage::Blob.service.exist?(written_key)).to be(false)
      expect(placeholder.reload.whatsapp_recoverable_placeholder?).to be(true)
      expect(placeholder.attachments.count).to eq(0)
    end

    it 'emits one Dashboard message.updated for Flow hydration and preserves last_activity_at for Flow note and extra contact cards (M4)' do
      updates = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, ts, data|
        if event_name == Events::Types::MESSAGE_UPDATED
          updates << [data[:message].id, data[:message].content, data[:message].content_attributes['whatsapp_flow_intake']]
        end
        orig.call(event_name, ts, data)
      end

      ingest(unsupported_payload(source_id: 'wamid.flow-m4', timestamp: '1700000000'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.flow-m4')
      initial_activity = placeholder.conversation.reload.last_activity_at

      ingest(
        webhook_params(
          id: 'wamid.flow-m4', type: 'interactive', timestamp: '1700000006',
          interactive: {
            type: 'nfm_reply',
            nfm_reply: {
              name: 'flow', body: 'Sent',
              response_json: { onelink_flow_kind: 'clinic_intake', request_type: 'appointment', client_full_name: 'Dana', details: 'AM' }.to_json
            }
          }
        )
      )

      flow_updates = updates.select { |msg_id, _, _| msg_id == placeholder.id }
      expect(flow_updates.size).to eq(1)
      expect(flow_updates.first[1]).to include('Dana')
      expect(flow_updates.first[2]).to include('status' => 'received')
      expect(placeholder.conversation.reload.last_activity_at.to_i).to eq(initial_activity.to_i)

      ingest(unsupported_payload(source_id: 'wamid.mc-m4', timestamp: '1700000000'))
      mc_conv = inbox.messages.find_by!(source_id: 'wamid.mc-m4').conversation
      mc_activity = mc_conv.reload.last_activity_at
      contacts = [
        { name: { formatted_name: 'First' }, phones: [{ phone: '+77010000101' }] },
        { name: { formatted_name: 'Second' }, phones: [{ phone: '+77010000102' }] }
      ]
      ingest(webhook_params(id: 'wamid.mc-m4', type: 'contacts', timestamp: '1700000010', contacts: contacts))
      expect(mc_conv.reload.last_activity_at.to_i).to eq(mc_activity.to_i)
    end

    it 'skips InboundResponseProcessor on late 131060 against an unprocessed Flow message but allows real Flow retry (M6)' do
      ingest(webhook_params(id: 'wamid.flow-seed', type: 'text', timestamp: '1700000001', text: { body: 'Seed' }))
      seed = inbox.messages.find_by!(source_id: 'wamid.flow-seed')
      flow_msg = create(
        :message,
        account: account, inbox: inbox, conversation: seed.conversation, message_type: :incoming, sender: seed.sender,
        source_id: 'wamid.flow-m6', content: 'Sent',
        content_attributes: {
          whatsapp_flow_response: {
            name: 'flow', body: 'Sent',
            response: { onelink_flow_kind: 'clinic_intake', request_type: 'appointment', client_full_name: 'Unprocessed', details: 'Slot' }
          }
        }
      )

      ingest(unsupported_payload(source_id: 'wamid.flow-m6', timestamp: '1700000005'))
      expect(flow_msg.reload.content).to eq('Sent')
      expect(flow_msg.content_attributes['whatsapp_flow_intake']).to be_nil

      ingest(
        webhook_params(
          id: 'wamid.flow-m6', type: 'interactive', timestamp: '1700000006',
          interactive: {
            type: 'nfm_reply',
            nfm_reply: {
              name: 'flow', body: 'Sent',
              response_json: {
                onelink_flow_kind: 'clinic_intake', request_type: 'appointment', client_full_name: 'Unprocessed', details: 'Slot'
              }.to_json
            }
          }
        )
      )
      expect(flow_msg.reload.content_attributes.dig('whatsapp_flow_intake', 'status')).to eq('received')
    end

    it 'suppresses conversation_created automation on placeholder-only conversation and fires once on hydration (M7)' do
      create(
        :automation_rule,
        account: account,
        event_name: 'conversation_created',
        conditions: [{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox.id], query_operator: nil }],
        actions: [{ action_name: 'add_private_note', action_params: ['Automated welcome note'] }]
      )
      async_conv_created = []
      allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch) do |event_name, _ts, data|
        async_conv_created << data[:conversation].id if event_name == Events::Types::CONVERSATION_CREATED
      end

      ingest(unsupported_payload(source_id: 'wamid.m7-1', timestamp: '1700000000'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.m7-1')
      conv = placeholder.conversation
      expect(async_conv_created).to be_empty

      AutomationRuleListener.instance.conversation_created(Events::Base.new('conversation.created', Time.zone.now, conversation: conv))
      expect(conv.messages.where(private: true, content: 'Automated welcome note').count).to eq(0)

      ingest(webhook_params(id: 'wamid.m7-1', type: 'text', timestamp: '1700000002', text: { body: 'Real hello' }))
      expect(async_conv_created).to eq([conv.id])

      AutomationRuleListener.instance.conversation_created(Events::Base.new('conversation.created', Time.zone.now, conversation: conv.reload))
      expect(conv.messages.where(private: true, content: 'Automated welcome note').count).to eq(1)

      ingest(unsupported_payload(source_id: 'wamid.m7-2', timestamp: '1700000005'))
      ingest(webhook_params(id: 'wamid.m7-2', type: 'text', timestamp: '1700000006', text: { body: 'Second msg' }))
      expect(async_conv_created).to eq([conv.id])
    end

    it 'preserves backwards-compatible dedup for legacy :contact:0 rows (M2)' do
      ingest(webhook_params(id: 'wamid.leg-seed', type: 'text', timestamp: '1700000001', text: { body: 'Seed' }))
      seed = inbox.messages.find_by!(source_id: 'wamid.leg-seed')
      create(:message, account: account, inbox: inbox, conversation: seed.conversation, message_type: :incoming,
                       sender: seed.sender, source_id: 'wamid.legacy-mc:contact:0', content: 'Legacy Alice')
      create(:message, account: account, inbox: inbox, conversation: seed.conversation, message_type: :incoming,
                       sender: seed.sender, source_id: 'wamid.legacy-mc:contact:1', content: 'Legacy Bob')

      contacts = [
        { name: { formatted_name: 'Legacy Alice' }, phones: [{ phone: '+77010000201' }] },
        { name: { formatted_name: 'Legacy Bob' }, phones: [{ phone: '+77010000202' }] }
      ]
      ingest(unsupported_payload(source_id: 'wamid.legacy-mc', timestamp: '1700000005'))
      ingest(webhook_params(id: 'wamid.legacy-mc', type: 'contacts', timestamp: '1700000006', contacts: contacts))
      expect(inbox.messages.where("source_id LIKE 'wamid.legacy-mc%'").count).to eq(2)
    end
  end

  describe 'PostgreSQL multi-threaded concurrency' do
    self.use_transactional_tests = false

    after do
      ConversationStatusTransition.where(account_id: account.id).delete_all
      Reminder.where(account_id: account.id).delete_all
      ContactChannelProfile.where(account_id: account.id).delete_all
      account.destroy!
    end

    it 'hydrates a 131060 placeholder once under concurrent threads with single interactive/nfm_reply processing' do
      ingest(unsupported_payload(source_id: 'wamid.pg-flow'))
      flow_payload = webhook_params(
        id: 'wamid.pg-flow',
        type: 'interactive',
        timestamp: '1700000006',
        interactive: {
          type: 'nfm_reply',
          nfm_reply: {
            name: 'flow',
            body: 'Sent',
            response_json: {
              onelink_flow_kind: 'clinic_intake',
              request_type: 'appointment',
              client_full_name: 'Aigerim Test',
              details: 'Morning slot'
            }.to_json
          }
        }
      )

      allow(Whatsapp::MessageDedupLock).to receive(:new).and_return(
        instance_double(Whatsapp::MessageDedupLock, acquire!: true, release!: true)
      )

      barrier = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            barrier.pop
            described_class.new(inbox: inbox, params: flow_payload.deep_dup).perform
          end
        end
      end
      2.times { barrier << :go }
      threads.each(&:join)

      hydrated = inbox.messages.find_by!(source_id: 'wamid.pg-flow')
      expect(inbox.messages.where(source_id: 'wamid.pg-flow').count).to eq(1)
      expect(hydrated.content_attributes.dig('whatsapp_flow_intake', 'status')).to eq('received')
      expect(hydrated.conversation.messages.where(message_type: :activity, private: true).count).to eq(1)
    end

    it 'guards concurrent direct InboundResponseProcessor runs atomically with a single note' do
      ingest(webhook_params(id: 'wamid.pg-seed', type: 'text', timestamp: '1700000001', text: { body: 'Seed' }))
      seed = inbox.messages.find_by!(source_id: 'wamid.pg-seed')
      flow_msg = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: seed.conversation,
        message_type: :incoming,
        sender: seed.sender,
        source_id: 'wamid.pg-flow-direct',
        content: 'Sent',
        content_attributes: {
          whatsapp_flow_response: {
            name: 'flow',
            body: 'Sent',
            response: {
              onelink_flow_kind: 'clinic_intake',
              request_type: 'appointment',
              client_full_name: 'Concurrent Patient',
              details: 'Evening'
            }
          }
        }
      )

      barrier = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            barrier.pop
            Whatsapp::Flows::InboundResponseProcessor.new(inbox: inbox, message: Message.find(flow_msg.id)).perform
          end
        end
      end
      2.times { barrier << :go }
      threads.each(&:join)

      expect(seed.conversation.messages.where(message_type: :activity, private: true).count).to eq(1)
    end

    it 'aborts hydration when contact is blocked while waiting for placeholder row lock (H1)' do
      ingest(unsupported_payload(source_id: 'wamid.pg-h1'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.pg-h1')
      contact = placeholder.sender
      payload = webhook_params(id: 'wamid.pg-h1', type: 'text', timestamp: '1700000005', text: { body: 'Blocked while waiting' })

      lock_held = Queue.new
      t1_ready = Queue.new
      blocker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Message.find(placeholder.id).with_lock do
            lock_held << :locked
            t1_ready.pop
            sleep 0.15
            Contact.find(contact.id).update!(blocked: true)
          end
        end
      end

      lock_held.pop
      hydrator = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          svc = described_class.new(inbox: inbox, params: payload)
          allow(svc).to receive(:placeholder_hydratable?).and_wrap_original do |orig, *args|
            res = orig.call(*args)
            t1_ready << :waiting
            res
          end
          svc.perform
        end
      end

      [blocker, hydrator].each(&:join)
      expect(placeholder.reload.whatsapp_recoverable_placeholder?).to be(true)
      expect(placeholder.content).not_to eq('Blocked while waiting')
    end

    it 'converges concurrent 2-card contacts and 131060 race to 2 cards with 0 stray placeholders (M2)' do
      contacts = [
        { name: { formatted_name: 'Race Alice' }, phones: [{ phone: '+77010000301' }] },
        { name: { formatted_name: 'Race Bob' }, phones: [{ phone: '+77010000302' }] }
      ]
      contacts_payload = webhook_params(id: 'wamid.pg-mc-race', type: 'contacts', timestamp: '1700000003', contacts: contacts)
      placeholder_payload = unsupported_payload(source_id: 'wamid.pg-mc-race', timestamp: '1700000001')

      paused = Queue.new
      resume = Queue.new
      contacts_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          svc = described_class.new(inbox: inbox, params: contacts_payload)
          allow(svc).to receive(:process_concurrently_created_message?) do
            paused << :paused
            resume.pop
            false
          end
          svc.perform
        end
      end

      paused.pop
      described_class.new(inbox: inbox, params: placeholder_payload).perform
      resume << :go
      contacts_thread.join

      rows = inbox.messages.where("source_id LIKE 'wamid.pg-mc-race%'").order(:id)
      expect(rows.pluck(:source_id, :content)).to eq([['wamid.pg-mc-race', 'Race Alice'], ['wamid.pg-mc-race:contact:1', 'Race Bob']])
      expect(rows.any?(&:whatsapp_recoverable_placeholder?)).to be(false)
    end

    it 'invokes Confirmations::InboundTextResolver strictly once on PostgreSQL RecordNotUnique photo race (M5)' do
      ingest(webhook_params(id: 'wamid.pg-m5-seed', type: 'text', timestamp: '1700000001', text: { body: 'Seed' }))
      allow(Whatsapp::MessageDedupLock).to receive(:new).and_return(
        instance_double(Whatsapp::MessageDedupLock, acquire!: true, release!: true)
      )
      confirm_calls = 0
      mutex = Mutex.new
      allow(Confirmations::InboundTextResolver).to receive(:new).and_wrap_original do |orig, **kwargs|
        resolver = orig.call(**kwargs)
        allow(resolver).to receive(:perform).and_wrap_original do |perf|
          mutex.synchronize { confirm_calls += 1 }
          perf.call
        end
        resolver
      end

      payload = webhook_params(id: 'wamid.pg-m5-photo', type: 'image', timestamp: '1700000004',
                               image: { id: 'img-m5', mime_type: 'image/jpeg', caption: 'Да' })
      barrier = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            prepared = prepared_media_double(media_id: 'img-m5', content: 'photo-bytes', filename: 'p.jpg', content_type: 'image/jpeg')
            svc = described_class.new(inbox: inbox, params: payload.deep_dup, prepared_attachment: prepared)
            first_lookup_skipped = false
            allow(svc).to receive(:find_message_by_source_id).and_wrap_original do |orig, sid|
              if first_lookup_skipped
                orig.call(sid)
              else
                first_lookup_skipped = true
                nil
              end
            end
            allow(svc).to receive(:process_concurrently_created_message?).and_return(false)
            barrier.pop
            svc.perform
          end
        end
      end
      2.times { barrier << :go }
      threads.each(&:join)

      expect(inbox.messages.where(source_id: 'wamid.pg-m5-photo').count).to eq(1)
      expect(confirm_calls).to eq(1)
    end

    it 'hydrates the 1st of two 131060 placeholders concurrently without PG json errors (R2-H1)' do
      async_conv_created = []
      allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, ts, data|
        async_conv_created << data[:conversation].id if event_name == Events::Types::CONVERSATION_CREATED
        orig.call(event_name, ts, data)
      end

      ingest(unsupported_payload(source_id: 'wamid.r2-h1-a', timestamp: '1700000001'))
      ingest(unsupported_payload(source_id: 'wamid.r2-h1-b', timestamp: '1700000002'))
      first_msg = inbox.messages.find_by!(source_id: 'wamid.r2-h1-a')
      second_msg = inbox.messages.find_by!(source_id: 'wamid.r2-h1-b')
      conv = first_msg.conversation
      expect(conv.whatsapp_recoverable_placeholder_only?).to be(true)
      expect(async_conv_created).to be_empty

      allow(Whatsapp::MessageDedupLock).to receive(:new).and_return(
        instance_double(Whatsapp::MessageDedupLock, acquire!: true, release!: true)
      )
      payload = webhook_params(id: 'wamid.r2-h1-a', type: 'text', timestamp: '1700000005', text: { body: 'Hydrated 1st' })
      barrier = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            barrier.pop
            described_class.new(inbox: inbox, params: payload.deep_dup).perform
          end
        end
      end
      2.times { barrier << :go }
      threads.each(&:join)

      expect(first_msg.reload.content).to eq('Hydrated 1st')
      expect(first_msg.whatsapp_recoverable_placeholder?).to be(false)
      expect(second_msg.reload.whatsapp_recoverable_placeholder?).to be(true)
      expect(conv.reload.whatsapp_recoverable_placeholder_only?).to be(false)
      expect(async_conv_created).to eq([conv.id])
    end

    it 'aborts all cards in a 2-card contacts race when sender is blocked mid-race (R2-H2)' do
      contacts = [
        { name: { formatted_name: 'Blocked Alice' }, phones: [{ phone: '+77010000401' }] },
        { name: { formatted_name: 'Blocked Bob' }, phones: [{ phone: '+77010000402' }] }
      ]
      contacts_payload = webhook_params(id: 'wamid.r2-h2-mc', type: 'contacts', timestamp: '1700000005', contacts: contacts)
      placeholder_payload = unsupported_payload(source_id: 'wamid.r2-h2-mc', timestamp: '1700000001')

      paused = Queue.new
      resume = Queue.new
      contacts_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          svc = described_class.new(inbox: inbox, params: contacts_payload)
          allow(svc).to receive(:set_conversation).and_wrap_original do |orig, *args|
            paused << :paused
            resume.pop
            orig.call(*args)
          end
          svc.perform
        end
      end

      paused.pop
      described_class.new(inbox: inbox, params: placeholder_payload).perform
      inbox.messages.find_by!(source_id: 'wamid.r2-h2-mc').sender.update!(blocked: true)
      resume << :go
      contacts_thread.join

      rows = inbox.messages.where("source_id LIKE 'wamid.r2-h2-mc%'").order(:id)
      expect(rows.pluck(:source_id)).to eq(['wamid.r2-h2-mc'])
      expect(rows.first.whatsapp_recoverable_placeholder?).to be(true)
    end

    it 'handles deferred conversation_created across all 4 lifecycle scenarios on PostgreSQL (R2-M1)' do
      async_conv_created = []
      allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, ts, data|
        async_conv_created << data[:conversation].id if event_name == Events::Types::CONVERSATION_CREATED
        orig.call(event_name, ts, data)
      end

      # 1. Normal conversation (real message) -> fires once
      ingest(webhook_params(id: 'wamid.m1-norm', type: 'text', timestamp: '1700000001', text: { body: 'Normal' }))
      c1 = inbox.messages.find_by!(source_id: 'wamid.m1-norm').conversation
      expect(async_conv_created.count(c1.id)).to eq(1)

      # 2. Pre-existing empty conversation + 131060 + hydration -> fires once (at creation), NOT on hydration
      wa_id2 = '77015551235'
      contact2 = create(:contact, account: account, phone_number: "+#{wa_id2}")
      ci2 = create(:contact_inbox, inbox: inbox, contact: contact2, source_id: wa_id2)
      c2 = create(:conversation, account: account, inbox: inbox, contact: contact2, contact_inbox: ci2)
      expect(async_conv_created.count(c2.id)).to eq(1)
      p2_base = { phone_number: whatsapp_channel.phone_number, object: 'whatsapp_business_account', entry: [{ changes: [{ value: {
        contacts: [{ profile: { name: 'Empty' }, wa_id: wa_id2 }],
        messages: [{ id: 'wamid.m1-empty', from: wa_id2, type: 'unsupported', timestamp: '1700000001', errors: [{ code: 131_060, title: 'U' }] }]
      } }] }] }.with_indifferent_access
      ingest(p2_base)
      p2_real = p2_base.deep_dup
      p2_real[:entry][0][:changes][0][:value][:messages] = [
        { id: 'wamid.m1-empty', from: wa_id2, type: 'text', timestamp: '1700000002', text: { body: 'Hi' } }
      ]
      ingest(p2_real)
      expect(async_conv_created.count(c2.id)).to eq(1)

      # 3. New conv from 131060 + DIFFERENT real message + later hydration of 131060 -> fires once (on real message)
      wa_id3 = '77015551236'
      p3 = lambda do |msg|
        { phone_number: whatsapp_channel.phone_number, object: 'whatsapp_business_account', entry: [{ changes: [{ value: {
          contacts: [{ profile: { name: 'Diff' }, wa_id: wa_id3 }], messages: [msg.merge(from: wa_id3)]
        } }] }] }.with_indifferent_access
      end
      ingest(p3.call(id: 'wamid.m1-d1', type: 'unsupported', timestamp: '1700000001', errors: [{ code: 131_060, title: 'U' }]))
      c3 = inbox.messages.find_by!(source_id: 'wamid.m1-d1').conversation
      expect(async_conv_created.count(c3.id)).to eq(0)
      ingest(p3.call(id: 'wamid.m1-d2', type: 'text', timestamp: '1700000002', text: { body: 'Different real' }))
      expect(async_conv_created.count(c3.id)).to eq(1)
      ingest(p3.call(id: 'wamid.m1-d1', type: 'text', timestamp: '1700000003', text: { body: 'Old hydrated' }))
      expect(async_conv_created.count(c3.id)).to eq(1)
    end

    it 'deletes uploaded DiskService file when outer PostgreSQL transaction rolls back after photo hydration (R2-M2)' do
      ingest(unsupported_payload(source_id: 'wamid.r2-m2', timestamp: '1700000001'))
      placeholder = inbox.messages.find_by!(source_id: 'wamid.r2-m2')
      payload = webhook_params(id: 'wamid.r2-m2', type: 'image', timestamp: '1700000003',
                               image: { id: 'img-r2-m2', mime_type: 'image/jpeg', caption: 'Outer rollback' })
      uploaded_keys = []
      allow(ActiveStorage::Blob.service).to receive(:upload).and_wrap_original do |orig, key, io, **kwargs|
        uploaded_keys << key
        orig.call(key, io, **kwargs)
      end

      ActiveRecord::Base.transaction do
        prepared = prepared_media_double(media_id: 'img-r2-m2', content: "\x00\xFFphoto".b, filename: 'p.jpg', content_type: 'image/jpeg')
        ingest(payload, prepared_attachment: prepared)
        raise ActiveRecord::Rollback
      end

      expect(uploaded_keys.size).to eq(1)
      expect(ActiveStorage::Blob.service.exist?(uploaded_keys.first)).to be(false)
      expect(ActiveStorage::Blob.find_by(key: uploaded_keys.first)).to be_nil
      expect(placeholder.reload.whatsapp_recoverable_placeholder?).to be(true)
      expect(placeholder.attachments.count).to eq(0)

      prepared_ok = prepared_media_double(media_id: 'img-r2-m2', content: "\x00\xFFphoto".b, filename: 'p.jpg', content_type: 'image/jpeg')
      ingest(payload, prepared_attachment: prepared_ok)
      committed_key = placeholder.reload.attachments.first.file.blob.key
      expect(ActiveStorage::Blob.service.exist?(committed_key)).to be(true)
    end

    it 'emits one final Flow message.updated both standalone and inside an outer PostgreSQL transaction (R2-M3)' do
      updates = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, ts, data|
        updates << [data[:message].id, data[:message].content_attributes['whatsapp_flow_intake']] if event_name == Events::Types::MESSAGE_UPDATED
        orig.call(event_name, ts, data)
      end

      flow_payload = lambda do |sid, name|
        webhook_params(
          id: sid, type: 'interactive', timestamp: '1700000006',
          interactive: {
            type: 'nfm_reply',
            nfm_reply: {
              name: 'flow', body: 'Sent',
              response_json: { onelink_flow_kind: 'clinic_intake', request_type: 'appointment', client_full_name: name, details: 'AM' }.to_json
            }
          }
        )
      end

      ingest(unsupported_payload(source_id: 'wamid.r2-m3-a', timestamp: '1700000001'))
      msg_a = inbox.messages.find_by!(source_id: 'wamid.r2-m3-a')
      ingest(flow_payload.call('wamid.r2-m3-a', 'Standalone'))
      a_events = updates.select { |id, _| id == msg_a.id }
      expect(a_events.size).to eq(1)
      expect(a_events.first[1]).to include('status' => 'received')

      ingest(unsupported_payload(source_id: 'wamid.r2-m3-b', timestamp: '1700000002'))
      msg_b = inbox.messages.find_by!(source_id: 'wamid.r2-m3-b')
      ActiveRecord::Base.transaction { ingest(flow_payload.call('wamid.r2-m3-b', 'OuterTxn')) }
      b_events = updates.select { |id, _| id == msg_b.id }
      expect(b_events.size).to eq(1)
      expect(b_events.first[1]).to include('status' => 'received')
    end

    it 'does not reopen a resolved conversation on 131060 and reopens once on hydration (R2-M4a)' do
      inbox.update!(lock_to_single_conversation: true)
      create(
        :automation_rule,
        account: account, event_name: 'conversation_opened',
        conditions: [{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox.id], query_operator: nil }],
        actions: [{ action_name: 'add_private_note', action_params: ['Opened by automation'] }]
      )
      opened_events = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, ts, data|
        opened_events << data[:conversation].id if event_name == Events::Types::CONVERSATION_OPENED
        orig.call(event_name, ts, data)
      end

      ingest(webhook_params(id: 'wamid.r2-m4a-seed', type: 'text', timestamp: 3.minutes.ago.to_i.to_s, text: { body: 'Initial' }))
      conv = inbox.messages.find_by!(source_id: 'wamid.r2-m4a-seed').conversation
      conv.resolved!
      opened_events.clear

      ingest(unsupported_payload(source_id: 'wamid.r2-m4a-ph', timestamp: 30.seconds.ago.to_i.to_s))
      expect(conv.reload.status).to eq('resolved')
      expect(opened_events).to be_empty

      ingest(webhook_params(id: 'wamid.r2-m4a-ph', type: 'text', timestamp: Time.current.to_i.to_s, text: { body: 'Real reopen' }))
      expect(conv.reload.status).to eq('open')
      expect(opened_events).to eq([conv.id])
      AutomationRuleListener.instance.conversation_opened(Events::Base.new('conversation.opened', Time.zone.now, conversation: conv))
      expect(conv.messages.where(private: true, content: 'Opened by automation').count).to eq(1)
    end

    it 'does not shift a pending from_last_inbound reminder on 131060 and reschedules on hydration (R2-M4b)' do
      ingest(webhook_params(id: 'wamid.r2-m4b-seed', type: 'text', timestamp: 3.minutes.ago.to_i.to_s, text: { body: 'Initial' }))
      conv = inbox.messages.find_by!(source_id: 'wamid.r2-m4b-seed').conversation
      reminder = create(
        :reminder, :relative,
        account: account, conversation: conv, remindable: conv, target_conversation: conv,
        target_inbox: inbox, target_contact: conv.contact, target_contact_inbox: conv.contact_inbox,
        relative_anchor: 'conversation.last_incoming_message_at', relative_offset_seconds: 3600,
        auto_cancel_on_incoming: false
      )
      original_scheduled_at = reminder.reload.scheduled_at

      ingest(unsupported_payload(source_id: 'wamid.r2-m4b-ph', timestamp: 30.seconds.ago.to_i.to_s))
      expect(reminder.reload.scheduled_at.to_i).to eq(original_scheduled_at.to_i)
      Reminders::SyncConversationTimingService.new(conversation: conv).perform
      expect(reminder.reload.scheduled_at.to_i).to eq(original_scheduled_at.to_i)

      ingest(webhook_params(id: 'wamid.r2-m4b-ph', type: 'text', timestamp: Time.current.to_i.to_s, text: { body: 'Hydrated reply' }))
      hydrated = inbox.messages.find_by!(source_id: 'wamid.r2-m4b-ph')
      expect(reminder.reload.scheduled_at.to_i).to eq((hydrated.created_at + 3600).to_i)
      expect(reminder.scheduled_at.to_i).to be > original_scheduled_at.to_i
    end

    it 'uses base source_id for card 0 only on Cloud while base service keeps :contact:0 (R3-L1)' do
      msg = { id: 'wamid.r3-l1' }.with_indifferent_access
      cloud_service = described_class.new(inbox: inbox, params: {})
      base_service = Whatsapp::IncomingMessageBaseService.new(inbox: inbox, params: {})

      expect(cloud_service.send(:contact_message_source_id, msg, 0, 2)).to eq('wamid.r3-l1')
      expect(cloud_service.send(:contact_message_source_id, msg, 1, 2)).to eq('wamid.r3-l1:contact:1')
      expect(base_service.send(:contact_message_source_id, msg, 0, 2)).to eq('wamid.r3-l1:contact:0')
      expect(base_service.send(:contact_message_source_id, msg, 1, 2)).to eq('wamid.r3-l1:contact:1')
    end

    it 'runs queued conversation_created automation for an earlier empty conversation even after 131060 arrives (R3-M1)' do
      create(
        :automation_rule,
        account: account,
        event_name: 'conversation_created',
        conditions: [{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox.id], query_operator: nil }],
        actions: [{ action_name: 'add_private_note', action_params: ['Empty conv welcome'] }]
      )
      wa_id = '77015559901'
      contact = create(:contact, account: account, phone_number: "+#{wa_id}")
      ci = create(:contact_inbox, inbox: inbox, contact: contact, source_id: wa_id)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: ci)
      expect(conv.reload.whatsapp_deferred_conversation_created?).to be(false)

      ph_params = {
        phone_number: whatsapp_channel.phone_number,
        object: 'whatsapp_business_account',
        entry: [{ changes: [{ value: {
          contacts: [{ profile: { name: 'Queued' }, wa_id: wa_id }],
          messages: [{ id: 'wamid.r3-m1', from: wa_id, type: 'unsupported', timestamp: '1700000001',
                       errors: [{ code: 131_060, title: 'Unavailable' }] }]
        } }] }]
      }.with_indifferent_access
      ingest(ph_params)
      expect(conv.reload.whatsapp_recoverable_placeholder_only?).to be(true)
      expect(conv.whatsapp_deferred_conversation_created?).to be(false)

      AutomationRuleListener.instance.conversation_created(Events::Base.new('conversation.created', Time.zone.now, conversation: conv.reload))
      expect(conv.messages.where(private: true, content: 'Empty conv welcome').count).to eq(1)

      real_params = ph_params.deep_dup
      real_params[:entry][0][:changes][0][:value][:messages] = [
        { id: 'wamid.r3-m1', from: wa_id, type: 'text', timestamp: '1700000002', text: { body: 'Hydrated' } }
      ]
      async_conv_created = []
      allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch) do |event_name, _ts, data|
        async_conv_created << data[:conversation].id if event_name == Events::Types::CONVERSATION_CREATED
      end
      ingest(real_params)
      expect(async_conv_created).to be_empty
    end

    it 'keeps a pending reminder anchored to 131051 even after 5 consecutive 131060 placeholders (R3-M3)' do
      base_time = Time.current.change(usec: 0)
      ingest(webhook_params(id: 'wamid.r3-m3-seed', type: 'text', timestamp: (base_time - 60).to_i.to_s, text: { body: 'Earlier text' }))
      conv = inbox.messages.find_by!(source_id: 'wamid.r3-m3-seed').conversation
      ingest(unsupported_payload(source_id: 'wamid.r3-m3-131051', timestamp: base_time.to_i.to_s, code: 131_051,
                                 title: 'Unsupported message type'))
      msg_131051 = inbox.messages.find_by!(source_id: 'wamid.r3-m3-131051')

      reminder = create(
        :reminder, :relative,
        account: account, conversation: conv, remindable: conv, target_conversation: conv,
        target_inbox: inbox, target_contact: conv.contact, target_contact_inbox: conv.contact_inbox,
        relative_anchor: 'conversation.last_incoming_message_at', relative_offset_seconds: 3600,
        auto_cancel_on_incoming: false
      )
      expected_at = (msg_131051.created_at + 3600).to_i
      expect(reminder.reload.scheduled_at.to_i).to eq(expected_at)

      5.times do |idx|
        ingest(unsupported_payload(source_id: "wamid.r3-m3-131060-#{idx}", timestamp: (base_time + ((idx + 1) * 15)).to_i.to_s))
        Reminders::SyncConversationTimingService.new(conversation: conv).perform
        expect(reminder.reload.scheduled_at.to_i).to eq(expected_at)
      end
    end
  end
end
