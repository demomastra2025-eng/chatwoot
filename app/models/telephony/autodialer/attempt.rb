class Telephony::Autodialer::Attempt < ApplicationRecord
  self.table_name = 'telephony_autodialer_attempts'

  STATUSES = %w[
    queued dialing answered confirmed reschedule_requested answered_no_dtmf busy no_answer network_error
    capacity_rejected dispatch_unknown stale cancelled skipped_quiet_hours
  ].freeze
  LIVE_STATUSES = %w[dialing answered].freeze
  DECISIONS = %w[confirmed reschedule_requested].freeze
  RETRYABLE_STATUSES = %w[busy no_answer].freeze
  DISPATCH_WINDOW = 5.minutes
  RETRY_MINIMUM_LEAD = 15.minutes
  RECOVERY_AFTER = 3.minutes

  belongs_to :account, inverse_of: :autodialer_attempts

  enum :status, STATUSES.index_with(&:itself)
  validates :appointment_id, :appointment_version, :scheduled_at, :idempotency_key, :ari_channel_id, presence: true
  validates :attempt_number, inclusion: { in: [1, 2] }
  validates :dtmf_digit, inclusion: { in: %w[1 2] }, allow_nil: true

  before_validation :assign_channel_ids, on: :create
  before_create :lock_account_for_create

  scope :due, ->(now) { queued.where(scheduled_at: ..now) }
  scope :reserved, -> { where(line_reserved: true) }

  def self.version_for(appointment)
    values = [
      appointment.updated_at.utc.iso8601(6), appointment.starts_at.utc.iso8601(6), appointment.ends_at.utc.iso8601(6),
      appointment.status, appointment.resource_id,
      appointment.contact_id, appointment.patient_contact_id, appointment.conversation_id
    ]
    Digest::SHA256.hexdigest(values.to_json)
  end

  def current_version?(appointment)
    appointment.present? && appointment_version == self.class.version_for(appointment)
  end

  def other_channel_id
    "#{idempotency_key}-2"
  end

  def finish!(status, at: Time.current, **attributes)
    update!(status: status, completed_at: at, **attributes)
  end

  private

  def lock_account_for_create
    Account.lock('FOR KEY SHARE').find(account_id)
  end

  def assign_channel_ids
    self.idempotency_key ||= SecureRandom.uuid
    self.ari_channel_id ||= "#{idempotency_key}-1"
  end
end
