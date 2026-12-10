require 'rails_helper'

describe MessageTemplates::Template::OutOfOffice do
  context 'when this hook is called' do
    let(:conversation) { create(:conversation) }

    before do
      conversation.inbox.account.update!(workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE.map do |day|
        day.merge('closed_all_day' => true)
      end,
                                         workspace_out_of_office: { enabled: true, message: 'We are unavailable' })
    end

    it 'creates the out of office messages' do
      described_class.new(conversation: conversation).perform
      expect(conversation.messages.template.count).to eq(1)
      expect(conversation.messages.template.first.content).to eq(conversation.inbox.workspace_out_of_office_message)
    end

    it 'creates the out of office messages with template variable' do
      conversation.inbox.account.update!(workspace_out_of_office: { enabled: true,
                                                                    message: 'Hey, {{contact.name}} we are unavailable at the moment.' })
      described_class.new(conversation: conversation).perform
      expect(conversation.messages.count).to eq(1)
      expect(conversation.messages.last.content).to eq("Hey, #{conversation.contact.name} we are unavailable at the moment.")
    end

    it 'creates the out of office messages with more than one variable strings' do
      conversation.inbox.account.update!(workspace_out_of_office: {
                                           enabled: true,
                                           message: 'Hey, {{contact.name}} we are unavailable at the moment. - from {{account.name}}'
                                         })
      described_class.new(conversation: conversation).perform
      expect(conversation.messages.count).to eq(1)
      expect(conversation.messages.last.content).to eq(
        "Hey, #{conversation.contact.name} we are unavailable at the moment. - from #{conversation.account.name}"
      )
      expect(conversation.messages.last.additional_attributes['template_kind']).to eq('out_of_office')
    end

    it 'sends break_message during an active break and never falls back to evening offline text' do
      zone = Time.find_zone('Asia/Almaty')
      conversation.inbox.account.update!(
        workspace_timezone: 'Asia/Almaty',
        workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE,
        workspace_breaks: [{ 'title' => 'Lunch', 'start_time' => '13:00', 'end_time' => '14:00', 'days' => [1, 2, 3, 4, 5] }],
        workspace_out_of_office: {
          enabled: true,
          message: 'Closed until tomorrow',
          break_enabled: false,
          break_message: ''
        }
      )

      travel_to(zone.local(2026, 4, 13, 13, 30, 0)) do
        described_class.new(conversation: conversation).perform
        expect(conversation.messages.template).to be_empty

        conversation.inbox.account.update!(
          workspace_out_of_office: {
            enabled: true,
            message: 'Closed until tomorrow',
            break_enabled: true,
            break_message: 'Lunch break for {{contact.name}}'
          }
        )
        described_class.new(conversation: conversation).perform
        expect(conversation.messages.template.count).to eq(1)
        expect(conversation.messages.template.last.content).to eq("Lunch break for #{conversation.contact.name}")
        expect(conversation.messages.template.last.additional_attributes['template_kind']).to eq('break')
      end
    end
  end
end
