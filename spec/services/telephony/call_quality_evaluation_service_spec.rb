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

  it 'preserves all 12 rubric IDs, blocks, weights (100 total), allow_na flags, and decision client question bounds' do
    expected_layout = [
      ['greeting_and_clinic', 'contact_discovery', 5, false],
      ['patient_identity_and_age', 'contact_discovery', 5, true],
      ['need_discovery', 'contact_discovery', 10, false],
      ['service_and_doctor_presentation', 'presentation_value', 10, true],
      ['price_clarity', 'presentation_value', 8, true],
      ['preparation_and_address', 'presentation_value', 7, true],
      ['choice_without_choice_offer', 'conversion_closing', 15, true],
      ['objection_handling', 'conversion_closing', 15, true],
      ['next_step_fixation', 'conversion_closing', 10, true],
      ['polite_confident_tone', 'service_courtesy', 10, false],
      ['closing_courtesy', 'service_courtesy', 5, false],
      ['critical_red_flag', 'safety_red_flag', 0, false]
    ]

    actual_layout = described_class::RUBRIC.map { |i| [i['id'], i['block'], i['weight'], i['allow_na']] }
    expect(actual_layout).to eq(expected_layout)
    expect(described_class::RUBRIC.sum { |i| i['weight'] }).to eq(100)
    expect { Llm::OpenRouterDecisionClient.send(:validate_questions!, described_class::QUESTIONS) }.not_to raise_error
  end

  it 'encodes explicit not_applicable and single-slot lock-in rules for price_clarity, choice_without_choice_offer, and objection_handling' do
    qs = described_class::QUESTIONS

    expect(qs.dig('price_clarity', :instructions)).to include('MUST choose not_applicable', 'ALREADY-created booking', 'lab/test results')
    expect(qs.dig('price_clarity', :criteria, 'not_applicable')).to include('payment/invoice confirmation', 'lab/test results')

    expect(qs.dig('choice_without_choice_offer', :instructions)).to include('MUST choose not_applicable', 'only one slot exists')
    expect(qs.dig('choice_without_choice_offer', :criteria, 'yes')).to include('single-slot', 'caller-proposed day/time')

    expect(qs.dig('objection_handling', :instructions)).to include('DEFAULT = not_applicable', 'Ordinary clarifying questions')
    expect(qs.dig('objection_handling', :criteria, 'not_applicable')).to include('DEFAULT', 'ordinary clarifying questions')
  end

  it 'excludes price_clarity, choice_without_choice_offer, and objection_handling from denominator on service/existing-booking calls' do
    service_answers = build_answers(
      'service_and_doctor_presentation' => 'not_applicable',
      'price_clarity' => 'not_applicable',
      'preparation_and_address' => 'not_applicable',
      'choice_without_choice_offer' => 'not_applicable',
      'objection_handling' => 'not_applicable',
      'next_step_fixation' => 'yes'
    )
    decision = Llm::OpenRouterDecisionClient::Result.new(
      choice: 'summary', confidence: 0.96, probabilities: {}, answers: service_answers, model: 'onelink/flash-v1.3'
    )
    allow(Llm::Runtime).to receive(:decide).and_return(decision)

    evaluation = described_class.new(call_session: call_session, result: dialogue_result).perform

    # 100 - 10 (presentation) - 8 (price) - 7 (prep) - 15 (choice_offer) - 15 (objection) = 45 applicable points, all earned
    expect(evaluation).to include(
      'score_pct' => 100,
      'raw_score_pct' => 100.0,
      'grade' => 'excellent',
      'earned_points' => 45,
      'applicable_points' => 45,
      'applicable_count' => 6,
      'missed_keys' => []
    )
  end

  it 'scores explicit objections across the full 100-point denominator when handled constructively vs surrendered' do
    handled = Llm::OpenRouterDecisionClient::Result.new(
      choice: 'summary', confidence: 0.95, probabilities: {},
      answers: build_answers('objection_handling' => 'yes', 'next_step_fixation' => 'yes'), model: 'onelink/flash-v1.3'
    )
    surrendered = Llm::OpenRouterDecisionClient::Result.new(
      choice: 'summary', confidence: 0.95, probabilities: {},
      answers: build_answers('choice_without_choice_offer' => 'no', 'objection_handling' => 'no', 'next_step_fixation' => 'no'),
      model: 'onelink/flash-v1.3'
    )
    allow(Llm::Runtime).to receive(:decide).and_return(handled, surrendered)

    eval_handled = described_class.new(call_session: call_session, result: dialogue_result).perform
    eval_surrendered = described_class.new(call_session: call_session, result: dialogue_result).perform

    expect(eval_handled).to include('score_pct' => 100, 'applicable_points' => 100, 'missed_keys' => [])
    expect(eval_surrendered).to include(
      'score_pct' => 60,
      'applicable_points' => 100,
      'missed_keys' => %w[choice_without_choice_offer objection_handling next_step_fixation]
    )
  end
end
