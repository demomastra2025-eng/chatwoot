require 'rails_helper'

RSpec.describe Telephony::Autodialer::Eligibility do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:contact) { create(:contact, account: account, phone_number: '+12025550101') }
  let(:whatsapp) { create(:channel_whatsapp, account: account, validate_provider_config: false, sync_templates: false) }
  let(:conversation) { create(:conversation, account: account, inbox: whatsapp.inbox, contact: contact) }
  let(:appointment) do
    create(:scheduling_appointment, account: account, contact: contact, conversation: conversation,
                                    starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now, owner: administrator)
  end
  let(:setting) { create(:telephony_autodialer_setting, account: account, enabled: true, allowlisted_numbers: [contact.phone_number]) }
  let(:reminder) { create(:reminder, account: account, remindable: appointment, conversation: conversation, status: 'completed') }
  let(:sent_message) do
    create(:message, conversation: conversation, account: account, inbox: conversation.inbox,
                     message_type: 'outgoing', source_id: 'synthetic-wa-eligibility')
  end

  before do
    account.enable_features!('channel_voice', 'crm_tasks')
    reminder.mark_delivery_materialized!(sent_message.id)
  end

  def create_inbound_with_raw_content_attributes(raw_json)
    message = create(:message, conversation: conversation, account: account, inbox: conversation.inbox,
                               message_type: 'incoming', sender: contact)
    quoted = Message.connection.quote(raw_json)
    Message.connection.exec_update("UPDATE messages SET content_attributes = #{quoted}::json WHERE id = #{message.id}")
    message
  end

  describe '#reason and #decision_blocked? for WhatsApp replies' do
    it 'matches in_reply_to inside a double-encoded JSON string with an out-of-range numeric field' do
      inner_json = %({"in_reply_to":#{sent_message.id},"unrelated_huge_number":1e1000000})
      create_inbound_with_raw_content_attributes(inner_json.to_json)

      eligibility = described_class.new(appointment)
      expect(eligibility.reason(setting)).to eq('whatsapp_decided')
      expect(eligibility.decision_blocked?).to be(true)
    end

    it 'ignores a non-matching in_reply_to inside a double-encoded JSON string with an out-of-range numeric field' do
      inner_json = %({"in_reply_to":#{sent_message.id + 999},"unrelated_huge_number":1e1000000})
      create_inbound_with_raw_content_attributes(inner_json.to_json)

      eligibility = described_class.new(appointment)
      expect(eligibility.reason(setting)).to be_nil
      expect(eligibility.decision_blocked?).to be(false)
    end

    it 'handles single-encoded JSON objects with an out-of-range numeric field without error' do
      create_inbound_with_raw_content_attributes(%({"in_reply_to":"#{sent_message.id}","unrelated_huge_number":1e1000000}))

      eligibility = described_class.new(appointment)
      expect(eligibility.reason(setting)).to eq('whatsapp_decided')
      expect(eligibility.decision_blocked?).to be(true)
    end

    it 'ignores malformed and non-object JSON strings in content_attributes' do
      create_inbound_with_raw_content_attributes('{broken'.to_json)
      create_inbound_with_raw_content_attributes('[1,2,3]'.to_json)

      eligibility = described_class.new(appointment)
      expect(eligibility.reason(setting)).to be_nil
      expect(eligibility.decision_blocked?).to be(false)
    end
  end
end
