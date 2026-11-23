require 'rails_helper'

RSpec.describe Channels::WhatsappWeb::CallCleanupJob do
  it 'runs CallCleanupService for a targeted conversation and call_id when arguments are given' do
    service = instance_double(
      WhatsappWeb::CallCleanupService,
      perform: { conversations_transitioned: 1, messages_transitioned: 1,
                 conversation_transitions_by_reason: { 'ringing_timeout' => 1 },
                 message_transitions_by_reason: { 'ringing_timeout' => 1 } }
    )
    expect(WhatsappWeb::CallCleanupService).to receive(:new).with(
      apply: true, conversation_ids: [42], call_id: 'call-42'
    ).and_return(service)

    described_class.perform_now(42, 'call-42')
  end

  it 'runs a global sweep when invoked without arguments from cron' do
    service = instance_double(
      WhatsappWeb::CallCleanupService,
      perform: { conversations_transitioned: 0, messages_transitioned: 0,
                 conversation_transitions_by_reason: {}, message_transitions_by_reason: {} }
    )
    expect(WhatsappWeb::CallCleanupService).to receive(:new).with(
      apply: true, conversation_ids: nil, call_id: nil
    ).and_return(service)

    described_class.perform_now
  end
end
