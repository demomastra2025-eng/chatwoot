class Integrations::Medelement::SpecialistsSnapshotService
  class IncompleteSnapshotError < StandardError; end

  STABILITY_READS = 2
  PREFETCH_TIMEOUT_SECONDS = 32.0

  def self.prefetch(hook:, timeout: PREFETCH_TIMEOUT_SECONDS)
    config = prefetch_configuration(hook)
    return unless config

    fingerprint = credentials_fingerprint(hook, config)
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: timeout)
    rows = Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      new(client: Integrations::Medelement::Client.new(configuration: config)).perform
    end
    { rows: rows, fingerprint: fingerprint }
  rescue StandardError => e
    { error: e, deadline_exceeded: prefetch_timed_out?(e, deadline), fingerprint: fingerprint }
  end

  def self.prefetch_configuration(hook)
    return if hook.disabled? || !hook.feature_allowed?

    config = Integrations::Medelement::Configuration.new(hook: hook)
    config if config.sync_specialists? && config.company_login.present? && config.integrator_key.present? && config.organization_id.present?
  end

  def self.prefetch_timed_out?(error, deadline)
    error.is_a?(Integrations::Medelement::RequestDeadline::ExceededError) ||
      (error.is_a?(Integrations::Medelement::Client::ApiError) && deadline.db_expired?)
  end

  def self.valid_prefetch(prefetched, hook:)
    prefetched if prefetched && prefetched[:fingerprint] == credentials_fingerprint(hook, Integrations::Medelement::Configuration.new(hook: hook))
  end

  def self.credentials_fingerprint(hook, config)
    [hook.status, config.company_login, config.password, config.integrator_key, config.organization_id]
  end

  def initialize(client:) = @client = client

  def perform
    snapshots = Array.new(STABILITY_READS) { validated_snapshot }
    fingerprints = snapshots.map { |rows| fingerprint(rows) }
    raise_incomplete!('Medelement specialists snapshot changed between reads') unless fingerprints.uniq.one?

    snapshots.last
  end

  private

  attr_reader :client

  def validated_snapshot
    rows = Array(client.specialists)
    raise_incomplete!('Medelement specialists snapshot is empty') if rows.empty?

    codes = rows.map { |row| row.to_h.with_indifferent_access['specialistCode'].to_s.presence }
    raise_incomplete!('Medelement specialists snapshot contains a row without specialistCode') if codes.any?(&:nil?)
    raise_incomplete!('Medelement specialists snapshot contains duplicate specialistCode values') if codes.uniq.size != codes.size

    rows
  end

  def fingerprint(rows) = rows.map { |row| row.to_h.with_indifferent_access['specialistCode'].to_s }.sort
  def raise_incomplete!(message) = raise(IncompleteSnapshotError, message)
end
