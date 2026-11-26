# frozen_string_literal: true

# Groups the per-operator legs that a PBX with per-operator browser SIP
# registrations (Beeline Cloud PBX, Wazo) creates for one incoming client call.
#
# When a client dials a company number, the PBX rings every operator line in
# the distribution group at once. Every open browser tab registered to one of
# those lines receives its own SIP INVITE with its own Call-ID and reports it
# to `/telephony/webphone/incoming` under `provider:janus:<profile_id>:<id>`.
# Without grouping, N operators produce N CallSessions, N ringing cards and
# N-1 missed-call records after one operator answers.
#
# Legs arrive within a few seconds of each other. A new leg joins the group of
# the oldest open leg of the same caller on the same channel by taking over its
# logical call key and group ref, which are what Telephony::CallSession::
# LogicalGrouping already reads. Callers hold Telephony::CallIntakeLock while
# they ask, so two legs arriving at the same instant end with the same key.
#
# Terminal `wazo:cdr:*` legs are NEVER joined on a time-window heuristic: a
# browser leg can only join an unanswered `wazo:cdr:*` leg when both carry an
# identical non-blank provider physical-call ID (`wazo_conversation_id`).
class Telephony::SiblingLegGrouping
  SIBLING_LEG_WINDOW = 20.seconds
  # Heuristic post-answer window without a confirmed physical_call_id:
  # real PBX late ring-group INVITEs arrive within ~1-2s of answer (#977: +807ms),
  # whereas a short answered call followed by a client redial (e.g. +8s/+10s/+11s)
  # must stay an independent ringing call. Confirmed matching physical_call_id
  # still joins beyond this window.
  POST_ANSWER_RING_GRACE_SECONDS = 5
  OWNED_LEG_ANSWER_GRACE = POST_ANSWER_RING_GRACE_SECONDS.seconds
  LONG_RING_OWNER_WINDOW = 10.minutes
  PHYSICAL_CALL_ID_KEYS = %w[wazo_conversation_id physical_call_id linked_id linkedid call_group_id].freeze
  WAZO_CDR_CORRELATION_WINDOW = 90.seconds
  WAZO_CDR_POST_END_GRACE = 15.seconds
  # Providers whose legs are per-operator browser registrations.
  PER_OPERATOR_LEG_PROVIDERS = %w[beeline wazo sipuni].freeze
  KEY_PREFIX = 'native-sip-group'
  # A claim moves its leg to connecting, the answer to in_progress.
  OWNING_STATUSES = %w[connecting in_progress].freeze
  # Routing decisions for a leg that is reported after the call was taken. A
  # busy operator gets a reject (target_operator_busy) for a leg that is as
  # late as any other, so it is closed as well; only an AI decision keeps its
  # own handling.
  LATE_LEG_ACTIONS = %w[operator reject].freeze

  class << self
    def applies?(provider:, direction: 'inbound')
      direction.to_s == 'inbound' && provider.to_s.in?(PER_OPERATOR_LEG_PROVIDERS)
    end

    def late_leg_decision?(decision)
      (decision[:action] || decision['action']).to_s.in?(LATE_LEG_ACTIONS)
    end

    # The oldest leg of the physical call this leg belongs to; nil when this
    # leg is the first one. The leg itself may already exist (a retried report).
    # The destination and the operator profile of the new leg narrow the
    # candidates when they are known.
    def root_leg(number_binding:, caller_number:, call_ref:, **options)
      digits = phone_digits(caller_number)
      return if digits.blank?

      now = options.fetch(:now, Time.current)
      physical_call_id = options[:physical_call_id]
      legs = candidate_legs(number_binding, now, physical_call_id).select do |leg|
        leg.external_call_ref == call_ref ||
          sibling_candidate?(leg, digits, number_binding, options[:destination_number], physical_call_id)
      end
      legs = without_groups_of_profile(legs, call_ref, options[:operator_profile_id])
      root = legs.min_by { |leg| [leg.created_at, leg.id] }
      root unless root&.external_call_ref == call_ref
    end

    # The open leg of the group that owns the call (its operator claimed or
    # answered it), nil while the call still rings for everybody. A leg that is
    # over owns nothing. `except` is a leg that is being admitted right now.
    def owner_leg(leg, except: nil)
      owner = find_owner_in_group(leg, except)
      return owner if owner.present?

      ref = leg.logical_call_group_ref.presence
      return if ref.blank? || ref == leg.external_call_ref

      find_owner_in_group(leg, except, window: LONG_RING_OWNER_WINDOW)
    end

    def group_key(root_leg)
      root_leg.logical_call_key.presence || standalone_group_key(root_leg)
    end

    def standalone_group_key(leg) = "#{KEY_PREFIX}:#{Digest::SHA256.hexdigest(leg.external_call_ref)[0, 32]}"

    def group_ref(root_leg)
      root_leg.logical_call_group_ref.presence || root_leg.external_call_ref
    end

    def phone_digits(value)
      raw = value.to_s
      (raw[/\A<?sip:([^@;>]+)/i, 1] || raw).gsub(/\D/, '')
    end

    private

    def candidate_legs(number_binding, now, physical_call_id)
      return [] if number_binding.inbox_id.blank?

      base = base_candidate_scope(number_binding)
      legs = (base.where(created_at: (now - SIBLING_LEG_WINDOW)..).to_a +
              recent_owned_legs(base, now, physical_call_id)).uniq(&:id)
      legs = (legs + recent_wazo_cdr_legs(base, now)).uniq(&:id) if wazo_cdr_lookup?(number_binding, physical_call_id)
      legs.select { |leg| candidate_active_for_join?(leg, now, physical_call_id) }
    end

    def wazo_cdr_lookup?(number_binding, physical_call_id)
      number_binding.provider.to_s == 'wazo' && physical_call_id.to_s.strip.present?
    end

    def recent_owned_legs(base, now, physical_call_id)
      owned = base.where(status: OWNING_STATUSES, ended_at: nil)
      recent_answered = owned.where('answered_at >= ?', now - OWNED_LEG_ANSWER_GRACE).to_a
      recent_connecting = owned.where(status: 'connecting', answered_at: nil)
                               .where('COALESCE(last_event_at, created_at) >= ?', now - OWNED_LEG_ANSWER_GRACE).to_a
      legs = recent_answered + recent_connecting
      legs.concat(physical_call_owned_legs(owned, physical_call_id)) if physical_call_id.to_s.strip.present?
      legs.uniq(&:id)
    end

    def physical_call_owned_legs(owned, physical_call_id)
      wanted = physical_call_id.to_s.strip.presence
      return [] if wanted.blank?

      clauses = PHYSICAL_CALL_ID_KEYS.map { |key| "metadata -> 'metadata' ->> '#{key}' = :id" }.join(' OR ')
      owned.where(clauses, id: wanted).to_a
    end

    def find_owner_in_group(leg, except, window: nil)
      sessions = window ? leg.logical_group_sessions(window: window) : leg.logical_group_sessions
      sessions.find { |candidate| candidate.id != except&.id && owning_leg?(candidate) }
    end

    def base_candidate_scope(number_binding)
      Telephony::CallSession.where(
        account_id: number_binding.account_id,
        inbox_id: number_binding.inbox_id,
        provider: number_binding.provider,
        direction: 'inbound'
      ).where.not('external_call_ref LIKE ?', '%:janus-server:%')
    end

    def recent_wazo_cdr_legs(base, now)
      base.where("external_call_ref LIKE 'wazo:cdr:%'")
          .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', now - WAZO_CDR_CORRELATION_WINDOW, now + WAZO_CDR_POST_END_GRACE).to_a
    end

    def candidate_active_for_join?(leg, now, physical_call_id)
      return joinable_terminal_wazo_cdr_leg?(leg, now, physical_call_id) if leg.terminal?
      return true unless owning_leg?(leg)
      return true if matching_physical_call_id?(leg, physical_call_id)

      owned_leg_within_join_window?(leg, now)
    end

    def owned_leg_within_join_window?(leg, now)
      if leg.answered_at.present?
        leg.answered_at >= now - OWNED_LEG_ANSWER_GRACE
      elsif leg.canonical_status == 'connecting'
        (leg.last_event_at || leg.created_at) >= now - OWNED_LEG_ANSWER_GRACE
      else
        leg.created_at >= now - SIBLING_LEG_WINDOW
      end
    end

    def joinable_terminal_wazo_cdr_leg?(leg, now, physical_call_id)
      return false unless unanswered_wazo_cdr_leg?(leg) && matching_physical_call_id?(leg, physical_call_id)

      ref_time = leg.started_at || leg.created_at
      ref_time.present? && ref_time.between?(now - WAZO_CDR_CORRELATION_WINDOW, now + WAZO_CDR_POST_END_GRACE)
    end

    def unanswered_wazo_cdr_leg?(leg)
      leg.provider.to_s == 'wazo' && leg.external_call_ref.to_s.start_with?('wazo:cdr:') &&
        leg.status == 'missed' && leg.answered_at.blank?
    end

    def matching_physical_call_id?(leg, physical_call_id)
      wanted = physical_call_id.to_s.strip.presence
      actual = leg_physical_call_id(leg)
      wanted.present? && actual.present? && wanted == actual
    end

    def conflicting_physical_call_id?(leg, physical_call_id)
      wanted = physical_call_id.to_s.strip.presence
      actual = leg_physical_call_id(leg)
      wanted.present? && actual.present? && wanted != actual
    end

    def leg_physical_call_id(leg)
      route = leg.metadata.to_h['metadata']
      return unless route.is_a?(Hash)

      PHYSICAL_CALL_ID_KEYS.lazy.filter_map { |key| route[key].to_s.strip.presence }.first
    end

    def owning_leg?(leg)
      !leg.terminal? && OWNING_STATUSES.include?(leg.canonical_status)
    end

    def sibling_candidate?(leg, digits, number_binding, destination_number, physical_call_id)
      phone_digits(leg.from_number) == digits &&
        !conflicting_physical_call_id?(leg, physical_call_id) &&
        (!leg.terminal? || matching_physical_call_id?(leg, physical_call_id)) &&
        same_number_binding?(leg, number_binding) &&
        same_destination?(leg, destination_number)
    end

    def same_number_binding?(leg, number_binding)
      leg.number_binding_id.blank? || leg.number_binding_id == number_binding.id
    end

    # Unknown or fallback-default destination on either side does not exclude; a confirmed different DID does.
    def same_destination?(leg, destination_number)
      wanted = destination_digits(destination_number)
      leg_source = leg.metadata.to_h.dig('metadata', 'to_number_source')
      actual = leg_source == 'binding_default' ? nil : destination_digits(leg.to_number)
      wanted.blank? || actual.blank? || wanted == actual
    end

    def destination_digits(value)
      phone_digits(value).last(10)
    end

    # A group that already has a leg of this operator profile is a call that
    # went to the profile already: a new leg of the profile is another call,
    # unless that group is already owned (connecting / in_progress), where a
    # late re-ring leg for the same caller must join and be suppressed.
    def without_groups_of_profile(legs, call_ref, profile_id)
      return legs if profile_id.blank?

      others = legs.reject { |leg| leg.external_call_ref == call_ref }
      taken_groups = unowned_taken_groups(others, profile_id)
      legs.reject { |leg| others.include?(leg) && taken_groups.include?(leg.logical_call_group_ref) }
    end

    def unowned_taken_groups(others, profile_id)
      owned = others.select { |leg| owning_leg?(leg) }.to_set(&:logical_call_group_ref)
      others.select { |leg| leg_profile_id(leg) == profile_id.to_s }
            .map(&:logical_call_group_ref)
            .reject { |group_ref| owned.include?(group_ref) }
    end

    def leg_profile_id(leg)
      route = leg.metadata.to_h['metadata']
      return unless route.is_a?(Hash)

      (route['target_sip_profile_id'].presence || route['telephony_sip_profile_id'].presence)&.to_s
    end
  end
end
