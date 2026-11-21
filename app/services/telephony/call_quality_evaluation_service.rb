# frozen_string_literal: true

class Telephony::CallQualityEvaluationService
  RUBRIC = YAML.load_file(Rails.root.join('config/telephony_call_quality_rubric.yml')).fetch('items').map(&:freeze).freeze
  QUESTIONS = RUBRIC.to_h do |item|
    [item.fetch('id'), { instructions: item.fetch('instructions'), criteria: item.fetch('criteria') }.freeze]
  end.freeze
  OPERATOR_LINE_PATTERN = /(?:^|\n)\s*(?:\[[^\]]+\]\s*)?(?:Сотрудник|Оператор|AI-агент):/i
  OPERATOR_SPEAKERS = %w[operator agent employee op ai].freeze
  CLIENT_SPEAKERS = %w[client caller customer contact user].freeze
  MAX_TRANSCRIPT_CHARS = 24_000
  RED_FLAG_SCORE_CAP = 35.0
  CONFIG_KEYS = %w[CAPTAIN_ONELINK_DECIDER_URL CAPTAIN_OPENROUTER_API_KEY].freeze

  def initialize(call_session:, result:, unanswered: false)
    @call_session = call_session
    @account = call_session.account
    @result = result.to_h.stringify_keys
    @unanswered = unanswered
  end

  def perform
    return unless evaluatable?

    decision = request_decision
    return if decision&.answers.blank?

    build_evaluation(decision.answers)
  rescue StandardError => e
    Rails.logger.warn(
      "[TELEPHONY][CallQuality] evaluation skipped account_id=#{@account.id} " \
      "call_session_id=#{@call_session.id} error_class=#{e.class.name}"
    )
    nil
  end

  private

  def evaluatable?
    return false if @unanswered || @result['outcome'].to_s == 'no_answer'
    return false unless dialogue_with_operator?
    return false unless decision_provider_configured?

    true
  end

  def dialogue_with_operator?
    items = Array(@result['transcript_items'])
    if items.any?
      speakers = items.filter_map { |item| item.to_h.stringify_keys['speaker'].to_s.downcase.presence }
      return items.size >= 2 && speakers.intersect?(OPERATOR_SPEAKERS) && speakers.intersect?(CLIENT_SPEAKERS)
    end

    text = formatted_transcript
    text.scan(/\S+/).size >= 6 && text.match?(OPERATOR_LINE_PATTERN)
  end

  def decision_provider_configured?
    return true if ENV['ONELINK_DECIDER_ENDPOINT_URL'].present? || ENV['OPENROUTER_API_KEY'].present?

    CONFIG_KEYS.any? { |key| Llm::Config.send(:installation_config_value, key).to_s.strip.present? }
  end

  def request_decision
    Llm::Runtime.decide(
      feature: :call_quality,
      account: @account,
      conversation: @call_session.conversation,
      input: decision_state,
      options: { decision_questions: QUESTIONS },
      observability: {
        feature_name: 'call_quality',
        operation: 'telephony.call_quality',
        call_session_id: @call_session.id
      }
    )
  end

  def decision_state
    {
      call_direction: @call_session.direction.to_s.presence || 'inbound',
      clinic_name: @account.name.to_s.strip.presence,
      transcript: bounded_transcript(formatted_transcript)
    }.compact
  end

  def formatted_transcript
    @formatted_transcript ||= begin
      items = Array(@result['transcript_items'])
      items.any? ? Telephony::CallTranscript.format(items).to_s.strip : @result['text'].to_s.strip
    end
  end

  def bounded_transcript(text)
    return text if text.length <= MAX_TRANSCRIPT_CHARS

    half = (MAX_TRANSCRIPT_CHARS - 7) / 2
    "#{text[0, half]}\n...\n#{text[-half, half]}"
  end

  def build_evaluation(answers)
    acc = score_items(answers.stringify_keys)
    raw_pct = acc[:applicable].positive? ? ((100.0 * acc[:earned]) / acc[:applicable]).round(1) : 100.0
    final_pct = acc[:red_flag] ? [raw_pct, RED_FLAG_SCORE_CAP].min : raw_pct

    {
      'score_pct' => final_pct.round, 'raw_score_pct' => raw_pct, 'grade' => resolve_grade(final_pct, acc[:red_flag]),
      'red_flag' => acc[:red_flag], 'earned_points' => acc[:earned], 'applicable_points' => acc[:applicable],
      'passed_count' => acc[:passed_count], 'applicable_count' => acc[:applicable_count],
      'missed_keys' => acc[:missed_keys], 'items' => acc[:items], 'evaluated_at' => Time.current.iso8601
    }
  end

  def score_items(answers)
    acc = { earned: 0, applicable: 0, passed_count: 0, applicable_count: 0, red_flag: false, missed_keys: [], items: [] }
    RUBRIC.each { |item| accumulate_item!(acc, item, answers[item.fetch('id')]) }
    acc
  end

  def accumulate_item!(acc, item, answer)
    key = item.fetch('id')
    choice = answer_choice(answer, default: key == 'critical_red_flag' ? 'clean' : 'no')
    acc[:items] << { 'key' => key, 'choice' => choice, 'confidence' => answer_confidence(answer, choice) }
    return acc[:red_flag] = (choice == 'violation') if key == 'critical_red_flag'
    return if choice == 'not_applicable' && item['allow_na']

    record_weighted_choice!(acc, key, item.fetch('weight').to_i, choice == 'yes')
  end

  def record_weighted_choice!(acc, key, weight, passed)
    acc[:applicable] += weight
    acc[:applicable_count] += 1
    if passed
      acc[:earned] += weight
      acc[:passed_count] += 1
    else
      acc[:missed_keys] << key
    end
  end

  def answer_choice(answer, default:)
    raw = answer.respond_to?(:choice) ? answer.choice : answer.to_h['choice']
    raw.to_s.presence || default
  end

  def answer_confidence(answer, choice)
    probs = answer.respond_to?(:probabilities) ? answer.probabilities.to_h : answer.to_h['probabilities'].to_h
    val = probs[choice] || probs[choice.to_sym] || (answer.respond_to?(:confidence) ? answer.confidence : answer.to_h['confidence'])
    val.to_f.round(4)
  end

  def resolve_grade(score_pct, red_flag)
    return 'critical_alert' if red_flag
    return 'excellent' if score_pct >= 88.0
    return 'good' if score_pct >= 70.0
    return 'needs_coaching' if score_pct >= 50.0

    'poor'
  end
end
