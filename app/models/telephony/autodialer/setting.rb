class Telephony::Autodialer::Setting < ApplicationRecord
  self.table_name = 'telephony_autodialer_settings'

  LANGUAGES = %w[ru kk].freeze
  TIMEZONE = 'Asia/Almaty'.freeze
  PILOT_DAYS = (1..5).to_a.freeze
  PILOT_START = '09:00'.freeze
  PILOT_END = '20:00'.freeze
  CLOCK_FORMAT = /\A(?:[01]\d|2[0-3]):[0-5]\d\z/
  VOICE_FORMAT = /\A[a-zA-Z0-9_-]{1,80}\z/
  STATIC_SCRIPT_INTERPOLATION = /\{\{|[%$#]\{/

  belongs_to :account, inverse_of: :autodialer_setting

  validates :lead_minutes, numericality: { only_integer: true, in: 15..(24 * 60) }
  validates :retry_delay_minutes, numericality: { only_integer: true, in: 15..60 }
  validates :max_attempts, numericality: { only_integer: true, in: 1..2 }
  validates :concurrency_limit, inclusion: { in: [1] }
  validates :amd_enabled, inclusion: { in: [false] }
  validates :voice_id_ru, :voice_id_kk, format: { with: VOICE_FORMAT }, allow_blank: true
  validates :script_template_ru, :script_template_kk, length: { maximum: 500 },
                                                      format: { without: STATIC_SCRIPT_INTERPOLATION }, allow_blank: true
  before_validation :normalize_window
  before_create :lock_account_for_create

  validate :validate_quiet_hours
  validate :validate_allowlist

  def calling_hours?(time)
    local_time = time.in_time_zone(TIMEZONE)
    clock = local_time.strftime('%H:%M')
    quiet_hours.fetch('days').include?(local_time.wday) &&
      clock >= quiet_hours.fetch('starts_at') && clock < quiet_hours.fetch('ends_at')
  end

  def allows_number?(number)
    number.to_s.match?(ContactPhone::E164_FORMAT) && (allowlisted_numbers.empty? || allowlisted_numbers.include?(number))
  end

  private

  def lock_account_for_create
    Account.lock('FOR KEY SHARE').find(account_id)
  end

  def normalize_window
    self.quiet_hours = quiet_hours.stringify_keys if quiet_hours.is_a?(Hash)
  end

  def validate_allowlist
    return if allowlisted_numbers.is_a?(Array) && allowlisted_numbers.size <= 100 &&
              allowlisted_numbers.all? { |number| number.to_s.match?(ContactPhone::E164_FORMAT) }

    errors.add(:allowlisted_numbers, 'must contain at most 100 E.164 numbers')
  end

  def validate_quiet_hours
    return errors.add(:quiet_hours, :invalid) unless quiet_hours.is_a?(Hash) && quiet_hours['timezone'] == TIMEZONE

    days, opens, closes = quiet_hours.values_at('days', 'starts_at', 'ends_at')
    errors.add(:quiet_hours, :invalid) unless pilot_days?(days) && pilot_hours?(opens, closes)
  end

  def pilot_days?(days)
    days.is_a?(Array) && days.any? && days.all? { |day| day.is_a?(Integer) && PILOT_DAYS.include?(day) }
  end

  def pilot_hours?(opens, closes)
    [opens, closes].all? { |clock| clock.is_a?(String) && clock.match?(CLOCK_FORMAT) } &&
      opens >= PILOT_START && closes <= PILOT_END && opens < closes
  end
end
