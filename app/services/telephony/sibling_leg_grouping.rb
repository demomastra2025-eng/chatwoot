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
# the oldest open leg on the same channel by taking over its logical key and
# group ref. A caller without a phone number needs a confirmed physical ID.
# Callers hold Telephony::CallIntakeLock while they ask, so concurrent legs
# end with the same key.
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
    def applies?(provider:, direction: 'inbound') = direction.to_s == 'inbound' && provider.to_s.in?(PER_OPERATOR_LEG_PROVIDERS)

    def late_leg_decision?(decision) = (decision[:action] || decision['action']).to_s.in?(LATE_LEG_ACTIONS)

    # The oldest leg of the physical call this leg belongs to; nil when this
    # leg is the first one. The leg itself may already exist (a retried report).
    # The destination and the operator profile of the new leg narrow the
    # candidates when they are known.
    def root_leg(number_binding:, caller_number:, call_ref:, **options)
      digits = caller_digits(caller_number)
      physical_id = Telephony::PhysicalCallIdentity.resolve(provider: number_binding.provider, call_ref: call_ref,
                                                            explicit_ids: [options[:physical_call_id]])
      return if digits.blank? && physical_id.blank?

      now = options.fetch(:now, Time.current)
      window_legs = candidate_window_legs(number_binding, now, physical_id, anonymous: digits.blank?)
      context = group_filter_context(window_legs, call_ref, options[:operator_profile_id], physical_id)
      legs = active_sibling_candidates(window_legs, digits, number_binding, call_ref, options.merge(now: now, context: context))
      select_root_leg(legs, call_ref, context[:confirmed_groups])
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

    def group_key(root_leg) = root_leg.logical_call_key.presence || standalone_group_key(root_leg)

    def standalone_group_key(leg) = "#{KEY_PREFIX}:#{Digest::SHA256.hexdigest(leg.external_call_ref)[0, 32]}"

    def group_ref(root_leg) = root_leg.logical_call_group_ref.presence || root_leg.external_call_ref

    def phone_digits(value)
      raw = value.to_s
      (raw[/\A<?sip:([^@;>]+)/i, 1] || raw).gsub(/\D/, '')
    end

    def caller_digits(value) = Telephony::NumberBinding.normalize_phone_number(value)&.delete_prefix('+')

    private

    def candidate_window_legs(number_binding, now, physical_call_id, anonymous:)
      return [] if number_binding.inbox_id.blank?

      base = base_candidate_scope(number_binding)
      return Telephony::PhysicalCallIdentity.recent_anonymous_legs(base, binding_id: number_binding.id, now: now) if anonymous

      legs = base.where(created_at: (now - SIBLING_LEG_WINDOW)..).to_a
      return legs if physical_call_id.blank?

      legs.concat(physical_call_owned_legs(base, physical_call_id, now))
      legs.concat(missing_group_siblings_for(legs))
      legs.concat(recent_wazo_cdr_legs(base, now)) if number_binding.provider == 'wazo'
      legs.uniq(&:id)
    end

    def group_filter_context(window_legs, call_ref, profile_id, physical_call_id)
      others = window_legs.reject { |leg| leg.external_call_ref == call_ref }
      existing = window_legs.select { |leg| leg.external_call_ref == call_ref }
      id_sources = others.reject { |leg| heuristically_reconciled_leg?(leg) }
      confirmed = group_tokens_for(id_sources.select { |leg| matching_physical_call_id?(leg, physical_call_id) })
      {
        physical_call_id: physical_call_id,
        existing_groups: group_tokens_for(existing),
        confirmed_groups: confirmed,
        conflicting_groups: group_tokens_for(id_sources.select { |leg| conflicting_physical_call_id?(leg, physical_call_id) }),
        owned_groups: group_tokens_for(others.select { |leg| owning_leg?(leg) }),
        taken_groups: profile_taken_groups(others, profile_id, confirmed)
      }
    end

    def active_sibling_candidates(window_legs, digits, number_binding, call_ref, options)
      now = options.fetch(:now)
      context = options.fetch(:context)
      window_legs.select do |leg|
        candidate_active_for_join?(leg, now, context[:physical_call_id], call_ref, context) &&
          (leg.external_call_ref == call_ref ||
            sibling_candidate?(leg, digits, number_binding, options[:destination_number], context))
      end
    end

    def select_root_leg(legs, call_ref, confirmed_groups)
      pool = preferred_candidates(legs, call_ref, confirmed_groups)
      root = pool.min_by { |leg| [leg.created_at, leg.id] }
      root unless root&.external_call_ref == call_ref
    end

    def preferred_candidates(legs, call_ref, confirmed_groups)
      confirmed_groups.empty? ? legs : (legs.select { |l| l.external_call_ref == call_ref || leg_in_groups?(l, confirmed_groups) }.presence || legs)
    end

    def physical_call_owned_legs(base, physical_call_id, now)
      clauses = Telephony::PhysicalCallIdentity::METADATA_KEYS.map { |key| "metadata -> 'metadata' ->> '#{key}' = :id" }.join(' OR ')
      matches = base.where(clauses, id: physical_call_id).where(
        '(status IN (:statuses) AND ended_at IS NULL) OR created_at >= :since',
        statuses: OWNING_STATUSES, since: now - LONG_RING_OWNER_WINDOW
      ).to_a.reject { |leg| heuristically_reconciled_leg?(leg) }
      direct_owners, non_owners = matches.partition { |leg| owning_leg?(leg) }
      (direct_owners + batched_owned_groups(base, non_owners, now)).uniq(&:id)
    end

    def batched_owned_groups(base, non_owners, now)
      return [] if non_owners.empty?

      pool = load_group_pool(base, non_owners, now)
      visited = Set.new
      non_owners.flat_map { |seed| owned_group_for_seed(seed, pool, visited) }
    end

    def load_group_pool(base, legs, now)
      times = legs.map { |leg| leg.started_at || leg.created_at || now }
      base.where(created_at: (times.min - LONG_RING_OWNER_WINDOW)..(times.max + LONG_RING_OWNER_WINDOW)).to_a
    end

    def owned_group_for_seed(seed, pool, visited)
      return [] if visited.include?(seed.id)

      group = seed.logical_group_sessions(window: LONG_RING_OWNER_WINDOW, candidates: pool)
      visited.merge(group.map(&:id))
      group.any? { |member| owning_leg?(member) } ? group : []
    end

    def missing_group_siblings_for(legs)
      present_refs = legs.to_set(&:external_call_ref)
      roots = legs.select { |leg| !heuristically_reconciled_leg?(leg) && (ref = leg.logical_call_group_ref).present? && present_refs.exclude?(ref) }
      roots.uniq { |l| [l.logical_call_key, l.logical_call_group_ref] }.flat_map { |l| l.logical_group_sessions(window: LONG_RING_OWNER_WINDOW) }
    end

    def find_owner_in_group(leg, except, window: nil)
      (window ? leg.logical_group_sessions(window: window) : leg.logical_group_sessions).find { |c| c.id != except&.id && owning_leg?(c) }
    end

    def base_candidate_scope(number_binding)
      Telephony::CallSession.where(
        account_id: number_binding.account_id, inbox_id: number_binding.inbox_id, provider: number_binding.provider, direction: 'inbound'
      ).where.not('external_call_ref LIKE ?', '%:janus-server:%')
    end

    def recent_wazo_cdr_legs(base, now)
      base.where("external_call_ref LIKE 'wazo:cdr:%'")
          .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', now - WAZO_CDR_CORRELATION_WINDOW, now + WAZO_CDR_POST_END_GRACE).to_a
    end

    def candidate_active_for_join?(leg, now, physical_call_id, call_ref, context)
      return joinable_terminal_wazo_cdr_leg?(leg, now, physical_call_id) if leg.terminal?
      return true if leg.external_call_ref == call_ref
      return true unless owning_leg?(leg) || leg_in_groups?(leg, context[:owned_groups])

      leg_in_groups?(leg, context[:confirmed_groups]) || leg_in_groups?(leg, context[:existing_groups])
    end

    def joinable_terminal_wazo_cdr_leg?(leg, now, physical_call_id)
      return false unless unanswered_wazo_cdr_leg?(leg) && matching_physical_call_id?(leg, physical_call_id)

      ref_time = leg.started_at || leg.created_at
      ref_time.present? && ref_time.between?(now - WAZO_CDR_CORRELATION_WINDOW, now + WAZO_CDR_POST_END_GRACE)
    end

    def unanswered_wazo_cdr_leg?(leg)
      leg.provider.to_s == 'wazo' && leg.external_call_ref.to_s.start_with?('wazo:cdr:') && leg.status == 'missed' && leg.answered_at.blank?
    end

    def matching_physical_call_id?(leg, id) = id.present? && id == Telephony::PhysicalCallIdentity.for_session(leg)
    def conflicting_physical_call_id?(leg, id) = id.present? && (actual = Telephony::PhysicalCallIdentity.for_session(leg)).present? && id != actual

    def owning_leg?(leg) = !leg.terminal? && OWNING_STATUSES.include?(leg.canonical_status)
    def heuristically_reconciled_leg?(leg) = Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(leg)

    def sibling_candidate?(leg, digits, number_binding, destination_number, context)
      !leg_in_groups?(leg, context[:conflicting_groups]) &&
        !leg_in_groups?(leg, context[:taken_groups]) &&
        (!leg.terminal? || leg_in_groups?(leg, context[:confirmed_groups])) &&
        same_number_binding?(leg, number_binding) &&
        same_destination?(leg, destination_number) &&
        same_caller?(leg, digits, context)
    end

    def same_caller?(leg, digits, context)
      leg_digits = caller_digits(leg.from_number)
      return leg_digits == digits if digits.present?

      leg_digits.blank? && leg_in_groups?(leg, context[:confirmed_groups]) && matching_physical_call_id?(leg, context[:physical_call_id])
    end

    def same_number_binding?(leg, number_binding) = leg.number_binding_id.blank? || leg.number_binding_id == number_binding.id

    # Unknown or fallback-default destination on either side does not exclude; a confirmed different DID does.
    def same_destination?(leg, destination_number)
      wanted = destination_digits(destination_number)
      leg_source = leg.metadata.to_h.dig('metadata', 'to_number_source')
      actual = leg_source == 'binding_default' ? nil : destination_digits(leg.to_number)
      wanted.blank? || actual.blank? || wanted == actual
    end

    def destination_digits(value) = phone_digits(value).last(10)

    # A group that already had a leg of this operator profile (open or closed)
    # already went to that profile: a new leg without a confirmed matching
    # physical_call_id must remain an independent ringing call so a live redial
    # is never declined over SIP before the server knows Call 1's actual end.
    def profile_taken_groups(others, profile_id, confirmed_groups)
      return Set.new if profile_id.blank?

      taken = others.select { |leg| leg_profile_id(leg) == profile_id.to_s && !leg_in_groups?(leg, confirmed_groups) }
      group_tokens_for(taken)
    end

    def leg_group_tokens(leg) = [group_ref(leg), leg.logical_call_key.presence].compact_blank

    def group_tokens_for(legs) = legs.each_with_object(Set.new) { |leg, tokens| tokens.merge(leg_group_tokens(leg)) }

    def leg_in_groups?(leg, group_tokens) = group_tokens.any? && leg_group_tokens(leg).any? { |token| group_tokens.include?(token) }

    def leg_profile_id(leg)
      (r = leg.metadata.to_h['metadata']).is_a?(Hash) ? (r['target_sip_profile_id'].presence || r['telephony_sip_profile_id'].presence)&.to_s : nil
    end
  end
end
