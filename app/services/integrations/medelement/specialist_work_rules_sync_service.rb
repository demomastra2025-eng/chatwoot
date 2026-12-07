class Integrations::Medelement::SpecialistWorkRulesSyncService
  DEFAULT_WORK_RULES_SEEDED_AT_KEY = 'medelement_default_work_rules_seeded_at'.freeze
  LEGACY_DEFAULT_WORK_RULE_RANGE = (0..1440)
  DEFAULT_DAY_START_MINUTE = 9 * 60
  DEFAULT_WEEKDAY_END_MINUTE = 18 * 60
  DEFAULT_WEEKEND_END_MINUTE = 15 * 60
  RULE_ATTRIBUTES = %i[weekday start_minute end_minute active].freeze

  def initialize(account:) = @account = account

  def perform(resource, refresh: nil)
    return migrate_legacy_default_work_rules!(resource, refresh) if resource.work_rules.exists?
    return if resource.custom_attributes[DEFAULT_WORK_RULES_SEEDED_AT_KEY].present?

    replace_default_work_rules!(resource, refresh)
  end

  def default_template?(resource)
    return false if resource.custom_attributes[DEFAULT_WORK_RULES_SEEDED_AT_KEY].blank?

    normalized_rule_tuples(resource.work_rules.to_a) == normalized_rule_tuples(desired_default_work_rules)
  end

  private

  attr_reader :account

  def desired_default_work_rules
    @desired_default_work_rules ||= [
      work_rule(0, DEFAULT_WEEKEND_END_MINUTE, active: false),
      *(1..5).map { |day| work_rule(day, DEFAULT_WEEKDAY_END_MINUTE) },
      work_rule(6, DEFAULT_WEEKEND_END_MINUTE)
    ].freeze
  end

  def work_rule(weekday, end_minute, active: true)
    { weekday: weekday, start_minute: DEFAULT_DAY_START_MINUTE, end_minute: end_minute, active: active }
  end

  def migrate_legacy_default_work_rules!(resource, refresh = nil)
    return if resource.custom_attributes[DEFAULT_WORK_RULES_SEEDED_AT_KEY].blank?
    return unless legacy_default_work_rules?(resource.work_rules.to_a)

    replace_default_work_rules!(resource, refresh)
  end

  def legacy_default_work_rules?(rules)
    normalized_rule_tuples(rules) == normalized_rule_tuples(legacy_default_work_rules)
  end

  def legacy_default_work_rules
    r = LEGACY_DEFAULT_WORK_RULE_RANGE
    (0..6).map { |weekday| { weekday: weekday, start_minute: r.begin, end_minute: r.end, active: true } }
  end

  def normalized_rule_tuples(rules)
    rules.map { |rule| RULE_ATTRIBUTES.map { |attr| extract_rule_attribute(rule, attr) } }.sort
  end

  def extract_rule_attribute(rule, attribute) = rule.respond_to?(attribute) ? rule.public_send(attribute) : rule.fetch(attribute)

  def replace_default_work_rules!(resource, refresh = nil)
    existing_seeded_at = resource.custom_attributes[DEFAULT_WORK_RULES_SEEDED_AT_KEY]
    Scheduling::WorkRule.transaction do
      resource.work_rules.to_a.each do |rule|
        refresh&.call
        rule.destroy!
      end
      resource.work_rules.reset
      desired_default_work_rules.each do |rule|
        refresh&.call
        create_work_rule(resource, rule)
      end
      refresh&.call
      mark_seeded(resource, existing_seeded_at)
    end
  end

  def create_work_rule(resource, rule) = resource.work_rules.create!(account: account, **rule)

  def mark_seeded(resource, existing_seeded_at)
    seeded_at = existing_seeded_at.presence || Time.current.iso8601
    resource.update!(custom_attributes: resource.custom_attributes.merge(DEFAULT_WORK_RULES_SEEDED_AT_KEY => seeded_at))
  end
end
