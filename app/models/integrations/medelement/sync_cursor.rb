class Integrations::Medelement::SyncCursor < ApplicationRecord
  self.table_name = 'medelement_sync_cursors'
  PENDING_RETRY_TTL = 2.hours
  MAX_RETRY_CABINETS = 8
  MAX_RETRY_ENTRY_BYTES = 1024

  belongs_to :hook, class_name: 'Integrations::Hook'
  validates :name, presence: true, uniqueness: { scope: :hook_id }

  def self.compact_retry_item(code, item)
    code_str = code.to_s
    at = item['at'].to_i
    cabinets = Array(item['entries']).filter_map { |e| Integrations::Medelement::CabinetAttributes.code(e)&.to_s&.slice(0, 128) }.uniq
    entries = cabinets.first(MAX_RETRY_CABINETS).map { |c| { 'RECEPTION_CODE' => code_str, 'COMPANY_CABINET_CODE' => c } }
    fit_retry_entries(entries.presence || [{ 'RECEPTION_CODE' => code_str }], code_str, at)
  end

  def self.fit_retry_entries(entries, code_str, at)
    entries.pop while entries.length > 1 && { 'entries' => entries, 'at' => at }.to_json.bytesize > MAX_RETRY_ENTRY_BYTES
    payload = { 'entries' => entries, 'at' => at }
    payload.to_json.bytesize > MAX_RETRY_ENTRY_BYTES ? { 'entries' => [{ 'RECEPTION_CODE' => code_str.slice(0, 256) }], 'at' => at } : payload
  end

  def load_pending_retries
    return {} if (raw = Redis::Alfred.get(pending_retries_key)).blank?
    return {} unless (parsed = JSON.parse(raw)).is_a?(Hash)

    cutoff = Time.current.to_i - PENDING_RETRY_TTL.to_i
    parsed.select { |_, item| item.is_a?(Hash) && item['entries'].is_a?(Array) && item['at'].to_i >= cutoff }
  rescue JSON::ParserError
    {}
  rescue StandardError
    nil
  end

  def save_pending_retries!(pending, limit:)
    key = pending_retries_key
    if pending.empty?
      Redis::Alfred.delete(key)
    else
      bounded = pending.first(limit).to_h { |code, item| [code.to_s, self.class.compact_retry_item(code, item)] }
      Redis::Alfred.set(key, bounded.to_json, ex: PENDING_RETRY_TTL.to_i)
    end
    true
  rescue StandardError
    false
  end

  private

  def pending_retries_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook_id}"
end
