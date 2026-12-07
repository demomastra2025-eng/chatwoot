class Integrations::Medelement::SyncCursor < ApplicationRecord
  self.table_name = 'medelement_sync_cursors'
  PENDING_RETRY_TTL = 2.hours

  belongs_to :hook, class_name: 'Integrations::Hook'
  validates :name, presence: true, uniqueness: { scope: :hook_id }

  def load_pending_retries
    raw = Redis::Alfred.get(pending_retries_key)
    return {} if raw.blank?

    cutoff = Time.current.to_i - PENDING_RETRY_TTL.to_i
    JSON.parse(raw).select { |_, item| item.is_a?(Hash) && item['entries'].is_a?(Array) && item['at'].to_i >= cutoff }
  rescue StandardError
    {}
  end

  def save_pending_retries!(pending, limit:)
    key = pending_retries_key
    pending.empty? ? Redis::Alfred.delete(key) : Redis::Alfred.set(key, pending.to_a.last(limit).to_h.to_json, ex: PENDING_RETRY_TTL.to_i)
    true
  rescue StandardError
    false
  end

  private

  def pending_retries_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook_id}"
end
