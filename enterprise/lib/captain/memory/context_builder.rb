# frozen_string_literal: true

class Captain::Memory::ContextBuilder
  MAX_TOTAL_CHARS = 2_200
  BROADCAST_HEADER = 'Фоновые рассылки / системные сообщения (только для справки, background_broadcast=true):'
  BROADCAST_RULE = 'Правило по фоновым рассылкам: используй их как фоновый контекст — отвечай про акцию или рассылку, ' \
                   'если клиент сам спрашивает о ней; иначе фокусируйся строго на актуальном вопросе клиента.'
  ARCHIVE_RULE = 'Если клиент ссылается на давнюю переписку или звонок (прошлый месяц, «в августе», «ранее писали»), ' \
                 'вызови search_customer_history с ключевыми словами и/или периодом.'

  def initialize(account:, conversation:, now: Time.current, time_zone: nil, as_of: nil, cutoff_message_id: nil, # rubocop:disable Metrics/ParameterLists
                 empty_cutoff: false, user: nil, operator_scoped: false)
    @account = account
    @conversation = conversation
    @contact = conversation&.contact
    @as_of = as_of
    @cutoff_message_id = cutoff_message_id
    @empty_cutoff = empty_cutoff == true
    @user = user
    @operator_scoped = operator_scoped == true
    @now = now
    @time_zone = time_zone
  end

  def build
    return {} unless authorized_context?

    timeline = Captain::Memory::UnifiedTimeline.new(
      account: @account, contact: @contact, now: @now, time_zone: @time_zone,
      user: @user, as_of: @as_of, cutoff_message_id: @cutoff_message_id
    )
    payload = build_payload(timeline)
    empty_payload?(payload) ? {} : payload
  end

  def self.prompt_lines(memory_state, search_tool_bound: false)
    state = Captain::Memory::MessageClassifier.safe_hash(memory_state)
    return [] if state.blank?

    build_budgeted_lines(state, search_tool_bound: search_tool_bound == true)
  end

  private

  def authorized_context?
    return false if @empty_cutoff || (@operator_scoped && @user.blank?)
    return false unless Captain::Memory::CustomerProfileStore.valid_conversation_contact?(
      conversation: @conversation, contact: @contact, account: @account
    )
    return true if @user.nil?

    Captain::Memory::TimelineScopes.new(
      account: @account, contact: @contact, user: @user, as_of: @as_of, cutoff_message_id: @cutoff_message_id
    ).conversation_accessible?(@conversation)
  end

  def build_payload(timeline)
    profile_lines = Captain::Memory::CustomerProfileStore.prompt_lines(
      @contact, now: @now, as_of: @as_of, cutoff_message_id: @cutoff_message_id,
                user: @user, account: @account, conversation: @conversation
    )
    cross_items = timeline.recent_items(exclude_conversation_id: @conversation.id)
    current_items = current_conversation_annotations
    broadcasts, interactive = dedupe_and_sort(cross_items + current_items[:broadcasts]).partition { |i| i[:background_broadcast] }
    recent_items, historical_items = interactive.partition { |i| i[:tier] == :recent }
    {
      profile_lines: profile_lines, recent_items: dedupe_and_sort(recent_items).last(6),
      historical_items: dedupe_and_sort(historical_items + current_items[:expired_historical]).last(6),
      background_broadcasts: dedupe_and_sort(broadcasts).last(4),
      has_deep_archive: timeline.deep_archive_exists?(cutoff: (@as_of || @now) - Captain::Memory::TimeContext::DEFAULT_HISTORY_LOOKBACK)
    }
  end

  def current_conversation_annotations
    scope = apply_cutoff_bound(
      @conversation.messages.where(account_id: @account.id, private: false, message_type: [:incoming, :outgoing, :template])
                   .where(Captain::Memory::UnifiedTimeline::NOT_SOFT_DELETED_SQL)
                   .where('messages.created_at >= ?', (@as_of || @now) - Captain::Memory::TimeContext::DEFAULT_HISTORY_LOOKBACK)
    ).includes(:attachments, inbox: :channel).reorder(created_at: :desc, id: :desc).limit(Captain::Assistant::HISTORY_MESSAGE_LIMIT)
    broadcasts = []
    expired_historical = []
    scope.each do |msg|
      item = serialize_current_message(msg)
      next if item.blank?

      broadcasts << item if item[:background_broadcast]
      expired_historical << item if item[:tier] == :historical && item[:expired]
    end
    { broadcasts: dedupe_and_sort(broadcasts), expired_historical: dedupe_and_sort(expired_historical) }
  end

  def apply_cutoff_bound(scope)
    return scope if @as_of.blank?
    return scope.where('(messages.created_at, messages.id) <= (?, ?)', @as_of, @cutoff_message_id) if @cutoff_message_id.present?

    scope.where('messages.created_at <= ?', @as_of)
  end

  def serialize_current_message(msg)
    return if Captain::Memory::MessageClassifier.soft_deleted?(msg)

    text = Captain::Memory::MessageClassifier.message_text(msg)
    return if text.blank?

    additional = Captain::Memory::MessageClassifier.safe_attribute_hash(msg, :additional_attributes)
    expires_at = Captain::Memory::TimeContext.effective_expires_at(
      expires_at: additional['expires_at'], text: text, sent_at: msg.created_at, time_zone: @time_zone
    )
    {
      kind: :message, source_type: 'Message', id: msg.id,
      channel: Captain::Memory::MessageClassifier.channel_label(msg.inbox),
      channel_badge: Captain::Memory::MessageClassifier.channel_badge(msg.inbox), sent_at: msg.created_at,
      timestamp: Captain::Memory::TimeContext.format_timestamp(msg.created_at, time_zone: @time_zone, now: @now),
      relative_age: Captain::Memory::TimeContext.relative_age(msg.created_at, now: @now),
      tier: Captain::Memory::TimeContext.tier(msg.created_at, now: @now),
      background_broadcast: Captain::Memory::MessageClassifier.background_broadcast?(msg),
      expired: expires_at.present? && expires_at < @now, text: Scheduling::IinValidator.tokenize_or_redact_text(text)
    }
  end

  def dedupe_and_sort(items)
    items.uniq { |i| [i[:kind], i[:source_type], i[:id]] }.sort_by { |i| [i[:sent_at], i[:source_type].to_s, i[:id].to_i] }
  end

  def empty_payload?(payload)
    payload[:profile_lines].empty? && payload[:recent_items].empty? &&
      payload[:historical_items].empty? && payload[:background_broadcasts].empty? && !payload[:has_deep_archive]
  end

  class << self
    private

    def build_budgeted_lines(state, search_tool_bound:)
      broadcasts = Array(state[:background_broadcasts])
      archive_reserved = search_tool_bound ? line_cost(ARCHIVE_RULE) : 0
      broadcast_reserved = broadcasts.any? ? line_cost(BROADCAST_HEADER) + line_cost(BROADCAST_RULE) : 0
      lines = []
      spent = append_body_sections(
        lines, Array(state[:profile_lines]), Array(state[:recent_items]), Array(state[:historical_items]),
        [MAX_TOTAL_CHARS - archive_reserved - broadcast_reserved, 0].max
      )
      append_reserved_broadcast_section(lines, spent, broadcasts, MAX_TOTAL_CHARS - archive_reserved)
      lines << ARCHIVE_RULE if search_tool_bound
      lines
    end

    def append_body_sections(lines, profile_lines, recent_items, historical_items, budget)
      spent = append_bounded_section(lines, 0, 'Профиль клиента (актуальные факты):', profile_lines, budget)
      if recent_items.any?
        spent = append_bounded_section(lines, spent, 'Актуальный контекст (последние 24 часа, звонки и другие каналы):',
                                       recent_items.map { |item| format_timeline_line(item) }, budget)
      elsif historical_items.any?
        spent = append_single_line(lines, spent, 'Актуальный контекст (последние 24 часа): ориентируйся на текущие сообщения диалога.', budget)
      end
      append_bounded_section(lines, spent, 'Исторический контекст (старше 24 часов; проверяй актуальность дат):',
                             historical_items.map { |item| format_timeline_line(item) }, budget)
    end

    def append_reserved_broadcast_section(lines, spent, broadcasts, max_budget)
      return spent if broadcasts.empty?

      lines.push(BROADCAST_HEADER, BROADCAST_RULE)
      spent += line_cost(BROADCAST_HEADER) + line_cost(BROADCAST_RULE)
      broadcasts.each do |item|
        line = format_timeline_line(item, broadcast: true)
        break if spent + line_cost(line) > max_budget

        lines << line
        spent += line_cost(line)
      end
      spent
    end

    def append_bounded_section(lines, spent, header, item_lines, budget)
      return spent if item_lines.empty? || spent + line_cost(header) + line_cost(item_lines.first) > budget

      lines << header
      spent += line_cost(header)
      item_lines.each do |line|
        break if spent + line_cost(line) > budget

        lines << line
        spent += line_cost(line)
      end
      spent
    end

    def append_single_line(lines, spent, line, budget)
      return spent if spent + line_cost(line) > budget

      lines << line
      spent + line_cost(line)
    end

    def line_cost(line)
      line.to_s.length + 1
    end

    def format_timeline_line(raw, broadcast: false)
      item = Captain::Memory::MessageClassifier.safe_hash(raw)
      tags = [item[:channel_badge].presence, "#{item[:timestamp]} (#{item[:relative_age]})"]
      tags << '[Фоновая рассылка]' if broadcast
      tags << '[устарело / истекло]' if item[:expired]
      "- #{tags.compact.join(' ')}: #{Captain::Memory::ProfileFactExtractor.sanitize_prompt_text(item[:text])}"
    end
  end
end
