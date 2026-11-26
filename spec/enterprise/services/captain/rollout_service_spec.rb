require 'rails_helper'

RSpec.describe Captain::RolloutService do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:service) { described_class.new(assistant) }
  let(:conversation) { create(:conversation, account: account) }

  def evidence(count, kind: 'equivalent')
    count.times do |i|
      Captain::RolloutEvidence.create!(account_id: account.id, assistant_id: assistant.id,
                                       conversation_id: conversation.id + i, source_key: "#{kind}:#{i}", kind: kind)
    end
  end

  it 'includes discrepancies in errors while keeping critical separate' do
    %w[error discrepancy critical].each do |kind|
      service.record!(conversation: conversation, kind: kind, source_key: kind)
    end
    expect(service.summary[:counters]).to include('error' => 2, 'discrepancy' => 1, 'critical' => 1)
  end

  it 'starts in quiet mode and does not confuse missing data with readiness' do
    expect(service.summary).to include(percentage: 0, evaluated: 0, accuracy: 0, can_advance: false)
  end

  it 'requires 50 distinct conversations, not 50 messages' do
    50.times { |i| service.record!(conversation: conversation, kind: 'exemplar', source_key: "message:#{i}") }
    expect(service.summary).to include(evaluated: 1, can_advance: false)
  end

  it 'unlocks only the first step at 85 percent on at least 50 conversations' do
    evidence(50)
    expect(service.advance!).to include(percentage: 10, accuracy: 100)
    expect { service.advance! }.to raise_error(described_class::NotReady)
  end

  it 'does not round an accuracy below 85 into an eligible score' do
    evidence(49)
    evidence(9, kind: 'error')
    expect(service.summary[:can_advance]).to be false
  end

  it 'does not count a bad conversation as clean even with many positive reviews' do
    evidence(50)
    service.record!(conversation: conversation, kind: 'critical', source_key: 'critical:1')
    expect(service.summary).to include(open_critical: 1, can_advance: false)
  end

  it 'deduplicates retries' do
    2.times { service.record!(conversation: conversation, kind: 'critical', source_key: 'same') }
    expect(Captain::RolloutEvidence.count).to eq(1)
    expect(service.summary[:pause]).to eq({})
  end

  it 'automatically pauses after two critical conversations within an hour' do
    Captain::Rollout.for(assistant).update!(percentage: 30)
    other = create(:conversation, account: account)
    service.record!(conversation: conversation, kind: 'critical', source_key: 'first')
    service.record!(conversation: other, kind: 'critical', source_key: 'second')
    expect(service.summary).to include(percentage: 0)
    expect(service.summary[:pause]).to include('reason' => 'critical_errors')
    expect(Captain::RolloutSupportJob).to have_been_enqueued
  end

  it 'ignores expired critical errors for the rolling circuit breaker' do
    Captain::Rollout.for(assistant).update!(percentage: 10)
    service.record!(conversation: conversation, kind: 'critical', source_key: 'old')
    Captain::RolloutEvidence.find_each { |row| row.update!(created_at: 61.minutes.ago) }
    service.record!(conversation: create(:conversation, account: account), kind: 'critical', source_key: 'new')
    expect(service.summary[:percentage]).to eq(10)
  end

  it 'rejects evidence from another account' do
    expect { service.record!(conversation: create(:conversation), kind: 'exemplar', source_key: 'foreign') }
      .to raise_error(ArgumentError, 'cross_account_evidence')
  end

  it 'requires thirty clean completed conversations from the current live cohort for every later step' do
    evidence(50)
    service.advance!
    30.times do |index|
      dialog = create(:conversation, account: account, inbox: conversation.inbox, contact: conversation.contact,
                                     contact_inbox: conversation.contact_inbox, status: :resolved)
      Captain::RolloutEnrollment.create!(account_id: account.id, conversation_id: dialog.id,
                                         cohort: { assistant.id.to_s => { selected: true, generation: 0, percentage: 10 } })
      service.record!(conversation: dialog, kind: 'exemplar', source_key: "stage:#{dialog.id}")
      expect(service.summary[:can_advance]).to be false if index == 28
    end
    expect(service.advance![:percentage]).to eq(30)
    expect(service.summary[:can_advance]).to be false
  end

  it 'keeps repeated identical pause requests idempotent' do
    service.pause!(reason: 'manager_pause')
    service.pause!(reason: 'manager_pause')
    expect(Captain::Rollout.for(assistant).generation).to eq(1)
  end

  it 'enqueues RolloutSupportJob only after the outer rollout lock transaction closes' do
    Captain::Rollout.for(assistant).update!(percentage: 30)
    other = create(:conversation, account: account)
    service.record!(conversation: conversation, kind: 'critical', source_key: 'tx-first')

    baseline_tx = ActiveRecord::Base.connection.open_transactions
    tx_at_enqueue = nil
    allow(Captain::RolloutSupportJob).to receive(:perform_later) do |_rollout_id, _generation|
      tx_at_enqueue = ActiveRecord::Base.connection.open_transactions
    end

    service.record!(conversation: other, kind: 'critical', source_key: 'tx-second')
    expect(tx_at_enqueue).to eq(baseline_tx)
  end

  it 'exposes fair shadow accuracy excluding uncertain runs and keeps backward-compatible fields' do
    user = create(:user, account: account)
    [
      %w[equivalent equivalent],
      %w[equivalent equivalent],
      %w[equivalent equivalent],
      %w[discrepancy price],
      %w[uncertain uncertain],
      %w[uncertain uncertain]
    ].each do |verdict, category|
      dialog = create(:conversation, account: account, inbox: conversation.inbox, contact: conversation.contact,
                                     contact_inbox: conversation.contact_inbox)
      inbound = create(:message, conversation: dialog, sender: dialog.contact, content: 'Цена?')
      human = create(:message, conversation: dialog, sender: user, message_type: :outgoing, content: '1000')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: dialog, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '1000', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: { 'verdict' => verdict, 'category' => category }
      )
    end

    result = service.summary
    expect(result).to include(
      shadow_accuracy: 0.75,
      shadow_accuracy_percent: 75.0,
      evaluated_count: 4,
      verifiable_count: 4,
      equivalent_count: 3,
      discrepancy_count: 1,
      uncertain_count: 2,
      factual_errors: { price: 1, specialist: 0, rules: 0, availability: 0 }
    )
    expect(result[:counters]).to include('shadow' => 6, 'uncertain' => 2)
    expect(result[:shadow_training][:factual_errors]).to include(price: 1, specialist: 0, rules: 0, availability: 0)
  end

  it 'returns exact 0.3333 shadow_accuracy and factual_errors for 1/3 while keeping legacy readiness accuracy' do
    user = create(:user, account: account)
    service.record!(conversation: conversation, kind: 'exemplar', source_key: 'clean-dialog')
    [
      %w[equivalent equivalent],
      %w[discrepancy price],
      %w[discrepancy availability]
    ].each do |verdict, category|
      dialog = create(:conversation, account: account, inbox: conversation.inbox, contact: conversation.contact,
                                     contact_inbox: conversation.contact_inbox)
      inbound = create(:message, conversation: dialog, sender: dialog.contact, content: 'График?')
      human = create(:message, conversation: dialog, sender: user, message_type: :outgoing, content: '09:00-11:00')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: dialog, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'с 14:00', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: { 'verdict' => verdict, 'category' => category }
      )
    end

    result = service.summary
    expect(result).to include(
      accuracy: 100,
      evaluated: 1,
      shadow_accuracy: 0.3333,
      shadow_accuracy_percent: 33.33,
      verifiable_count: 3,
      equivalent_count: 1,
      discrepancy_count: 2,
      factual_errors: { price: 1, specialist: 0, rules: 0, availability: 1 }
    )
  end
end
