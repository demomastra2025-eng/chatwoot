require 'rails_helper'

RSpec.describe SendReplyJob do
  subject(:job) { described_class.perform_later(message) }

  let(:message) { create(:message) }

  it 'enqueues the job' do
    expect { job }.to have_enqueued_job(described_class)
      .with(message)
      .on_queue('outbound_messages')
  end

  context 'when the job is triggered on a new message' do
    let(:process_service) { double }

    before do
      allow(process_service).to receive(:perform)
    end

    it 'calls Facebook::SendOnFacebookService when its facebook message' do
      stub_request(:post, /graph.facebook.com/)
      facebook_channel = create(:channel_facebook_page)
      facebook_inbox = create(:inbox, channel: facebook_channel)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: facebook_inbox))
      allow(Facebook::SendOnFacebookService).to receive(:new).with(message: message).and_return(process_service)
      expect(Facebook::SendOnFacebookService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Twitter::SendOnTwitterService when its twitter message' do
      twitter_channel = create(:channel_twitter_profile)
      twitter_inbox = create(:inbox, channel: twitter_channel)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: twitter_inbox))
      allow(Twitter::SendOnTwitterService).to receive(:new).with(message: message).and_return(process_service)
      expect(Twitter::SendOnTwitterService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Twilio::SendOnTwilioService when its twilio message' do
      twilio_channel = create(:channel_twilio_sms)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: twilio_channel.inbox))
      allow(Twilio::SendOnTwilioService).to receive(:new).with(message: message).and_return(process_service)
      expect(Twilio::SendOnTwilioService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Telegram::SendOnTelegramService when its telegram message' do
      telegram_channel = create(:channel_telegram)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: telegram_channel.inbox))
      allow(Telegram::SendOnTelegramService).to receive(:new).with(message: message).and_return(process_service)
      expect(Telegram::SendOnTelegramService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Line:SendOnLineService when its line message' do
      line_channel = create(:channel_line)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: line_channel.inbox))
      allow(Line::SendOnLineService).to receive(:new).with(message: message).and_return(process_service)
      expect(Line::SendOnLineService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Whatsapp:SendOnWhatsappService when its whatsapp message' do
      stub_request(:post, 'https://waba.360dialog.io/v1/configs/webhook')
      whatsapp_channel = create(:channel_whatsapp, sync_templates: false)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: whatsapp_channel.inbox))
      allow(Whatsapp::SendOnWhatsappService).to receive(:new).with(message: message).and_return(process_service)
      expect(Whatsapp::SendOnWhatsappService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Sms::SendOnSmsService when its sms message' do
      sms_channel = create(:channel_sms)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: sms_channel.inbox))
      allow(Sms::SendOnSmsService).to receive(:new).with(message: message).and_return(process_service)
      expect(Sms::SendOnSmsService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Instagram::Direct::SendOnInstagramService when its instagram message' do
      instagram_channel = create(:channel_instagram)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: instagram_channel.inbox))
      allow(Instagram::SendOnInstagramService).to receive(:new).with(message: message).and_return(process_service)
      expect(Instagram::SendOnInstagramService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Instagram::Messenger::SendOnInstagramService when its an instagram_direct_message from facebook channel' do
      stub_request(:post, /graph.facebook.com/)
      facebook_channel = create(:channel_facebook_page)
      facebook_inbox = create(:inbox, channel: facebook_channel)
      conversation = create(:conversation,
                            inbox: facebook_inbox,
                            additional_attributes: { 'type' => 'instagram_direct_message' })
      message = create(:message, message_type: 'outgoing', conversation: conversation)

      allow(Instagram::Messenger::SendOnInstagramService).to receive(:new).with(message: message).and_return(process_service)
      expect(Instagram::Messenger::SendOnInstagramService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Email::SendOnEmailService when its email message' do
      email_channel = create(:channel_email)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: email_channel.inbox))
      allow(Email::SendOnEmailService).to receive(:new).with(message: message).and_return(process_service)
      expect(Email::SendOnEmailService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Messages::SendEmailNotificationService when its webwidget message' do
      webwidget_channel = create(:channel_widget)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: webwidget_channel.inbox))
      allow(Messages::SendEmailNotificationService).to receive(:new).with(message: message).and_return(process_service)
      expect(Messages::SendEmailNotificationService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::Messages::SendEmailNotificationService when its api channel message' do
      api_channel = create(:channel_api)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: api_channel.inbox))
      allow(Messages::SendEmailNotificationService).to receive(:new).with(message: message).and_return(process_service)
      expect(Messages::SendEmailNotificationService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'calls ::WhatsappWeb::SendOnWhatsappWebService when its whatsapp web message' do
      with_modified_env(
        'EVOLUTION_API_URL' => 'https://evolution.example.com',
        'EVOLUTION_API_KEY' => 'test-api-key',
        'FRONTEND_URL' => 'https://app.example.com'
      ) do
        whatsapp_web_channel = create(:channel_whatsapp_web)
        message = create(:message, message_type: 'outgoing',
                                   conversation: create(:conversation, account: whatsapp_web_channel.account, inbox: whatsapp_web_channel.inbox))

        allow(WhatsappWeb::SendOnWhatsappWebService).to receive(:new).with(message: message).and_return(process_service)
        expect(WhatsappWeb::SendOnWhatsappWebService).to receive(:new).with(message: message)
        expect(process_service).to receive(:perform)
        described_class.perform_now(message.id)
      end
    end

    it 'calls ::Tiktok::SendOnTiktokService when its tiktok message' do
      tiktok_channel = create(:channel_tiktok)
      message = create(:message, message_type: 'outgoing', conversation: create(:conversation, inbox: tiktok_channel.inbox))
      allow(Tiktok::SendOnTiktokService).to receive(:new).with(message: message).and_return(process_service)
      expect(Tiktok::SendOnTiktokService).to receive(:new).with(message: message)
      expect(process_service).to receive(:perform)
      described_class.perform_now(message.id)
    end

    it 'does not call channel services for incoming messages' do
      incoming_message = create(:message)
      allow(Messages::SendEmailNotificationService).to receive(:new)

      described_class.perform_now(incoming_message.id)

      expect(Messages::SendEmailNotificationService).not_to have_received(:new)
    end
  end

  context 'when dispatching an appointment touch message' do
    self.use_transactional_tests = false

    let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false) }
    let(:account) { whatsapp_channel.account }
    let(:conversation) do
      create(:conversation, account: account, inbox: whatsapp_channel.inbox).tap do |conv|
        conv.contact_inbox.update!(source_id: '77015550102')
        create(:message, conversation: conv, inbox: whatsapp_channel.inbox, message_type: :incoming, sender: conv.contact)
      end
    end
    let(:starts_at) { 2.hours.from_now.change(usec: 0) }
    let(:appointment) do
      create(:scheduling_appointment, account: account, conversation: conversation, starts_at: starts_at, ends_at: starts_at + 30.minutes)
    end
    let(:sibling) do
      create(:scheduling_appointment, account: account, conversation: conversation, starts_at: starts_at + 1.hour, ends_at: starts_at + 90.minutes)
    end
    let(:reminder) do
      create(:reminder, account: account, touch_conversation: conversation, remindable: appointment, status: :completed, scheduled_at: Time.current)
    end
    let(:outgoing) do
      snapshot = Reminders::AppointmentProviderGuard.start_snapshot([appointment, sibling])
      attrs = { 'touch_id' => reminder.id, Reminders::AppointmentProviderGuard::START_SNAPSHOT_KEY => snapshot }
      create(:message, message_type: :outgoing, conversation: conversation, inbox: whatsapp_channel.inbox, additional_attributes: attrs).tap do |msg|
        reminder.mark_delivery_materialized!(msg.id)
      end
    end

    def probe_concurrent_locks?(appointment_ids, touch_id)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |other|
          other.transaction do
            ids_sql = appointment_ids.map(&:to_i).join(', ')
            other.select_values("SELECT id FROM scheduling_appointments WHERE id IN (#{ids_sql}) ORDER BY id FOR UPDATE NOWAIT")
            other.select_value("SELECT id FROM reminders WHERE id = #{touch_id.to_i} FOR UPDATE NOWAIT")
          end
          true
        end
      end.value
    end

    it 'closes the guard transaction and releases FOR UPDATE locks before calling the channel provider' do
      appointment_ids = [appointment.id, sibling.id]
      message_id = outgoing.id
      baseline_tx = ActiveRecord::Base.connection.open_transactions
      observed = nil
      stub_request(:post, %r{\Ahttps://graph\.facebook\.com/.*/messages\z}).to_return do
        conn = ActiveRecord::Base.connection
        locks = conn.select_rows(<<~SQL.squish)
          SELECT c.relname, l.mode
          FROM pg_locks l
          JOIN pg_class c ON c.oid = l.relation
          WHERE l.pid = pg_backend_pid()
            AND l.granted
            AND c.relname IN ('scheduling_appointments', 'reminders')
        SQL
        observed = {
          open_transactions: conn.open_transactions,
          locks: locks,
          concurrent_lock_acquired: probe_concurrent_locks?(appointment_ids, reminder.id)
        }
        { status: 200, headers: { 'Content-Type' => 'application/json' }, body: { messages: [{ id: 'wamid.guard.free' }] }.to_json }
      end

      described_class.perform_now(message_id)

      expect(observed).to eq(open_transactions: baseline_tx, locks: [], concurrent_lock_acquired: true)
      expect(outgoing.reload.source_id).to eq('wamid.guard.free')
    end
  end
end
