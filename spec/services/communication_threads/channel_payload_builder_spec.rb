require 'rails_helper'

RSpec.describe CommunicationThreads::ChannelPayloadBuilder do
  it 'does not expose anonymous voice source tokens in channel identities' do
    inbox = create(:channel_voice, :sipuni).inbox
    ci = create(:contact_inbox, inbox: inbox, source_id: 'voice-anonymous:synthetic')
    builder = described_class.new(inbox: inbox, contact_inbox: ci)
    expect(builder.send(:channel_identity_payload)[:source_id]).to be_nil
    ci.update!(source_id: '+77011234567')
    expect(builder.send(:channel_identity_payload)[:source_id]).to eq('+77011234567')
  end
end
