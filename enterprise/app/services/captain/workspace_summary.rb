# frozen_string_literal: true

# The one AI agent of a workspace as the clinic sees it: every external agent of the account
# (the internal roles) folded into one profile, one on/off state, one safety pause and one
# business summary. One read builds the whole screen; the per-role rollout rows are added for
# the platform team only.
class Captain::WorkspaceSummary
  GOOD = %w[exemplar equivalent success].freeze
  BAD = Captain::RolloutService::BAD
  COUNTERS = %w[success booking takeover].freeze

  def initialize(account, platform: false)
    @account = account
    @platform = platform
  end

  def value
    pairs = evaluated_pairs
    bad = bad_pairs
    evaluated = pairs.size
    clean = pairs.count { |pair| bad.exclude?(pair) }
    summary = {
      profile: Captain::AiAgentProfile.new(@account).value,
      active: @account.captain_ai_enabled? && agents.any?(&:active?),
      routing_ai_enabled: @account.captain_ai_enabled?,
      reply_time_mode: @account.captain_reply_time_mode,
      agents_count: agents.size,
      accuracy: percentage(clean, evaluated),
      evaluated: evaluated,
      counters: counters,
      pause: pause_banner
    }
    summary[:rollouts] = rollout_rows(pairs, bad) if @platform
    summary
  end

  # Switches every internal role of the workspace at once: the clinic has one AI agent, so a
  # partial state (some roles on, some off) never exists after this call. Turning off also
  # hands every pending (AI) conversation of the account over to operators.
  def set_active!(active)
    target = ActiveModel::Type::Boolean.new.cast(active) == true
    @account.with_lock do
      @account.reload
      # One statement for every role: a legacy row with an invalid config must not keep the switch half-way.
      Captain::Assistant.where(id: agents.map(&:id)).update_all(active: target, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      Captain::AccountSettings.new(@account).sync_ai_enabled!(target)
    end
    transferred_count = target ? 0 : handoff_pending_conversations!
    @account.update_cache_key(Inbox.name.underscore) unless Current.suppress_runtime_events
    @agents = nil
    channels_count = active_channels_count
    reply_mode = @account.captain_reply_time_mode
    value.merge(
      transition: build_transition(
        target: target,
        transferred_count: transferred_count,
        channels_count: channels_count,
        reply_mode: reply_mode
      )
    )
  end

  private

  def agents
    @agents ||= @account.captain_assistants.external_agent.order(:created_at, :id).to_a
  end

  def agent_ids
    agents.map(&:id)
  end

  def handoff_pending_conversations!
    transferred = 0
    handoff_pending_scope.find_each(batch_size: 100) do |conversation|
      transferred += 1 if handoff_conversation(conversation)
    end
    transferred
  end

  def handoff_pending_scope
    @account.conversations
            .pending
            .joins(:inbox, :contact_inbox, :contact)
            .where(inboxes: { deleting_at: nil })
            .includes(:account, :inbox, :communication_thread, :contact, :contact_inbox)
  end

  def handoff_conversation(conversation)
    result = conversation.bot_handoff!(
      actor: nil,
      source: 'system',
      audit: { metadata: { trigger: 'workspace_ai_disabled' } }
    )
    result == :applied || conversation.saved_change_to_status == %w[pending open]
  rescue StandardError => e
    Rails.logger.warn(
      "[Captain::WorkspaceSummary] Skipped pending conversation=#{conversation.id} " \
      "account=#{@account.id} during handoff: #{e.class}: #{e.message}"
    )
    false
  end

  def active_channels_count
    scope = CaptainInbox.joins(:inbox).where(inboxes: { account_id: @account.id, deleting_at: nil })
    text_scope = scope.where.not(inboxes: { channel_type: CaptainInbox::VOICE_CHANNEL_TYPE }).where(ai_enabled: true)
    ids = agent_ids
    return text_scope.count if ids.empty?

    voice_scope = scope.where(inboxes: { channel_type: CaptainInbox::VOICE_CHANNEL_TYPE }, captain_assistant_id: ids)
    text_scope.or(voice_scope).count
  end

  def build_transition(target:, transferred_count:, channels_count:, reply_mode:)
    {
      action: target ? 'enabled' : 'disabled',
      transferred_conversations_count: transferred_count,
      active_channels_count: channels_count,
      reply_time_mode: reply_mode,
      steps: transition_steps(
        target: target,
        transferred_count: transferred_count,
        channels_count: channels_count,
        reply_mode: reply_mode
      )
    }
  end

  def transition_steps(target:, transferred_count:, channels_count:, reply_mode:)
    if target
      [
        { key: 'check_channels', status: 'completed', count: channels_count, reply_time_mode: reply_mode },
        { key: 'start_agent', status: 'completed' },
        { key: 'enable_intake', status: 'completed' },
        { key: 'agent_enabled', status: 'completed' }
      ]
    else
      [
        { key: 'stop_agent', status: 'completed' },
        { key: 'transfer_conversations', status: 'completed', count: transferred_count },
        { key: 'handoff_channels', status: 'completed', count: channels_count },
        { key: 'agent_disabled', status: 'completed' }
      ]
    end
  end

  def evidence
    Captain::RolloutEvidence.where(account_id: @account.id, assistant_id: agent_ids)
  end

  # [assistant_id, conversation_id] of every evaluated dialog, per role (same basis as Captain::RolloutService).
  def evaluated_pairs
    evidence.where(kind: GOOD + BAD).distinct.pluck(:assistant_id, :conversation_id)
  end

  def bad_pairs
    evidence.where(kind: BAD).distinct.pluck(:assistant_id, :conversation_id).to_set
  end

  def percentage(part, total)
    total.zero? ? 0 : (100.0 * part / total).floor
  end

  def counters
    counts = evidence.where(kind: COUNTERS).group(:kind).count
    COUNTERS.index_with { |kind| counts.fetch(kind, 0) }.symbolize_keys
  end

  def rollouts
    @rollouts ||= Captain::Rollout.where(account_id: @account.id, assistant_id: agent_ids).index_by(&:assistant_id)
  end

  # The one banner of the screen: the latest pause among the roles. The reason key is shared with
  # the role page (CAPTAIN.READINESS.REASONS.*).
  def pause_banner
    paused = rollouts.values.map(&:pause).select { |pause| pause['reason'].present? }
    return nil if paused.empty?

    latest = paused.max_by { |pause| pause['at'].to_s }
    { reason: latest['reason'], at: latest['at'], actor_name: latest['actor_name'], roles_count: paused.size }
  end

  def rollout_rows(pairs, bad)
    evaluated_by = pairs.group_by(&:first)
    critical_by = evidence.where(kind: 'critical', resolved_at: nil).group(:assistant_id).count
    agents.map { |agent| rollout_row(agent, evaluated_by.fetch(agent.id, []), bad, critical_by.fetch(agent.id, 0)) }
  end

  def rollout_row(agent, rows, bad, open_critical)
    rollout = rollouts[agent.id]
    clean = rows.count { |pair| bad.exclude?(pair) }
    { assistant_id: agent.id, percentage: rollout&.percentage || 0, evaluated: rows.size,
      accuracy: percentage(clean, rows.size), open_critical: open_critical,
      paused: rollout&.pause&.dig('reason').present? }
  end
end
