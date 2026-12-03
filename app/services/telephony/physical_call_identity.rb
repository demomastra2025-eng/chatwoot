# frozen_string_literal: true

class Telephony::PhysicalCallIdentity
  METADATA_KEYS = %w[wazo_conversation_id physical_call_id linked_id linkedid call_group_id].freeze
  BEELINE_BROWSER_CALL_ID = /\Abeeline:janus:\d+:\d{8}-(\d{10})-\d{10}@([a-z0-9.-]+(?::\d+)?)\z/i
  BEELINE_PREFIX = 'beeline-pbx:'
  PLACEHOLDER_ID = /\A(?:0+|anonymous|unknown|restricted|private|unavailable|null|none|nil|true|false)\z/i

  class << self
    def for_session(session)
      route = session.metadata.to_h['metadata']
      explicit_ids = METADATA_KEYS.filter_map { |key| route[key] } if route.is_a?(Hash)
      resolve(provider: session.provider, call_ref: session.external_call_ref, explicit_ids: explicit_ids)
    end

    def resolve(provider:, call_ref:, explicit_ids: nil)
      # The first and last numeric components identify individual Beeline legs.
      match = BEELINE_BROWSER_CALL_ID.match(call_ref.to_s) if provider == 'beeline'
      return "#{BEELINE_PREFIX}#{match[1]}@#{match[2].downcase}" if match

      Array(explicit_ids).lazy.filter_map { |value| normalize_explicit(value) }.first
    end

    def recent_anonymous_legs(scope, binding_id:, now:)
      window = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW
      legs = scope.where(number_binding_id: binding_id, created_at: (now - window)..now).to_a
      refs = legs.to_set(&:external_call_ref)
      # A later leg cannot extend the lookup window of the original call.
      legs.select { |leg| refs.include?(leg.logical_call_group_ref.presence || leg.external_call_ref) }
    end

    private

    def normalize_explicit(raw)
      return unless raw.is_a?(String) || raw.is_a?(Integer)

      value = raw.to_s.strip
      value unless value.empty? || value.start_with?(BEELINE_PREFIX) || value.match?(PLACEHOLDER_ID)
    end
  end
end
