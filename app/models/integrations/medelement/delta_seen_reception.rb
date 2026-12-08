class Integrations::Medelement::DeltaSeenReception < ApplicationRecord
  self.table_name = 'medelement_delta_seen_receptions'
  PENDING_RETRY_TTL = 2.hours
  RETRY_PREFIX = 'retry:'.freeze
  OUT_OF_SCOPE_PREFIX = 'out_of_scope:'.freeze
  SERVICE_MARKER_SQL = 'starts_with(change_marker, ?) OR starts_with(change_marker, ?)'.freeze
  MAX_MARKER_LENGTH = 2048
  MAX_RETRY_VERSION_LENGTH = 256

  belongs_to :hook, class_name: 'Integrations::Hook'
  validates :reception_code, :processed_at, presence: true
  validates :change_marker, presence: true, length: { maximum: MAX_MARKER_LENGTH }

  scope :recent_first_for, ->(hook_id, code) { where(hook_id: hook_id, reception_code: code).order(processed_at: :desc, id: :desc) }

  def self.latest_for(hook_id, code) = recent_first_for(hook_id, code).first
  def self.latest_applied_for(hook_id, code) = recent_first_for(hook_id, code).where.not(SERVICE_MARKER_SQL, RETRY_PREFIX, OUT_OF_SCOPE_PREFIX).first

  def self.deferred_for(hook_id, cutoff:)
    latest = where(hook_id: hook_id, processed_at: cutoff..).select('DISTINCT ON (reception_code) reception_code, change_marker, processed_at')
                                                            .order(:reception_code, processed_at: :desc, id: :desc)
    # Filter after selecting the latest row so an applied marker supersedes a refusal or retry.
    from(latest, table_name).where(SERVICE_MARKER_SQL, RETRY_PREFIX, OUT_OF_SCOPE_PREFIX).order(:processed_at, :reception_code)
                            .pluck(:reception_code, :change_marker).to_h.transform_values { |marker| decode(marker) }.compact
                            .reject { |_, data| data.is_a?(Hash) && data['at'].to_i < cutoff.to_i }
  end

  def self.scope_marker(specialist, cabinets, snapshot, marker) = "#{OUT_OF_SCOPE_PREFIX}#{[specialist, cabinets, snapshot, marker].to_json}"

  def self.retry_marker(hook_id, code, cabinets, marker:, **expectation)
    version, stale, expected = expectation.values_at(:version, :stale, :expected)
    previous = recent_first_for(hook_id, code).pick(:change_marker).to_s
    retry_data = previous.start_with?(RETRY_PREFIX) ? decode(previous).to_h : {}
    first_at, stored_version, stored_expected = retry_data.values_at('at', 'v', 'e') if same_retry_event?(retry_data, version, marker, stale: stale)
    encode_retry('at' => first_at || Time.current.to_i, 'c' => cabinets.first(8), 'm' => marker,
                 'v' => version.presence || stored_version, 'e' => (expected.presence || stored_expected.presence if stale))
  end

  def self.encode_retry(payload)
    terminal = payload['e'].to_h.slice('PROVIDER_STATUS', 'REMOVED').presence
    bare = payload.except('e', 'c')
    shortened = bare.merge('v' => payload['v'].to_s.first(MAX_RETRY_VERSION_LENGTH))
    candidates = [payload, payload.merge('e' => terminal), payload.except('e'), bare, shortened, payload.slice('at')]
    # Bound the indexed value even when JSON contains multibyte characters.
    candidates.lazy.map { |candidate| "#{RETRY_PREFIX}#{candidate.compact.to_json}" }.find { |marker| marker.bytesize <= MAX_MARKER_LENGTH }
  end

  def self.same_retry_event?(retry_data, version, marker, stale:)
    return [version, version.to_s.first(MAX_RETRY_VERSION_LENGTH)].include?(retry_data['v']) if version.present?
    return false if !stale && retry_data['m'] != marker && [retry_data['m'], marker].all?(&:present?)

    retry_data.values_at('v', 'm').compact_blank.present? || retry_data['at'].to_i >= PENDING_RETRY_TTL.ago.to_i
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
    value if value.is_a?(marker.start_with?(RETRY_PREFIX) ? Hash : Array)
  rescue JSON::ParserError
    nil
  end
  private_class_method :decode, :same_retry_event?, :encode_retry
end
