# frozen_string_literal: true

# Review bank. No callbacks that embed text, publish FAQ, or change prompts.
class Captain::ShadowTraining::Candidate < ApplicationRecord
  self.table_name = 'captain_shadow_training_candidates'

  CLOSED_STATUSES = %w[resolved dismissed].freeze

  belongs_to :account, class_name: '::Account'
  belongs_to :run, class_name: 'Captain::ShadowTraining::Run'

  validates :kind, inclusion: { in: %w[faq regression] }
  validates :status, inclusion: { in: %w[pending rejected] + CLOSED_STATUSES }
  validates :proposal, presence: true
  validate :same_account

  def close!(status:, reason:, note: nil)
    raise ArgumentError, 'Status must be resolved or dismissed' unless CLOSED_STATUSES.include?(status)

    review = closure_details(reason.to_s.strip, note.to_s.strip)
    with_lock do
      return self if self.status == status && proposal.fetch('closure', {}).slice('reason', 'note') == review
      raise ArgumentError, 'Only pending candidates can be closed' unless self.status == 'pending'

      update!(status: status, proposal: proposal.merge('closure' => review.merge('closed_at' => Time.current.utc.iso8601)))
    end
    self
  end

  private

  def closure_details(reason, note)
    raise ArgumentError, 'A reason of 1–500 characters is required' unless reason.length.between?(1, 500)
    raise ArgumentError, 'Note must be at most 2,000 characters' if note.length > 2000

    { 'reason' => reason, 'note' => note.presence }.compact
  end

  def same_account
    errors.add(:account, 'must own the shadow run') unless run&.account_id == account_id
  end
end
