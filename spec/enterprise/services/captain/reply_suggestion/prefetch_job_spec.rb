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

  it 'pins a prefetched draft when thanks follows two outgoing clinic messages ending in a confirmation prompt' do
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Могу записать вас на четверг после обеда')
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Подтвердите запись, пожалуйста')
    reply = create(:message, conversation: conversation, sender: conversation.contact, content: 'Спасибо 👍')
    service = instance_double(Captain::ReplySuggestion::StartService)

    expect(Llm::DecisionChain).to receive(:decide).with(
      hash_including(
        question: hash_including(state: hash_including(last_clinic: 'Подтвердите запись, пожалуйста'))
      )
    ).once.and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(Captain::ReplySuggestion::StartService).to receive(:new).once.and_return(service)
    result = Captain::ReplySuggestion::StartService::Result.new(:accepted, { suggestion_request_id: 'prefetch-two-out' })
    expect(service).to receive(:perform).with(background: true, inbound_message: reply).and_return(result)

    described_class.perform_now(reply.id)
    expect(reply.reload.shadow_training_prefetch_request_id).to eq('prefetch-two-out')
  end

  it 'skips enqueuing PrefetchJob from CaptainListener for pure greetings, emoji, or thanks without clinic prompt' do
    allow(Captain::ReplySuggestion::StickyAgent::ManualReply).to receive(:mark!)
    allow(Captain::ReplySuggestion::DismissalTracker).to receive(:message_created)
    allow(Captain::ShadowTraining::CaptureService).to receive(:call)
    trivial = create(:message, conversation: conversation, sender: conversation.contact, content: 'Спасибо большое 🙏')

    expect(described_class).not_to receive(:set)
    CaptainListener.instance.message_created(Events::Base.new(:message_created, Time.current, message: trivial))
  end

  it 'still enqueues PrefetchJob from CaptainListener when thanks follows a clinic confirmation prompt' do
    allow(Captain::ReplySuggestion::StickyAgent::ManualReply).to receive(:mark!)
    allow(Captain::ReplySuggestion::DismissalTracker).to receive(:message_created)
    allow(Captain::ShadowTraining::CaptureService).to receive(:call)
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Подтвердите запись, пожалуйста')
    reply = create(:message, conversation: conversation, sender: conversation.contact, content: 'Спасибо 👍')
    configured_job = instance_double(ActiveJob::ConfiguredJob)

    expect(described_class).to receive(:set).with(wait: described_class::BURST_DEBOUNCE_SECONDS).and_return(configured_job)
    expect(configured_job).to receive(:perform_later).with(reply.id)
    CaptainListener.instance.message_created(Events::Base.new(:message_created, Time.current, message: reply))
  end

  it 'enqueues prefetch from CaptainListener for greeting with attached image and contextual Документ reply' do
    greeting_with_img = create(:message, conversation: conversation, sender: conversation.contact, content: 'Здравствуйте!')
    greeting_with_img.attachments.create!(account_id: account.id, file_type: :image, external_url: 'https://example.com/photo.jpg')

    create(:message, conversation: conversation, message_type: :outgoing, content: 'Что вам оформить: документ или справку?')
    doc_reply = create(:message, conversation: conversation, sender: conversation.contact, content: 'Документ')

    configured_job = instance_double(ActiveJob::ConfiguredJob)
    expect(described_class).to receive(:set).with(wait: described_class::BURST_DEBOUNCE_SECONDS).twice.and_return(configured_job)
    expect(configured_job).to receive(:perform_later).with(greeting_with_img.id)
    expect(configured_job).to receive(:perform_later).with(doc_reply.id)

    CaptainListener.instance.message_created(Events::Base.new(:message_created, Time.current, message: greeting_with_img))
    CaptainListener.instance.message_created(Events::Base.new(:message_created, Time.current, message: doc_reply))
  end

  it 'skips background prefetch when clinic monthly shadow budget is exceeded' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100, monthly_budget_usd: 1.0 })
    create(:llm_event, account: account, project_case_id: 'shadow_training',
                       event_name: 'llm.chat.complete', created_at: Time.current, estimated_cost: '1.5')

    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    expect(Captain::ReplySuggestion::StartService).not_to receive(:new)
    described_class.perform_now(incoming.id)
  end

  it 'still prefetches an incoming message after a cross-inbox catalog-only MARKETING broadcast arrives' do
    wa_channel = create(
      :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                         message_templates: [{ 'name' => 'promo_prefetch', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )
    InboxMember.find_or_create_by!(user: user, inbox: conversation.inbox)
    InboxMember.find_or_create_by!(user: user, inbox: wa_channel.inbox)
    wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: wa_conv)

    message = incoming
    create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                     content: 'Catalog promo after inbound',
                     additional_attributes: { 'template_params' => { 'name' => 'promo_prefetch', 'language' => 'ru' } })

    service = instance_double(Captain::ReplySuggestion::StartService)
    expect(Captain::ShadowTraining::Decider).to receive(:substantive?).with(message).and_return(true)
    expect(Captain::ReplySuggestion::StartService).to receive(:new).once.and_return(service)
    expect(service).to receive(:perform).with(background: true, inbound_message: message)
                                        .and_return(Captain::ReplySuggestion::StartService::Result.new(:accepted,
                                                                                                       { suggestion_request_id: 'prefetch-mkt' }))

    described_class.perform_now(message.id)
  end

  it 'does not prefetch or register a draft when assignee access to a standalone conversation is revoked' do
    expect(conversation.communication_thread).to be_nil
    message = incoming
    InboxMember.where(user: user, inbox: conversation.inbox).delete_all

    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    expect(Captain::ReplySuggestion::StartService).not_to receive(:new)

    described_class.perform_now(message.id)
    expect(message.reload.shadow_training_prefetch_request_id).to be_nil
  end
end
