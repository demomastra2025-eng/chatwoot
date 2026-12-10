require 'rails_helper'

describe MessageTemplates::HookExecutionService do
  context 'when there is no incoming message in conversation' do
    it 'will not call any hooks' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact)
      # ensure greeting hook is enabled
      conversation.inbox.update(greeting_enabled: true, enable_email_collect: true)

      email_collect_service = double

      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(email_collect_service)
      allow(email_collect_service).to receive(:perform).and_return(true)
      allow(MessageTemplates::Template::Greeting).to receive(:new)

      # described class gets called in message after commit
      create(:message, conversation: conversation, account: conversation.account, message_type: 'activity', content: 'Conversation marked resolved!!')

      expect(MessageTemplates::Template::Greeting).not_to have_received(:new)
      expect(MessageTemplates::Template::EmailCollect).not_to have_received(:new)
    end
  end

  context 'when Greeting Message' do
    it 'doesnot calls ::MessageTemplates::Template::Greeting if greeting_message is empty' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact)
      # ensure greeting hook is enabled
      conversation.inbox.update(greeting_enabled: true, enable_email_collect: true)

      email_collect_service = double

      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(email_collect_service)
      allow(email_collect_service).to receive(:perform).and_return(true)
      allow(MessageTemplates::Template::Greeting).to receive(:new)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::Greeting).not_to have_received(:new)
      expect(MessageTemplates::Template::EmailCollect).to have_received(:new).with(conversation: message.conversation)
      expect(email_collect_service).to have_received(:perform)
    end

    it 'will not call ::MessageTemplates::Template::Greeting if its a tweet conversation' do
      twitter_channel = create(:channel_twitter_profile)
      twitter_inbox = create(:inbox, channel: twitter_channel)
      # ensure greeting hook is enabled and greeting_message is present
      twitter_inbox.account.update!(workspace_greeting: { enabled: true, message: 'Hi, this is a greeting message', excluded_inbox_ids: [] })

      conversation = create(:conversation, inbox: twitter_inbox, additional_attributes: { type: 'tweet' })
      greeting_service = double
      allow(MessageTemplates::Template::Greeting).to receive(:new).and_return(greeting_service)
      allow(greeting_service).to receive(:perform).and_return(true)

      message = create(:message, conversation: conversation, account: conversation.account)
      expect(MessageTemplates::Template::Greeting).not_to have_received(:new).with(conversation: message.conversation)
    end
  end

  context 'when it is a first message from web widget' do
    it 'calls ::MessageTemplates::Template::EmailCollect' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact)

      # ensure greeting hook is enabled and greeting_message is present
      conversation.inbox.update!(enable_email_collect: true)
      conversation.inbox.account.update!(workspace_greeting: { enabled: true, message: 'Hi, this is a greeting message', excluded_inbox_ids: [] })

      email_collect_service = double
      greeting_service = double
      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(email_collect_service)
      allow(email_collect_service).to receive(:perform).and_return(true)
      allow(MessageTemplates::Template::Greeting).to receive(:new).and_return(greeting_service)
      allow(greeting_service).to receive(:perform).and_return(true)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::Greeting).to have_received(:new).with(conversation: message.conversation)
      expect(greeting_service).to have_received(:perform)
      expect(MessageTemplates::Template::EmailCollect).to have_received(:new).with(conversation: message.conversation)
      expect(email_collect_service).to have_received(:perform)
    end

    it 'doesnot calls ::MessageTemplates::Template::EmailCollect on campaign conversations' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact, campaign: create(:campaign))

      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(true)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::EmailCollect).not_to have_received(:new).with(conversation: message.conversation)
    end

    it 'doesnot calls ::MessageTemplates::Template::EmailCollect when enable_email_collect form is disabled' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact)

      conversation.inbox.update(enable_email_collect: false)
      # ensure prechat form is enabled
      conversation.inbox.channel.update(pre_chat_form_enabled: true)
      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(true)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::EmailCollect).not_to have_received(:new).with(conversation: message.conversation)
    end
  end

  context 'when conversation has a campaign' do
    let(:campaign) { create(:campaign) }

    it 'does not call ::MessageTemplates::Template::Greeting on campaign conversations' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact, campaign: campaign)
      conversation.inbox.update!(enable_email_collect: false)
      conversation.inbox.account.update!(workspace_greeting: { enabled: true, message: 'Hi, this is a greeting message', excluded_inbox_ids: [] })

      greeting_service = double
      allow(MessageTemplates::Template::Greeting).to receive(:new).and_return(greeting_service)
      allow(greeting_service).to receive(:perform).and_return(true)

      create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::Greeting).not_to have_received(:new)
    end

    it 'does not call ::MessageTemplates::Template::OutOfOffice on campaign conversations' do
      contact = create(:contact)
      conversation = create(:conversation, contact: contact, campaign: campaign)

      conversation.inbox.account.update!(workspace_out_of_office: { enabled: true, message: 'We are out of office' })
      conversation.inbox.working_hours.today.update!(closed_all_day: true)
      conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
        d.merge('closed_all_day' => true, 'open_all_day' => false)
      end)

      out_of_office_service = double
      allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
      allow(out_of_office_service).to receive(:perform).and_return(true)

      create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::OutOfOffice).not_to have_received(:new)
    end
  end

  context 'when message is an auto reply email' do
    it 'does not call any template hooks' do
      contact = create(:contact)
      conversation = create(:conversation, contact: contact)
      conversation.inbox.update!(enable_email_collect: true)
      conversation.inbox.account.update!(workspace_greeting: { enabled: true, message: 'Hi, this is a greeting message', excluded_inbox_ids: [] })

      message = create(:message, conversation: conversation, account: conversation.account, content_type: :incoming_email)
      message.content_attributes = { email: { auto_reply: true } }
      message.save!

      greeting_service = double
      email_collect_service = double
      out_of_office_service = double

      allow(MessageTemplates::Template::Greeting).to receive(:new).and_return(greeting_service)
      allow(greeting_service).to receive(:perform).and_return(true)
      allow(MessageTemplates::Template::EmailCollect).to receive(:new).and_return(email_collect_service)
      allow(email_collect_service).to receive(:perform).and_return(true)
      allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
      allow(out_of_office_service).to receive(:perform).and_return(true)

      described_class.new(message: message).perform

      expect(MessageTemplates::Template::Greeting).not_to have_received(:new)
      expect(MessageTemplates::Template::EmailCollect).not_to have_received(:new)
      expect(MessageTemplates::Template::OutOfOffice).not_to have_received(:new)
    end
  end

  context 'when it is after working hours' do
    it 'calls ::MessageTemplates::Template::OutOfOffice' do
      contact = create(:contact)
      conversation = create(:conversation, contact: contact)

      conversation.inbox.account.update!(workspace_out_of_office: { enabled: true, message: 'We are out of office' })
      conversation.inbox.working_hours.today.update!(closed_all_day: true)
      conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
        d.merge('closed_all_day' => true, 'open_all_day' => false)
      end)

      out_of_office_service = double

      allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
      allow(out_of_office_service).to receive(:perform).and_return(true)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account)

      expect(MessageTemplates::Template::OutOfOffice).to have_received(:new).with(conversation: message.conversation)
      expect(out_of_office_service).to have_received(:perform)
    end

    context 'with recent outgoing messages' do
      it 'does not call ::MessageTemplates::Template::OutOfOffice when there are recent outgoing messages' do
        contact = create(:contact)
        conversation = create(:conversation, contact: contact)

        conversation.inbox.account.update!(workspace_out_of_office: { enabled: true, message: 'We are out of office' })
        conversation.inbox.working_hours.today.update!(closed_all_day: true)
        conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
          d.merge('closed_all_day' => true, 'open_all_day' => false)
        end)
        conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
          d.merge('closed_all_day' => true, 'open_all_day' => false)
        end)

        create(:message, conversation: conversation, account: conversation.account, message_type: :outgoing, created_at: 2.minutes.ago)

        out_of_office_service = double
        allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
        allow(out_of_office_service).to receive(:perform).and_return(true)

        create(:message, conversation: conversation, account: conversation.account)

        expect(MessageTemplates::Template::OutOfOffice).not_to have_received(:new)
        expect(out_of_office_service).not_to have_received(:perform)
      end

      it 'ignores private note and calls ::MessageTemplates::Template::OutOfOffice' do
        contact = create(:contact)
        conversation = create(:conversation, contact: contact)

        conversation.inbox.account.update!(workspace_out_of_office: { enabled: true, message: 'We are out of office' })
        conversation.inbox.working_hours.today.update!(closed_all_day: true)
        conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
          d.merge('closed_all_day' => true, 'open_all_day' => false)
        end)
        conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
          d.merge('closed_all_day' => true, 'open_all_day' => false)
        end)

        create(:message, conversation: conversation, account: conversation.account, private: true, message_type: :outgoing, created_at: 2.minutes.ago)

        out_of_office_service = double
        allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
        allow(out_of_office_service).to receive(:perform).and_return(true)

        create(:message, conversation: conversation, account: conversation.account)

        expect(MessageTemplates::Template::OutOfOffice).to have_received(:new).with(conversation: conversation)
        expect(out_of_office_service).to have_received(:perform)
      end
    end

    it 'will not calls ::MessageTemplates::Template::OutOfOffice when outgoing message' do
      contact = create(:contact)
      conversation = create(:conversation, contact: contact)

      conversation.inbox.account.update!(workspace_out_of_office: { enabled: true, message: 'We are out of office' })
      conversation.inbox.working_hours.today.update!(closed_all_day: true)
      conversation.account.update!(workspace_timezone: conversation.inbox.timezone, workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |d|
        d.merge('closed_all_day' => true, 'open_all_day' => false)
      end)

      out_of_office_service = double

      allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
      allow(out_of_office_service).to receive(:perform).and_return(true)

      # described class gets called in message after commit
      message = create(:message, conversation: conversation, account: conversation.account, message_type: 'outgoing')

      expect(MessageTemplates::Template::OutOfOffice).not_to have_received(:new).with(conversation: message.conversation)
      expect(out_of_office_service).not_to have_received(:perform)
    end

    it 'will not call ::MessageTemplates::Template::OutOfOffice if its a tweet conversation' do
      twitter_channel = create(:channel_twitter_profile)
      twitter_inbox = create(:inbox, channel: twitter_channel)
      twitter_inbox.update(working_hours_enabled: true, out_of_office_message: 'We are out of office')

      conversation = create(:conversation, inbox: twitter_inbox, additional_attributes: { type: 'tweet' })

      out_of_office_service = double

      allow(MessageTemplates::Template::OutOfOffice).to receive(:new).and_return(out_of_office_service)
      allow(out_of_office_service).to receive(:perform).and_return(false)

      message = create(:message, conversation: conversation, account: conversation.account)
      expect(MessageTemplates::Template::OutOfOffice).not_to have_received(:new).with(conversation: message.conversation)
      expect(out_of_office_service).not_to receive(:perform)
    end
  end

  context 'when company workspace breaks are configured' do
    let(:zone) { Time.find_zone('Asia/Almaty') }

    def configure_schedule(account, out_of_office:, days_off: [])
      account.update!(
        workspace_timezone: 'Asia/Almaty',
        workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE,
        workspace_breaks: [{ 'title' => 'Lunch', 'start_time' => '13:00', 'end_time' => '14:00', 'days' => [1, 2, 3, 4, 5] }],
        workspace_days_off: days_off,
        workspace_out_of_office: out_of_office
      )
    end

    it 'sends break reply once during break and still sends evening reply after hours on the same day' do
      contact = create(:contact, email: 'patient@example.com')
      conversation = create(:conversation, contact: contact)
      configure_schedule(
        conversation.account,
        out_of_office: {
          enabled: true,
          message: 'Closed until tomorrow',
          break_enabled: true,
          break_message: 'We are on lunch break'
        }
      )

      travel_to(zone.local(2026, 4, 13, 13, 15, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Hi at lunch')
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Still here?')
      end

      break_templates = conversation.messages.template.order(:id)
      expect(break_templates.map(&:content)).to eq(['We are on lunch break'])
      expect(break_templates.first.additional_attributes['template_kind']).to eq('break')

      travel_to(zone.local(2026, 4, 13, 21, 0, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Hi at night')
      end

      all_templates = conversation.messages.template.order(:id)
      expect(all_templates.map(&:content)).to eq(['We are on lunch break', 'Closed until tomorrow'])
      expect(all_templates.last.additional_attributes['template_kind']).to eq('out_of_office')
    end

    it 'does not send evening reply during a break when break auto-reply is disabled' do
      contact = create(:contact, email: 'patient@example.com')
      conversation = create(:conversation, contact: contact)
      configure_schedule(
        conversation.account,
        out_of_office: {
          enabled: true,
          message: 'Closed until tomorrow',
          break_enabled: false,
          break_message: ''
        }
      )

      travel_to(zone.local(2026, 4, 13, 13, 20, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Hi at lunch')
      end

      expect(conversation.messages.template).to be_empty
    end

    it 'sends evening out-of-office reply instead of break reply on a configured day off' do
      contact = create(:contact, email: 'patient@example.com')
      conversation = create(:conversation, contact: contact)
      configure_schedule(
        conversation.account,
        out_of_office: {
          enabled: true,
          message: 'Closed for holiday',
          break_enabled: true,
          break_message: 'Lunch break'
        },
        days_off: [{ 'date' => '2026-04-13', 'title' => 'Holiday', 'recurring_yearly' => false }]
      )

      travel_to(zone.local(2026, 4, 13, 13, 20, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Hi on holiday')
      end

      templates = conversation.messages.template
      expect(templates.map(&:content)).to eq(['Closed for holiday'])
      expect(templates.first.additional_attributes['template_kind']).to eq('out_of_office')
    end

    it 'still sends evening out-of-office reply even after greeting and email collect were sent earlier the same day' do
      contact = create(:contact, email: nil)
      conversation = create(:conversation, contact: contact)
      conversation.account.update!(
        workspace_greeting: { enabled: true, message: 'Welcome to clinic', excluded_inbox_ids: [] }
      )
      configure_schedule(
        conversation.account,
        out_of_office: {
          enabled: true,
          message: 'Closed until tomorrow',
          break_enabled: false,
          break_message: ''
        }
      )

      travel_to(zone.local(2026, 4, 13, 10, 0, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Hello')
      end

      travel_to(zone.local(2026, 4, 13, 21, 0, 0)) do
        create(:message, conversation: conversation, account: conversation.account, message_type: :incoming, content: 'Are you open?')
      end

      ooo_templates = conversation.messages.template.select { |m| m.additional_attributes['template_kind'] == 'out_of_office' }
      expect(ooo_templates.map(&:content)).to eq(['Closed until tomorrow'])
    end

    it 'reuses the exact template chosen during dedupe even if the schedule boundary changes before send' do
      contact = create(:contact, email: 'patient@example.com')
      conversation = create(:conversation, contact: contact)
      inbox = conversation.inbox
      create(
        :message,
        conversation: conversation,
        account: conversation.account,
        inbox: inbox,
        message_type: :template,
        content: 'We are on lunch break',
        additional_attributes: { 'template_kind' => 'break' }
      )

      incoming = create(:message, conversation: conversation, account: conversation.account, inbox: inbox, message_type: :incoming, content: 'Hi')

      calls = 0
      allow(incoming.inbox).to receive(:active_out_of_office_template) do
        calls += 1
        if calls == 1
          { kind: 'out_of_office', message: 'Closed until tomorrow' }
        else
          { kind: 'break', message: 'We are on lunch break' }
        end
      end

      described_class.new(message: incoming).perform

      expect(calls).to eq(1)
      sent = conversation.messages.template.order(:id)
      expect(sent.map(&:content)).to eq(['We are on lunch break', 'Closed until tomorrow'])
      expect(sent.last.additional_attributes['template_kind']).to eq('out_of_office')
    end
  end
end
