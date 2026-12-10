require 'rails_helper'

RSpec.describe Captain::Memory::ContextBuilder do
  let(:almaty) { ActiveSupport::TimeZone['Asia/Almaty'] }
  let(:now) { almaty.local(2026, 12, 6, 14, 0) }
  let(:account) { create(:account) }
  let(:other_account) { create(:account) }
  let(:wa_channel) { create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false) }
  let(:wa_inbox) { create(:inbox, account: account, channel: wa_channel, name: 'WA Main') }
  let(:ig_inbox) { create(:inbox, account: account, name: 'IG Direct') }
  let(:contact) { create(:contact, account: account, name: 'Данияр') }
  let(:other_contact) { create(:contact, account: account, name: 'Чужой') }
  let(:wa_conv) { create(:conversation, account: account, inbox: wa_inbox, contact: contact) }
  let(:ig_conv) { create(:conversation, account: account, inbox: ig_inbox, contact: contact) }

  before do
    allow(Captain::Memory::MessageClassifier).to receive(:channel_label).and_call_original
    allow(Captain::Memory::MessageClassifier).to receive(:channel_label).with(ig_inbox).and_return('Instagram')
  end

  it 'unifies voice calls and cross-channel chats, flags broadcasts as background-only, and isolates tenants/contacts' do
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: wa_conv, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_1', direction: 'inbound', status: 'completed',
      duration_seconds: 120, summary: 'Уточнял подготовку к УЗИ натощак.',
      started_at: now - 2.hours, ended_at: now - 118.minutes, created_at: now - 2.hours
    )
    create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                     content: 'Скидка 40% на отбеливание только до конца недели!', created_at: now - 4.hours,
                     additional_attributes: { 'campaign_id' => 901, 'campaign_category' => 'marketing' })

    other_conv = create(:conversation, account: account, inbox: wa_inbox, contact: other_contact)
    create(:message, account: account, inbox: wa_inbox, conversation: other_conv, message_type: :incoming, content: 'SECRET_OTHER_CONTACT')
    other_inbox = create(:inbox, account: other_account)
    other_tenant_conv = create(:conversation, account: other_account, inbox: other_inbox)
    create(:message, account: other_account, inbox: other_inbox, conversation: other_tenant_conv,
                     message_type: :incoming, content: 'SECRET_OTHER_TENANT')

    payload = described_class.new(account: account, conversation: ig_conv, now: now, time_zone: 'Asia/Almaty').build
    rendered = described_class.prompt_lines(payload, search_tool_bound: true).join("\n")

    expect(rendered).to include('[Звонок]', 'УЗИ натощак', '2 ч назад')
    expect(rendered).to include('Фоновые рассылки', '[WhatsApp]', 'Скидка 40% на отбеливание', described_class::BROADCAST_RULE)
    expect(rendered).to include('search_customer_history')
    expect(rendered).not_to include('SECRET_OTHER_CONTACT', 'SECRET_OTHER_TENANT')
  end

  it 'marks expired temporal messages in historical context and keeps recent vs historical split explicit' do
    create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                     content: 'Ваша запись на завтра в 10:00 подтверждена.', created_at: now - 10.days)

    payload = described_class.new(account: account, conversation: wa_conv, now: now, time_zone: 'Asia/Almaty').build
    rendered = described_class.prompt_lines(payload).join("\n")

    expect(rendered).to include('Актуальный контекст')
    expect(rendered).to include('Исторический контекст', '[устарело / истекло]', '10 дней назад')
  end

  it 'keeps newest messages when >20 old messages exist using reorder before limit (M8)' do
    25.times do |i|
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: "Старое сообщение #{i}", created_at: now - (27 - i).days)
    end
    create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                     content: 'САМОЕ_СВЕЖЕЕ_СООБЩЕНИЕ', created_at: now - 1.hour)

    timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: now, time_zone: 'Asia/Almaty')
    latest = timeline.recent_items(lookback: 30.days, limit: 1)
    expect(latest.map { |it| it[:text] }).to eq(['САМОЕ_СВЕЖЕЕ_СООБЩЕНИЕ'])
  end

  it 'sorts merged cross-channel and current-conversation historical entries deterministically in chronological order (M8)' do
    create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                     content: 'Двухдневная запись в WA', created_at: now - 2.days)
    create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :outgoing,
                     content: 'Запись на завтра десятидневной давности', created_at: now - 10.days)

    payload = described_class.new(account: account, conversation: ig_conv, now: now, time_zone: 'Asia/Almaty').build
    historical_texts = payload[:historical_items].map { |it| it[:text] }
    ten_day_idx = historical_texts.index { |t| t.include?('десятидневной давности') }
    two_day_idx = historical_texts.index { |t| t.include?('Двухдневная запись в WA') }

    expect(ten_day_idx).not_to be_nil
    expect(two_day_idx).not_to be_nil
    expect(ten_day_idx).to be < two_day_idx
  end

  it 'gates ARCHIVE_RULE on tool availability and reserves budget for core rules in dense memory (M11)' do
    create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                     content: 'Архив за август', created_at: now - 90.days)
    payload_archive_only = described_class.new(account: account, conversation: wa_conv, now: now, time_zone: 'Asia/Almaty').build

    expect(described_class.prompt_lines(payload_archive_only, search_tool_bound: false).join("\n")).not_to include('search_customer_history')
    expect(described_class.prompt_lines(payload_archive_only, search_tool_bound: true).join("\n")).to include(described_class::ARCHIVE_RULE)

    dense_state = {
      profile_lines: Array.new(8) { |i| "- Факт #{i}: #{'Длинное описание профиля ' * 4}" },
      recent_items: Array.new(6) do |i|
        { channel_badge: '[WhatsApp]', timestamp: '06.12 12:00', relative_age: '2 ч назад', text: "Свежее #{i} #{'текст ' * 25}" }
      end,
      historical_items: Array.new(6) do |i|
        { channel_badge: '[Instagram]', timestamp: '01.12 12:00', relative_age: '5 дней назад', text: "История #{i} #{'текст ' * 25}" }
      end,
      background_broadcasts: [
        { channel_badge: '[WhatsApp]', timestamp: '05.12 10:00', relative_age: '1 день назад', text: 'Акция недели на чистку' }
      ],
      has_deep_archive: true
    }

    dense_lines = described_class.prompt_lines(dense_state, search_tool_bound: true)
    dense_text = dense_lines.join("\n")

    expect(dense_text.length).to be <= described_class::MAX_TOTAL_CHARS
    expect(dense_text).to include(described_class::BROADCAST_RULE)
    expect(dense_text).to include(described_class::ARCHIVE_RULE)
  end

  describe 'end-to-end runtime history, draft cutoff, delayed TTL, and profile sync' do
    let(:assistant) { create(:captain_assistant, account: account) }

    it 'keeps default history lean (excludes >30d archive), auto-updates customer profile, and strips enriched stamps cleanly' do
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Архивная цена за май', created_at: now - 90.days)
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Акция до пятницы!', created_at: now - 5.days, additional_attributes: { 'campaign_id' => 77 })
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: 'Предпочитаю филиал на Абая, хочу записаться', created_at: now - 1.minute)

      travel_to(now) do
        job = Captain::Conversation::ResponseBuilderJob.new
        job.instance_variable_set(:@conversation, wa_conv)
        job.instance_variable_set(:@input_assistant, assistant)
        history = job.send(:collect_previous_messages)

        expect(history.map { |entry| entry[:content] }).not_to include('Архивная цена за май')
        promo_entry = history.find { |entry| entry[:content] == 'Акция до пятницы!' }
        expect(promo_entry).to include(background_broadcast: true, expired: true)

        runner = Captain::Assistant::AgentRunnerService.new(assistant: assistant, conversation: wa_conv)
        context = runner.send(:build_context, history)
        stamped_promo = context[:conversation_history].find { |m| m[:content].include?('Акция до пятницы!') }[:content]

        expect(stamped_promo).to include('Фоновая рассылка', 'устарело / истекло')
        expect(Captain::PromptClock.unstamped(stamped_promo)).to eq('Акция до пятницы!')
        expect(Captain::Memory::CustomerProfileStore.active_facts(contact.reload, now: now).dig('preferred_branch', 'value')).to include('Абая')
      end
    end

    it 'evaluates history temporal expiration against current response time on delayed replies (M7)' do
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: 'Подтверждаю запись на завтра в 10:00', created_at: now - 3.days)

      travel_to(now) do
        job = Captain::Conversation::ResponseBuilderJob.new
        job.instance_variable_set(:@conversation, wa_conv)
        job.instance_variable_set(:@input_assistant, assistant)
        history = job.send(:collect_previous_messages)

        expect(history.last).to include(expired: true, relative_age: '3 дня назад')
      end
    end

    it 'enforces the reply_suggestion cutoff boundary on memory messages, calls, and profile facts (M4)' do
      anchor = create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                                content: 'Предпочитаю филиал на Абая', created_at: now - 2.hours)
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'POST_CUTOFF_BROADCAST', created_at: now - 1.hour,
                       additional_attributes: { 'campaign_id' => 999 })
      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                       content: 'PRE_CUTOFF_IG', created_at: now - 3.hours)
      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                       content: 'POST_CUTOFF_IG', created_at: now - 30.minutes)
      operator = create(:user, account: account, role: :administrator)
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: wa_conv, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_pre_cutoff', direction: 'inbound', status: 'completed',
        summary: 'PRE_CUTOFF_CALL', started_at: now - 3.hours, created_at: now - 3.hours,
        ended_at: now - 3.hours, updated_at: now - 3.hours
      )
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: wa_conv, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_post_cutoff', direction: 'inbound', status: 'completed',
        summary: 'POST_CUTOFF_CALL', started_at: now - 15.minutes, created_at: now - 15.minutes,
        ended_at: now - 15.minutes, updated_at: now - 15.minutes
      )
      Captain::Memory::CustomerProfileStore.upsert_facts!(
        contact, [{ key: 'preferred_branch', value: 'Филиал на Абая' }],
        now: now - 2.hours, source_timestamp: now - 2.hours, source_inbox_id: wa_inbox.id
      )
      Captain::Memory::CustomerProfileStore.upsert_facts!(
        contact, [{ key: 'child_name', value: 'ПОЗДНИЙ_ФАКТ' }],
        now: now - 10.minutes, source_timestamp: now - 10.minutes, source_inbox_id: wa_inbox.id
      )

      req_id = 'req-cutoff-m4'
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(req_id).and_return(
        {
          'id' => req_id,
          'history_cutoff' => true,
          'last_message_id' => anchor.id,
          'history_anchor_created_at' => anchor.created_at.utc.iso8601(6)
        }
      )

      travel_to(now) do
        runner = Captain::Assistant::AgentRunnerService.new(
          assistant: assistant, conversation: wa_conv, source: 'reply_suggestion', request_id: req_id, user: operator
        )
        state = {}
        runner.send(:build_conversation_state, state)
        rendered = described_class.prompt_lines(state[:customer_memory], search_tool_bound: false).join("\n")

        expect(rendered).to include('PRE_CUTOFF_IG', 'PRE_CUTOFF_CALL', 'Филиал на Абая')
        expect(rendered).not_to include('POST_CUTOFF_BROADCAST', 'POST_CUTOFF_IG', 'POST_CUTOFF_CALL', 'ПОЗДНИЙ_ФАКТ')
      end
    end

    it 'updates customer profile idempotently in reply_suggestion mode while respecting cutoff (M13)' do
      pre = create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                             content: 'Предпочитаю филиал на Абая, подскажите цену', created_at: now - 2.hours)
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: 'Предпочитаю филиал на Достык', created_at: now - 10.minutes)

      req_id = 'req-profile-m13'
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(req_id).and_return(
        {
          'id' => req_id,
          'history_cutoff' => true,
          'last_message_id' => pre.id,
          'history_anchor_created_at' => pre.created_at.utc.iso8601(6)
        }
      )

      travel_to(now) do
        Captain::ReplySuggestion::RunControl.with(request_id: req_id, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60) do
          Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: wa_conv).perform
          Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: wa_conv).perform
        end
      end

      facts = Captain::Memory::CustomerProfileStore.active_facts(contact.reload, now: now)
      expect(facts.dig('preferred_branch', 'value')).to eq('Филиал на Абая')
    end

    it 'isolates draft/reply_suggestion memory by operator RBAC and fails closed without user (H2)' do
      wa_inbox
      ig_inbox
      operator = create(:user, account: account, role: :agent)
      InboxMember.where(user: operator).where.not(inbox_id: wa_inbox.id).delete_all
      InboxMember.find_or_create_by!(user: operator, inbox: wa_inbox)

      wa_msg = create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                                content: 'Предпочитаю филиал на Абая', created_at: now - 2.hours)
      ig_msg = create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                                content: 'CLOSED_CHAT_MARKER, у меня аллергия на латекс', created_at: now - 1.hour)
      Captain::Memory::CustomerProfileStore.sync_from_messages!(contact, messages: [wa_msg, ig_msg], now: now, account: account)

      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: ig_conv, inbox: ig_inbox,
        provider: 'sip', external_call_ref: 'closed_sip_call', direction: 'inbound', status: 'completed',
        summary: 'CLOSED_SIP_MARKER', started_at: now - 90.minutes, created_at: now - 90.minutes, updated_at: now - 90.minutes
      )
      Call.create!(
        account: account, contact: contact, conversation: ig_conv, inbox: ig_inbox,
        provider: :twilio, provider_call_id: 'closed_legacy_call', direction: :incoming, status: 'completed',
        transcript: 'CLOSED_LEGACY_MARKER', started_at: now - 80.minutes, created_at: now - 80.minutes, updated_at: now - 80.minutes
      )

      travel_to(now) do
        scoped_runner = Captain::Assistant::AgentRunnerService.new(
          assistant: assistant, conversation: wa_conv, source: 'reply_suggestion', user: operator
        )
        scoped_state = {}
        scoped_runner.send(:build_conversation_state, scoped_state)
        rendered = described_class.prompt_lines(scoped_state[:customer_memory], search_tool_bound: false).join("\n")

        expect(rendered).to include('Филиал на Абая')
        expect(rendered).not_to include('CLOSED_CHAT_MARKER', 'CLOSED_SIP_MARKER', 'CLOSED_LEGACY_MARKER', 'Латекс')

        no_user_runner = Captain::Assistant::AgentRunnerService.new(
          assistant: assistant, conversation: wa_conv, source: 'reply_suggestion'
        )
        no_user_state = {}
        no_user_runner.send(:build_conversation_state, no_user_state)
        expect(no_user_state[:customer_memory]).to be_nil
      end
    end

    it 'blocks cross-tenant profile reads and writes across ContextBuilder, ResponseBuilderJob, and HistoryBuilder (H-new)' do
      other_account = create(:account)
      other_contact = create(:contact, account: other_account, name: 'Чужой')
      Captain::Memory::CustomerProfileStore.upsert_facts!(
        other_contact, [{ key: 'allergies', value: 'FOREIGN_TENANT_ALLERGY', category: 'medical' }], now: now
      )
      wa_conv.update_column(:contact_id, other_contact.id) # rubocop:disable Rails/SkipsModelValidations
      wa_conv.reload
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: 'Предпочитаю филиал на Абая', created_at: now - 5.minutes)

      travel_to(now) do
        expect(described_class.new(account: account, conversation: wa_conv, now: now).build).to eq({})

        job = Captain::Conversation::ResponseBuilderJob.new
        job.instance_variable_set(:@conversation, wa_conv)
        job.instance_variable_set(:@input_assistant, assistant)
        job.send(:collect_previous_messages)

        Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: wa_conv).perform

        other_facts = Captain::Memory::CustomerProfileStore.active_facts(other_contact.reload, now: now)
        expect(other_facts.keys).to eq(['allergies'])
        expect(other_facts).not_to have_key('preferred_branch')
      end
    end

    it 'enforces same-timestamp message tie-break and call updated_at/ended_at availability at draft cutoff (M4)' do
      operator = create(:user, account: account, role: :agent)
      create(:inbox_member, user: operator, inbox: wa_inbox)
      create(:inbox_member, user: operator, inbox: ig_inbox)
      as_of = now - 2.hours

      anchor = create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                                content: 'Предпочитаю филиал на Абая', created_at: as_of)
      same_ts_other = create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                                       content: 'SAME_TS_AFTER_ANCHOR_IG, предпочитаю филиал на Достык', created_at: as_of)
      Captain::Memory::CustomerProfileStore.sync_from_messages!(contact, messages: [anchor], now: now, account: account)
      Captain::Memory::CustomerProfileStore.sync_from_messages!(contact, messages: [same_ts_other], now: now, account: account)

      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: ig_conv, inbox: ig_inbox,
        provider: 'sip', external_call_ref: 'late_updated_sip', direction: 'inbound', status: 'completed',
        summary: 'LATE_UPDATED_SIP_CALL', started_at: as_of - 10.minutes, created_at: as_of - 10.minutes,
        ended_at: as_of + 5.minutes, updated_at: as_of + 5.minutes
      )
      Call.create!(
        account: account, contact: contact, conversation: ig_conv, inbox: ig_inbox,
        provider: :twilio, provider_call_id: 'late_updated_legacy', direction: :incoming, status: 'completed',
        transcript: 'LATE_UPDATED_LEGACY_CALL', started_at: as_of - 10.minutes, created_at: as_of - 10.minutes,
        updated_at: as_of + 5.minutes
      )

      payload = described_class.new(
        account: account, conversation: wa_conv, now: now, as_of: as_of,
        cutoff_message_id: anchor.id, user: operator, operator_scoped: true
      ).build
      rendered = described_class.prompt_lines(payload, search_tool_bound: false).join("\n")

      expect(rendered).not_to include('SAME_TS_AFTER_ANCHOR_IG', 'Достык', 'LATE_UPDATED_SIP_CALL', 'LATE_UPDATED_LEGACY_CALL')
    end

    it 'stamps recently expired messages in draft mode identically to auto-reply mode (M7)' do
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Спецпредложение на чистку', created_at: now - 2.hours,
                       additional_attributes: { 'expires_at' => (now - 1.hour).utc.iso8601 })
      create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                       content: 'Подскажите цену', created_at: now - 5.minutes)

      travel_to(now) do
        draft_history = Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: wa_conv).perform
        promo = draft_history.find { |entry| entry[:content].include?('Спецпредложение') }
        expect(promo).to include(expired: true, relative_age: '2 ч назад')

        runner = Captain::Assistant::AgentRunnerService.new(
          assistant: assistant, conversation: wa_conv, source: 'reply_suggestion', user: create(:user, account: account, role: :administrator)
        )
        context = runner.send(:build_context, draft_history)
        stamped = context[:conversation_history].find { |m| m[:content].include?('Спецпредложение') }[:content]
        expect(stamped).to include('2 ч назад', 'устарело / истекло')
      end
    end

    it 'loads bounded SQL batches instead of all matching rows during search (M-new)' do
      60.times do |i|
        create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                         content: "BOUNDED_SEARCH_TOKEN номер #{i}", created_at: now - (i + 1).minutes)
      end

      queries = []
      loaded_messages = 0
      sql_cb = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        queries << { sql: sql, binds: payload[:type_casted_binds] } if sql.include?('FROM "messages"') && sql.match?(/ILIKE/i)
      end
      inst_cb = lambda do |_name, _start, _finish, _id, payload|
        loaded_messages += payload[:record_count].to_i if payload[:class_name] == 'Message'
      end
      timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: now)
      results = ActiveSupport::Notifications.subscribed(sql_cb, 'sql.active_record') do
        ActiveSupport::Notifications.subscribed(inst_cb, 'instantiation.active_record') do
          timeline.search(query: 'BOUNDED_SEARCH_TOKEN', limit: 1)
        end
      end

      expect(results.size).to eq(1)
      expect(queries.size).to eq(1)
      expect(queries.first[:sql]).to match(/LIMIT\s+(\$\d+|25)\b/i)
      expect(queries.first[:binds].last).to eq(25)
      expect(loaded_messages).to eq(25)
    end

    it 'excludes soft-deleted messages across all Rails/PG storage formats before LIMIT (L14)' do
      web_channel = create(:channel_widget, account: account)
      web_inbox = web_channel.inbox
      web_conv = create(:conversation, account: account, inbox: web_inbox, contact: contact)

      valid1 = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                content: 'VALID_MSG_1', created_at: now - 10.minutes)
      valid2 = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                content: 'VALID_MSG_2', created_at: now - 9.minutes)

      del_service = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                     content: 'DEL_SERVICE_MSG', created_at: now - 4.minutes)
      Messages::DeleteService.new(message: del_service).perform

      del_str_one = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                     content: 'DEL_STR_ONE', created_at: now - 3.minutes, content_attributes: { deleted: '1' })
      del_str_true = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                      content: 'DEL_STR_TRUE', created_at: now - 2.minutes, content_attributes: { deleted: 'true' })
      del_raw_obj = create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                                     content: 'DEL_RAW_OBJ', created_at: now - 1.minute)
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array(
          [%q(UPDATE messages SET content_attributes = '{"deleted":true}'::json WHERE id = ?), del_raw_obj.id]
        )
      )
      web_conv.messages.where(message_type: :template).delete_all
      expect([del_str_one, del_str_true]).to all(be_persisted)

      timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: now)
      items = timeline.recent_items(limit: 2)
      expect(items.map { |it| it[:id] }).to eq([valid1.id, valid2.id])
    end

    it 'evaluates delayed-draft cross-channel expiry and profile expiry against reply time while keeping anchor cutoff (R4 M2)' do
      anchor_time = now - 2.hours
      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :outgoing,
                       content: 'CROSS_CHANNEL_PROMO_3H', created_at: now - 3.hours,
                       additional_attributes: { 'expires_at' => (now - 1.hour).utc.iso8601 })
      Captain::Memory::CustomerProfileStore.upsert_facts!(
        contact,
        [{ key: 'flash_offer', value: 'EXPIRED_FACT_1H_AGO', category: 'temporal', expires_at: now - 1.hour }],
        now: now - 3.hours, source: 'chat', source_timestamp: now - 3.hours, source_inbox_id: ig_inbox.id, account: account
      )
      anchor_msg = create(:message, account: account, inbox: wa_inbox, conversation: wa_conv, message_type: :incoming,
                                    content: 'ANCHOR_MESSAGE_2H', created_at: anchor_time)
      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                       content: 'AFTER_ANCHOR_HIDDEN', created_at: now - 30.minutes)

      payload = described_class.new(
        account: account, conversation: wa_conv, now: now, as_of: anchor_time,
        cutoff_message_id: anchor_msg.id, time_zone: 'Asia/Almaty'
      ).build
      rendered = described_class.prompt_lines(payload).join("\n")
      cross_item = payload[:recent_items].find { |it| it[:text].include?('CROSS_CHANNEL_PROMO_3H') }

      expect(cross_item).to be_present
      expect(cross_item[:expired]).to be(true)
      expect(rendered).to include('CROSS_CHANNEL_PROMO_3H', '[устарело / истекло]')
      expect(rendered).not_to include('EXPIRED_FACT_1H_AGO', 'AFTER_ANCHOR_HIDDEN')
    end
  end
end
