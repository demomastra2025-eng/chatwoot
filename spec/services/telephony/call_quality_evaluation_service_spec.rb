# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::CallQualityEvaluationService, type: :service do
  let(:account) { create(:account, name: 'Intermedical') }
  let(:conversation) { create(:conversation, account: account) }
  let(:call_session) do
    create(
      :telephony_call_session,
      account: account,
      conversation: conversation,
      inbox: conversation.inbox,
      status: 'completed',
      direction: 'inbound'
    )
  end
  let(:dialogue_result) do
    {
      'text' => "[00:01] Сотрудник: Здравствуйте, клиника Интермедикал, Алия, чем могу помочь?\n" \
                "[00:05] Клиент: Добрый день, хочу записаться на УЗИ брюшной полости завтра утром.\n" \
                '[00:11] Сотрудник: Как вас зовут? Приём стоит 8 000 тенге, натощак 6 часов. Удобно завтра в 09:30 или 11:00?',
      'transcript_items' => [
        { 'speaker' => 'operator', 'start_sec' => 1, 'text' => 'Здравствуйте, клиника Интермедикал, Алия, чем могу помочь?' },
        { 'speaker' => 'client', 'start_sec' => 5, 'text' => 'Добрый день, хочу записаться на УЗИ брюшной полости завтра утром.' },
        { 'speaker' => 'operator', 'start_sec' => 11, 'text' => 'Как вас зовут? Приём стоит 8 000 тенге, натощак 6 часов. Удобно в 09:30 или 11:00?' }
      ],
      'outcome' => 'booked',
      'summary' => 'Запись на УЗИ.'
    }
  end

  def upsert_config(name, value)
    rec = InstallationConfig.find_or_initialize_by(name: name)
    rec.value = value
    rec.save!
  end

  def build_answers(overrides = {})
    base = {
      'greeting_and_clinic' => 'yes',
      'patient_identity_and_age' => 'yes',
      'need_discovery' => 'yes',
      'service_and_doctor_presentation' => 'yes',
      'price_clarity' => 'yes',
      'preparation_and_address' => 'yes',
      'choice_without_choice_offer' => 'yes',
      'objection_handling' => 'not_applicable',
      'next_step_fixation' => 'no',
      'polite_confident_tone' => 'yes',
      'closing_courtesy' => 'yes',
      'critical_red_flag' => 'clean'
    }.merge(overrides)

    base.transform_values do |choice|
      Llm::OpenRouterDecisionClient::Answer.new(choice: choice, confidence: 0.94, probabilities: { choice => 0.94 })
    end
  end

  before do
    upsert_config('CAPTAIN_OPENROUTER_API_KEY', 'synth-key')
  end

  it 'evaluates all 12 rubric questions in a single 1-pass Llm::Runtime.decide call and excludes not_applicable items from denominator' do
    decision = Llm::OpenRouterDecisionClient::Result.new(
      choice: 'summary', confidence: 0.91, probabilities: {}, answers: build_answers, model: 'onelink/flash-v1.3'
    )
    allow(Llm::Runtime).to receive(:decide).and_return(decision)

    evaluation = described_class.new(call_session: call_session, result: dialogue_result).perform

    expect(Llm::Runtime).to have_received(:decide).once.with(
      hash_including(
        feature: :call_quality,
        account: account,
        input: hash_including(call_direction: 'inbound', clinic_name: 'Intermedical'),
        options: { decision_questions: satisfy { |qs| qs.keys.size == 12 && qs.key?('greeting_and_clinic') && qs.key?('critical_red_flag') } }
      )
    )
    # 100 total - 15 (objection_handling NA) = 85 applicable; next_step_fixation (10) missed => 75 / 85 = 88.2% -> 88%
    expect(evaluation).to include(
      'score_pct' => 88,
      'raw_score_pct' => 88.2,
      'grade' => 'excellent',
      'red_flag' => false,
      'earned_points' => 75,
      'applicable_points' => 85,
      'passed_count' => 9,
      'applicable_count' => 10,
      'missed_keys' => ['next_step_fixation']
    )
    expect(evaluation['items'].size).to eq(12)
    expect(evaluation.to_json).not_to include('onelink/flash-v1.3')
  end

  it 'caps score at 35% and sets red_flag when critical_red_flag returns violation' do
    decision = Llm::OpenRouterDecisionClient::Result.new(
      choice: 'summary', confidence: 0.95, probabilities: {},
      answers: build_answers('critical_red_flag' => 'violation'), model: 'onelink/flash-v1.3'
    )
    allow(Llm::Runtime).to receive(:decide).and_return(decision)

    evaluation = described_class.new(call_session: call_session, result: dialogue_result).perform

    expect(evaluation).to include('score_pct' => 35, 'grade' => 'critical_alert', 'red_flag' => true)
  end

  it 'skips unanswered, no_answer, or single-party recordings without calling Llm::Runtime.decide' do
    allow(Llm::Runtime).to receive(:decide)

    expect(described_class.new(call_session: call_session, result: dialogue_result, unanswered: true).perform).to be_nil
    expect(described_class.new(call_session: call_session, result: dialogue_result.merge('outcome' => 'no_answer')).perform).to be_nil
    client_only = { 'text' => 'Клиент: Алло, меня слышно?', 'transcript_items' => [{ 'speaker' => 'client', 'text' => 'Алло?' }] }
    expect(described_class.new(call_session: call_session, result: client_only).perform).to be_nil

    expect(Llm::Runtime).not_to have_received(:decide)
  end

  it 'rescues StandardError gracefully and returns nil so call transcription never fails' do
    allow(Llm::Runtime).to receive(:decide).and_raise(Llm::OpenRouterDecisionClient::Error, 'transport down')

    expect(described_class.new(call_session: call_session, result: dialogue_result).perform).to be_nil
  end
end
