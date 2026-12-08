class Integrations::Medelement::DeltaSeenReception < ApplicationRecord
  self.table_name = 'medelement_delta_seen_receptions'
  PENDING_RETRY_TTL = 2.hours
  RETRY_PREFIX = 'retry:'.freeze
  OUT_OF_SCOPE_PREFIX = 'out_of_scope:'.freeze

  belongs_to :hook, class_name: 'Integrations::Hook'
  validates :reception_code, :processed_at, presence: true
  validates :change_marker, presence: true, length: { maximum: 2048 }

  def self.latest_for(hook_id, code) = where(hook_id: hook_id, reception_code: code).order(processed_at: :desc, id: :desc).first

  def self.deferred_for(hook_id, cutoff:)
    latest = where(hook_id: hook_id, processed_at: cutoff..)
             .select('DISTINCT ON (reception_code) reception_code, change_marker, processed_at')
             .order(:reception_code, processed_at: :desc, id: :desc)
    # Filter after selecting the latest row so an applied marker supersedes a refusal or retry.
    from(latest, table_name).where('starts_with(change_marker, ?) OR starts_with(change_marker, ?)', RETRY_PREFIX, OUT_OF_SCOPE_PREFIX)
                            .order(:processed_at, :reception_code).pluck(:reception_code, :change_marker)
                            .to_h.transform_values { |marker| decode(marker) }.compact
  end

  def self.scope_marker(specialist, cabinets, snapshot, marker) = "#{OUT_OF_SCOPE_PREFIX}#{[specialist, cabinets, snapshot, marker].to_json}"

  def self.retry_marker(hook_id, code, cabinets)
    previous = latest_for(hook_id, code)&.change_marker
    first_at = decode(previous)&.dig('at') if previous&.start_with?(RETRY_PREFIX)
    payload = { 'at' => first_at || Time.current.to_i, 'c' => cabinets.first(8) }
    "#{RETRY_PREFIX}#{payload.to_json}"
  end

  def self.record!(hook:, reception_code:, change_marker:)
    latest_at = where(hook_id: hook.id, reception_code: reception_code).maximum(:processed_at)
    now = [Time.current, latest_at ? latest_at + 0.001 : Time.current].max
    record = create_or_find_by!(hook: hook, reception_code: reception_code, change_marker: change_marker) { |s| s.processed_at = now }
    record.update!(processed_at: now) if record.processed_at < now
    record
  end

  def self.decode(marker)
    value = JSON.parse(marker.split(':', 2).last)
    type = marker.start_with?(RETRY_PREFIX) ? Hash : Array
    value if value.is_a?(type)
  rescue JSON::ParserError
    nil
  end
  private_class_method :decode
end
