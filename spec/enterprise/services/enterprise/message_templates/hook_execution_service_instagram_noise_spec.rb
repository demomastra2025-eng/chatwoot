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

  describe 'buffer and run fence resilience when skipped noise arrives after a real DM', :captain_live_rollout do
    let(:buffer_state_key) { format(Redis::Alfred::CAPTAIN_MESSAGE_BUFFER_STATE, conversation_id: conversation.id) }

    after do
      Redis::Alfred.delete(buffer_state_key)
    end

    def read_buffer_state
      JSON.parse(Redis::Alfred.get(buffer_state_key).to_s)
    end

    def build_fence_state(last_message_id:, buffer_token: nil)
      {
        account_id: account.id,
        assistant_id: assistant.id,
        conversation: { id: conversation.id },
        captain_response_fence: {
          control_generation: conversation.reload.captain_control_generation,
          status_transition_id: conversation.status_transitions.maximum(:id).to_i,
          last_message_id: last_message_id,
          buffer_token: buffer_token
        }
      }
    end

    def buffer_state_valid_for?(expected_last_message_id:, buffer_token: nil)
      job = Captain::Conversation::ResponseBuilderJob.new
      job.send(:initialize_response_context, conversation.reload, buffer_token, expected_last_message_id, nil)
      job.send(:current_buffer_state_valid?)
    end

    it 'does not drop a real DM when skipped Instagram noise arrives during the 15s collapse window' do
      configure_noise_filter({ 'ignore_empty_reels' => true, 'ignore_emoji_story_replies' => true }, collapse_window: 15)

      real_dm = create_instagram_message!(content: 'Здравствуйте, сколько стоит реклама?')
      buffer_state = read_buffer_state
      expect(buffer_state).to include('last_message_id' => real_dm.id, 'token' => be_present)

      reel_noise = nil
      emoji_noise = nil
      expect do
        reel_noise = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
        emoji_noise = create_instagram_message!(
          content: '😡😡😡',
          content_attributes: { image_type: 'ig_story_reply', story_id: '18190000001' },
          attachment_file_type: :ig_story
        )
      end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)

      markers = [real_dm, reel_noise, emoji_noise].map { |msg| msg.reload.additional_attributes['captain_noise_filtered'] }
      expect(markers).to eq([nil, 'empty_reel', 'emoji_story_reply'])
      expect(read_buffer_state['last_message_id']).to eq(real_dm.id)

      fence = Captain::Conversation::RunFenceService.new(
        assistant: assistant,
        state: build_fence_state(last_message_id: real_dm.id, buffer_token: buffer_state['token'])
      )
      expect { fence.ensure_current! }.not_to raise_error
      expect(buffer_state_valid_for?(expected_last_message_id: real_dm.id, buffer_token: buffer_state['token'])).to be(true)
      expect(buffer_state_valid_for?(expected_last_message_id: real_dm.id)).to be(true)
    end

    it 'advances the fence to a second real DM that arrives after skipped noise' do
      configure_noise_filter({ 'ignore_empty_reels' => true }, collapse_window: 15)

      first_dm = create_instagram_message!(content: 'Первый реальный вопрос')
      first_state = read_buffer_state
      noise = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
      second_dm = create_instagram_message!(content: 'Уточнение по первому вопросу')
      second_state = read_buffer_state

      expect(noise.reload.additional_attributes['captain_noise_filtered']).to eq('empty_reel')
      expect(second_dm.reload.additional_attributes['captain_noise_filtered']).to be_nil
      expect(second_state['last_message_id']).to eq(second_dm.id)

      stale_fence = Captain::Conversation::RunFenceService.new(
        assistant: assistant,
        state: build_fence_state(last_message_id: first_dm.id, buffer_token: nil)
      )
      expect { stale_fence.ensure_current! }
        .to raise_error(Captain::Conversation::ControlGenerationStaleError, /last_message_changed/)
      expect(buffer_state_valid_for?(expected_last_message_id: first_dm.id, buffer_token: first_state['token'])).to be(false)

      current_fence = Captain::Conversation::RunFenceService.new(
        assistant: assistant,
        state: build_fence_state(last_message_id: second_dm.id, buffer_token: second_state['token'])
      )
      expect { current_fence.ensure_current! }.not_to raise_error
      expect(buffer_state_valid_for?(expected_last_message_id: second_dm.id, buffer_token: second_state['token'])).to be(true)
    end

    it 'preserves baseline fence behavior and never sets captain_noise_filtered when filter is off' do
      Captain::AccountSettings.new(account).update!('conversation' => { 'message_collapse_window_seconds' => 15 })

      first_dm = create_instagram_message!(content: 'Реальный вопрос')
      reel = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)

      expect(reel.reload.additional_attributes['captain_noise_filtered']).to be_nil
      latest_id = Captain::Conversation::ControlService.incoming_messages_scope(conversation)
                                                       .reorder(created_at: :desc, id: :desc).pick(:id)
      expect(latest_id).to eq(reel.id)
      expect(read_buffer_state['last_message_id']).to eq(reel.id)
      expect(first_dm.id).not_to eq(reel.id)
    end
  end

  describe 'outside-schedule and quota-exhausted noise filtering' do
    def configure_outside_working_hours
      closed_schedule = (0..6).map { |day| { 'day_of_week' => day, 'open_all_day' => false, 'closed_all_day' => true } }
      account.update!(
        workspace_working_hours: closed_schedule,
        workspace_greeting: { 'enabled' => true, 'message' => 'Welcome!', 'excluded_inbox_ids' => [] },
        workspace_out_of_office: { 'enabled' => true, 'message' => 'Closed now' }
      )
      Captain::AccountSettings.new(account).update!('routing' => { 'auto_reply_mode' => 'working_hours' })
      inbox.update!(
        greeting_enabled: true, greeting_message: 'Welcome!',
        working_hours_enabled: true, out_of_office_message: 'Closed now', enable_email_collect: true
      )
      inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
        closed_all_day: true, open_all_day: false
      )
    end

    def configure_quota_exhausted
      account.update!(
        limits: { 'captain_responses' => 100 },
        custom_attributes: account.custom_attributes.merge('captain_responses_usage' => 100)
      )
    end

    it 'skips Instagram noise cleanly outside working hours without opening conversation, handoff notes, or fallback templates' do
      configure_outside_working_hours
      configure_noise_filter({ 'ignore_empty_reels' => true })

      expect(inbox.reload.captain_auto_reply_allowed?).to be(false)

      noise = nil
      expect do
        noise = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)
      end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)

      expect(noise.reload.additional_attributes['captain_noise_filtered']).to eq('empty_reel')
      expect(conversation.reload.status).to eq('pending')
      expect(conversation.messages.outgoing.count).to eq(0)
      expect(conversation.messages.template.count).to eq(0)
    end

    it 'still opens the conversation for humans outside working hours when filter is off' do
      configure_outside_working_hours

      noise = create_instagram_message!(content: nil, attachment_file_type: :ig_reel)

      expect(noise.reload.additional_attributes['captain_noise_filtered']).to be_nil
      expect(conversation.reload.status).to eq('open')
      expect(conversation.messages.outgoing.where(private: true).pluck(:content))
        .to eq(['Automatic reply is unavailable outside the agent schedule.'])
    end

    it 'skips Instagram noise cleanly when Captain quota is exhausted without opening conversation or handoff notes' do
      configure_quota_exhausted
      configure_noise_filter({ 'ignore_emoji_story_replies' => true })

      expect(inbox.reload.captain_auto_reply_allowed?).to be(true)
      expect(inbox.captain_active?).to be(false)

      noise = nil
      expect do
        noise = create_instagram_message!(
          content: '🔥🔥',
          content_attributes: { image_type: 'ig_story_reply', story_id: '18190000009' },
          attachment_file_type: :ig_story
        )
      end.not_to have_enqueued_job(Captain::Conversation::ResponseBuilderJob)

      expect(noise.reload.additional_attributes['captain_noise_filtered']).to eq('emoji_story_reply')
      expect(conversation.reload.status).to eq('pending')
      expect(conversation.messages.outgoing.count).to eq(0)
      expect(conversation.messages.template.count).to eq(0)
    end

    it 'still opens the conversation for humans when Captain quota is exhausted and filter is off' do
      configure_quota_exhausted

      noise = create_instagram_message!(
        content: '🔥🔥',
        content_attributes: { image_type: 'ig_story_reply', story_id: '18190000009' },
        attachment_file_type: :ig_story
      )

      expect(noise.reload.additional_attributes['captain_noise_filtered']).to be_nil
      expect(conversation.reload.status).to eq('open')
      expect(conversation.messages.outgoing.where(private: true).pluck(:content))
        .to eq(['Automatic reply is unavailable because the agent quota is exhausted.'])
    end
  end
end
