# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::AccuracySummary do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:other_assistant) { create(:captain_assistant, account: account) }

  def create_run(verdict:, category: nil, assistant_record: assistant, status: 'completed', completed_at: Time.current)
    conversation = create(:conversation, account: account)
    inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит УЗИ?')
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
    Captain::ShadowTraining::Run.create!(
      account: account, conversation: conversation, user: user, assistant: assistant_record,
      inbound_message: inbound, human_message: human, human_reply: human.content,
      shadow_reply: '15 000 тг', status: status, completed_at: status == 'completed' ? completed_at : nil,
      snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
      comparison: { 'verdict' => verdict, 'category' => category || verdict }.compact
    )
  end

  it 'excludes uncertain runs from the accuracy denominator and breaks down factual errors' do
    8.times { create_run(verdict: 'equivalent') }
    create_run(verdict: 'discrepancy', category: 'price')
    create_run(verdict: 'discrepancy', category: 'rules')
    10.times { create_run(verdict: 'uncertain') }
    create_run(verdict: 'discrepancy', category: 'availability', status: 'skipped')
    create_run(verdict: 'discrepancy', category: 'specialist', assistant_record: other_assistant)

    result = described_class.new(account: account, assistant_id: assistant.id).call

    expect(result).to eq(
      completed_count: 20,
      evaluated_count: 10,
      verifiable_count: 10,
      equivalent_count: 8,
      discrepancy_count: 2,
      uncertain_count: 10,
      accuracy: 0.8,
      accuracy_percent: 80.0,
      factual_errors: { price: 1, specialist: 0, rules: 1, availability: 0 }
    )
  end

  it 'returns nil accuracy safely when there are zero runs or all completed runs are uncertain' do
    expect(described_class.new(account: account, assistant_id: assistant.id).call).to include(
      completed_count: 0, evaluated_count: 0, verifiable_count: 0, uncertain_count: 0, accuracy: nil
    )

    5.times { create_run(verdict: 'uncertain') }
    expect(described_class.new(account: account, assistant_id: assistant.id).call).to include(
      completed_count: 5, evaluated_count: 0, verifiable_count: 0,
      equivalent_count: 0, discrepancy_count: 0, uncertain_count: 5, accuracy: nil
    )
  end

  it 'respects the optional completion period window' do
    now = Time.utc(2026, 11, 15, 12)
    create_run(verdict: 'equivalent', completed_at: now)
    create_run(verdict: 'discrepancy', category: 'price', completed_at: now - 40.days)

    result = described_class.new(account: account, period: (now - 7.days)..now).call
    expect(result).to include(
      completed_count: 1, verifiable_count: 1, equivalent_count: 1, discrepancy_count: 0, accuracy: 1.0, accuracy_percent: 100.0
    )
  end

  it 'preserves fractional precision (0.3333 / 33.33%) for 1 equivalent and 2 discrepancies' do
    create_run(verdict: 'equivalent')
    create_run(verdict: 'discrepancy', category: 'price')
    create_run(verdict: 'discrepancy', category: 'availability')
    create_run(verdict: 'uncertain')

    result = described_class.new(account: account, assistant_id: assistant.id).call
    expect(result).to eq(
      completed_count: 4,
      evaluated_count: 3,
      verifiable_count: 3,
      equivalent_count: 1,
      discrepancy_count: 2,
      uncertain_count: 1,
      accuracy: 0.3333,
      accuracy_percent: 33.33,
      factual_errors: { price: 1, specialist: 0, rules: 0, availability: 1 }
    )
  end
end
