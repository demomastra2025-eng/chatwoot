require 'rails_helper'

RSpec.describe Enterprise::MessageTemplates::HookExecutionService do
  let(:account) { create(:account) }
  let(:ig_channel) { create(:channel_instagram, account: account) }
  let(:inbox) { ig_channel.inbox }
  let!(:assistant) { create(:captain_assistant, account: account) }
  let!(:captain_inbox) { create(:captain_inbox, inbox: inbox) }
  let(:contact) { create(:contact, account: account, email: nil) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, status: :pending) }

  before do
    assistant
    captain_inbox
    Captain::AccountSettings.new(account).update!('conversation' => { 'message_collapse_window_seconds' => 0 })
  end

  def configure_noise_filter(patch, collapse_window: 0)
    Captain::AccountSettings.new(account).update!(
      'conversation' => {
        'message_collapse_window_seconds' => collapse_window,
        'instagram_noise_filter' => patch
      }
    )
  end

  def create_instagram_message!(content:, content_attributes: {}, attachment_file_type: nil, target_conversation: conversation)
    message = nil
    ActiveRecord::Base.transaction do
      message = create(
        :message,
        account: account, inbox: target_conversation.inbox, conversation: target_conversation,
        sender: contact, message_type: :incoming, content: content, content_attributes: content_attributes
      )
      next unless attachment_file_type

      message.attachments.create!(account_id: account.id, file_type: attachment_file_type, external_url: 'https://example.test/media/asset')
      message.reload
    end
    message
  end

  def expected_noise_log(reason, message)
    "skipped_instagram_noise: #{reason} " \
      "account_id=#{account.id} inbox_id=#{inbox.id} " \
      "conversation_id=#{conversation.id} message_id=#{message.id}"
  end

  it 'keeps default-off behavior unchanged when noise filter flags are unset' do
    expect do
      create_instagram_message!(
        content: '😡😡😡',
        content_attributes: { image_type: 'ig_story_reply', story_id: '18120000001' },
        attachment_file_type: :ig_story
      )
    end.to have_enqueued_job(Captain::Conversation::ResponseBuilderJob).with(
      conversation,
      hash_including(expected_last_message_id: kind_of(Integer))
    )
  end

  it 'skips noise before Captain jobs, typing indicator, consent gate, fallback templates, and human handoff' do
    configure_noise_filter(
      { 'ignore_story_mentions' => true, 'ignore_empty_reels' => true, 'ignore_emoji_story_replies' => true }
    )
    Captain::AccountSettings.new(account).update!('safety' => { 'require_explicit_ai_consent' => true })
    account.update!(
      workspace_greeting: { 'enabled' => true, 'message' => 'Welcome!', 'excluded_inbox_ids' => [] },
      workspace_out_of_office: { 'enabled' => true, 'message' => 'Closed now' }
    )
    inbox.update!(
      greeting_enabled: true, greeting_message: 'Welcome!',
      working_hours_enabled: true, out_of_office_message: 'Closed now', enable_email_collect: true
    )
    inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
      closed_all_day: true, open_all_day: false
    )

    expect(Captain::Conversation::BufferedResponseSchedulerService).not_to receive(:new)
    expect(Captain::Conversation::TypingIndicatorService).not_to receive(:turn_on)
    expect(Compliance::ExplicitAiConsentGate).not_to receive(:evaluate_incoming!)

    expect do
      create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
    end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)

    expect(conversation.reload.status).to eq('pending')
    expect(conversation.messages.template.count).to eq(0)
    expect(conversation.messages.outgoing.count).to eq(0)
  end

  it 'emits structured skipped_instagram_noise logs for all four reasons without PII or body text' do
    configure_noise_filter(
      {
        'ignore_story_mentions' => true,
        'ignore_empty_reels' => true,
        'ignore_emoji_story_replies' => true,
        'ignore_all_story_replies' => true
      }
    )
    logged_lines = []
    allow(Rails.logger).to receive(:info) { |msg| logged_lines << msg.to_s }

    mention = create_instagram_message!(
      content: 'private_handle_123 упомянул Вас в истории: ',
      content_attributes: { image_type: 'story_mention', story_id: '18100000001', story_sender: 'private_handle_123' },
      attachment_file_type: :video
    )
    reel = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
    emoji_reply = create_instagram_message!(
      content: '😡😡😡',
      content_attributes: { image_type: 'ig_story_reply', story_id: '18100000002' },
      attachment_file_type: :ig_story
    )
    text_reply = create_instagram_message!(
      content: 'Комментарий к сторис без PII в логах',
      content_attributes: { image_type: 'ig_story_reply', story_id: '18100000003' },
      attachment_file_type: :ig_story
    )

    noise_logs = logged_lines.select { |line| line.include?('skipped_instagram_noise:') }
    expect(noise_logs).to include(
      a_string_including(expected_noise_log(:story_mention, mention)),
      a_string_including(expected_noise_log(:empty_reel, reel)),
      a_string_including(expected_noise_log(:emoji_story_reply, emoji_reply)),
      a_string_including(expected_noise_log(:story_reply, text_reply))
    )
    expect(noise_logs.join("\n")).not_to include('private_handle_123', 'Комментарий к сторис', '😡😡😡')
  end

  it 'does not enqueue BufferedResponseSchedulerService on noise, then processes a subsequent real DM normally' do
    configure_noise_filter({ 'ignore_empty_reels' => true }, collapse_window: 15)

    scheduler = instance_double(Captain::Conversation::BufferedResponseSchedulerService, perform: true)
    allow(Captain::Conversation::BufferedResponseSchedulerService).to receive(:new).and_return(scheduler)

    reel = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
    expect(Captain::Conversation::BufferedResponseSchedulerService).not_to have_received(:new)

    real_dm = create_instagram_message!(content: 'Здравствуйте, сколько стоит реклама?')
    expect(Captain::Conversation::BufferedResponseSchedulerService).to have_received(:new).once.with(
      conversation: conversation,
      message: real_dm,
      attachment_wait_time: 0.seconds
    )
    expect(scheduler).to have_received(:perform).once
    expect(reel.id).not_to eq(real_dm.id)
  end

  it 'supports per-inbox opt-in without affecting other Instagram inboxes in the same account' do
    other_inbox = create(:channel_instagram, account: account).inbox
    create(:captain_inbox, inbox: other_inbox)
    other_conversation = create(:conversation, account: account, inbox: other_inbox, contact: contact, status: :pending)

    configure_noise_filter(
      { 'inbox_overrides' => { inbox.id.to_s => { 'ignore_empty_reels' => true } } }
    )

    expect do
      create_instagram_message!(content: nil, attachment_file_type: :ig_reel, target_conversation: conversation)
    end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)

    expect do
      create_instagram_message!(content: nil, attachment_file_type: :ig_reel, target_conversation: other_conversation)
    end.to have_enqueued_job(Captain::Conversation::ResponseBuilderJob).with(
      other_conversation,
      hash_including(expected_last_message_id: kind_of(Integer))
    )
  end

  it 'does not schedule Captain for open conversations even with legacy reply_to_open_conversations enabled' do
    configure_noise_filter({ 'ignore_empty_reels' => true })
    captain_inbox.update!(reply_to_open_conversations: true)
    conversation.update!(status: :open)

    expect do
      create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
    end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)
  end
end
