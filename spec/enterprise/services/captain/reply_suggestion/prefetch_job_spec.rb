require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::PrefetchJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account, assignee: user) }
  let(:incoming) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена услуги?') }

  it 'starts the existing generator silently once for a substantive incoming message' do
    service = instance_double(Captain::ReplySuggestion::StartService)
    expect(Captain::ShadowTraining::Decider).to receive(:substantive?).once.and_return(true)
    expect(Captain::ReplySuggestion::StartService).to receive(:new).once.and_return(service)
    expect(service).to receive(:perform).with(background: true, inbound_message: incoming)
                                        .and_return(Captain::ReplySuggestion::StartService::Result.new(:accepted,
                                                                                                       { suggestion_request_id: 'prefetch-test' }))
    2.times { described_class.perform_now(incoming.id) }
  end

  it 'does not precompute after an operator has already replied' do
    message = incoming
    create(:message, conversation: conversation, sender: user, message_type: :outgoing)
    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    described_class.perform_now(message.id)
  end

  it 'does not precompute for an auto-answering channel' do
    message = incoming
    allow(Message).to receive(:find_by).with(id: message.id).and_return(message)
    allow(message.conversation.inbox).to receive(:captain_auto_reply_allowed?).and_return(true)
    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    described_class.perform_now(incoming.id)
  end

  it 'collapses patient message bursts without calling Decider on superseded earlier messages' do
    first = incoming
    create(:message, conversation: conversation, sender: conversation.contact, content: 'И сколько стоит УЗИ?')
    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    described_class.perform_now(first.id)
  end

  it 'schedules prefetch with a burst debounce delay from CaptainListener' do
    allow(Captain::ReplySuggestion::StickyAgent::ManualReply).to receive(:mark!)
    allow(Captain::ReplySuggestion::DismissalTracker).to receive(:message_created)
    allow(Captain::ShadowTraining::CaptureService).to receive(:call)
    configured_job = instance_double(ActiveJob::ConfiguredJob)
    expect(described_class).to receive(:set).with(wait: described_class::BURST_DEBOUNCE_SECONDS).and_return(configured_job)
    expect(configured_job).to receive(:perform_later).with(incoming.id)

    event = Events::Base.new(:message_created, Time.current, message: incoming)
    CaptainListener.instance.message_created(event)
  end

  it 'does not pin a reused request belonging to an earlier message and schedules one bounded retry' do
    older = create(:message, conversation: conversation, sender: conversation.contact, content: 'Здравствуйте')
    newer = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит приём?')
    service = instance_double(Captain::ReplySuggestion::StartService)
    allow(Captain::ShadowTraining::Decider).to receive(:substantive?).with(newer).and_return(true)
    allow(Captain::ReplySuggestion::StartService).to receive(:new).and_return(service)
    allow(service).to receive(:perform).and_return(
      Captain::ReplySuggestion::StartService::Result.new(:accepted, { suggestion_request_id: 'older-req', reused: true })
    )
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('older-req')
                                                                        .and_return('id' => 'older-req', 'based_on_message_id' => older.id)

    configured_job = instance_double(ActiveJob::ConfiguredJob)
    expect(described_class).to receive(:set).with(wait: described_class::REUSED_RETRY_DELAY).and_return(configured_job)
    expect(configured_job).to receive(:perform_later).with(newer.id, retry_count: 1)

    described_class.perform_now(newer.id)
    expect(newer.reload.shadow_training_prefetch_request_id).to be_nil

    expect(described_class).not_to receive(:set)
    described_class.perform_now(newer.id, retry_count: described_class::MAX_REUSED_RETRIES)
    expect(newer.reload.shadow_training_prefetch_request_id).to be_nil
  end
end
