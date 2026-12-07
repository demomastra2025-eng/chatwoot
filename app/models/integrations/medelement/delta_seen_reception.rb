class Integrations::Medelement::DeltaSeenReception < ApplicationRecord
  self.table_name = 'medelement_delta_seen_receptions'

  belongs_to :hook, class_name: 'Integrations::Hook'

  validates :reception_code, :change_marker, :processed_at, presence: true

  def self.latest_for(hook_id, code)
    where(hook_id: hook_id, reception_code: code).order(processed_at: :desc, id: :desc).first
  end

  def self.record!(hook:, reception_code:, change_marker:)
    latest_at = where(hook_id: hook.id, reception_code: reception_code).maximum(:processed_at)
    now = [Time.current, latest_at ? latest_at + 0.001 : Time.current].max
    record = create_or_find_by!(hook: hook, reception_code: reception_code, change_marker: change_marker) { |s| s.processed_at = now }
    record.update!(processed_at: now) if record.processed_at < now
    record
  end
end
