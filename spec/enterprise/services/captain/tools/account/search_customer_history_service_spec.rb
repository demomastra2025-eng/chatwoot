require 'rails_helper'

RSpec.describe Captain::Tools::Account::SearchCustomerHistoryService do
  let(:almaty) { ActiveSupport::TimeZone['Asia/Almaty'] }
  let(:now) { almaty.local(2026, 12, 6, 14, 0) }
  let(:account) { create(:account) }
  let(:other_account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:wa_channel) { create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false) }
  let(:wa_inbox) { create(:inbox, account: account, channel: wa_channel) }
  let(:web_inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Марат') }
  let(:other_contact) { create(:contact, account: account, name: 'Чужой') }
  let(:conversation) { create(:conversation, account: account, inbox: wa_inbox, contact: contact) }
  let(:tool_context) { Struct.new(:state, :context).new({ conversation: { id: conversation.id } }, {}) }

  def call_via_adapter(**params)
    Captain::ToolResult.render(
      Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_customer_history').execute(tool_context, **params)
    )
  end

  def seed_august_history
    create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                     content: 'По имплантации Straumann стоимость 280 000 тенге.', created_at: almaty.local(2026, 8, 14, 15, 20))
    create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                     content: 'Рассылка: акция на имплантацию в августе!', created_at: almaty.local(2026, 8, 10, 10, 0),
                     additional_attributes: { 'campaign_id' => 55 })
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_aug', direction: 'outbound', status: 'completed',
      duration_seconds: 180, summary: 'Обсуждали план имплантации у хирурга Серикова.',
      started_at: almaty.local(2026, 8, 18, 12, 0), ended_at: almaty.local(2026, 8, 18, 12, 3),
      created_at: almaty.local(2026, 8, 18, 12, 0)
    )
  end

  def seed_isolation_canaries
    other_conv = create(:conversation, account: account, inbox: wa_inbox, contact: other_contact)
    create(:message, account: account, inbox: wa_inbox, conversation: other_conv, message_type: :outgoing,
                     content: 'CANARY_OTHER_CONTACT имплантация 999 000', created_at: almaty.local(2026, 8, 15, 10, 0))
    other_inbox = create(:inbox, account: other_account)
    other_tenant_conv = create(:conversation, account: other_account, inbox: other_inbox)
    create(:message, account: other_account, inbox: other_inbox, conversation: other_tenant_conv, message_type: :outgoing,
                     content: 'CANARY_OTHER_TENANT имплантация 555 000', created_at: almaty.local(2026, 8, 15, 10, 0))
  end

  it 'is registered in Captain::ToolRegistry as idempotent and opt-in by default' do
    definition = Captain::ToolRegistry.definition_for('search_customer_history')

    expect(definition).to be_present
    expect(definition.idempotent).to be(true)
    expect(definition.selected_by_default).to be(false)
    expect(definition.assistant_tool_class).to eq(described_class)
  end

  it 'retrieves older August chats and calls with badges and broadcast flags while isolating other contacts and tenants' do
    seed_august_history
    seed_isolation_canaries

    travel_to(now) do
      raw = call_via_adapter(query: 'имплантац', month: 'август')
      items = JSON.parse(raw).fetch('items')

      expect(items.any? { |it| it['snippet'].include?('280 000 тенге') && it['channel_badge'] == '[WhatsApp]' }).to be(true)
      expect(items.any? { |it| it['snippet'].include?('Серикова') && it['channel_badge'] == '[Звонок]' }).to be(true)
      expect(items.any? { |it| it['background_broadcast'] == true && it['snippet'].include?('акция') }).to be(true)
      expect(raw).not_to include('CANARY_OTHER_CONTACT', 'CANARY_OTHER_TENANT')
      expect(call_via_adapter(contact_id: other_contact.id)).to eq(Captain::Tools::Agent::PatientScope::FAILURE)
    end
  end

  it 'enforces operator inbox permissions on both messages and calls in Copilot mode (H2)' do
    wa_inbox
    web_inbox
    operator = create(:user, account: account, role: :agent)
    admin = create(:user, account: account, role: :administrator)
    InboxMember.where(user: operator).delete_all
    create(:inbox_member, user: operator, inbox: web_inbox)
    expect(operator.inboxes.where(account_id: account.id).pluck(:id)).to eq([web_inbox.id])

    web_conv = create(:conversation, account: account, inbox: web_inbox, contact: contact)
    create(:message, account: account, inbox: web_inbox, conversation: web_conv, message_type: :incoming,
                     content: 'WEB_ALLOWED_MSG про имплантацию', created_at: almaty.local(2026, 8, 14, 10, 0))
    create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                     content: 'WA_FORBIDDEN_MSG про имплантацию', created_at: almaty.local(2026, 8, 14, 11, 0))
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_wa_closed', direction: 'inbound', status: 'completed',
      summary: 'WA_FORBIDDEN_CALL про имплантацию', started_at: almaty.local(2026, 8, 14, 12, 0),
      created_at: almaty.local(2026, 8, 14, 12, 0)
    )
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: nil, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_wa_unlinked', direction: 'inbound', status: 'completed',
      summary: 'WA_UNLINKED_FORBIDDEN_CALL про имплантацию', started_at: almaty.local(2026, 8, 14, 12, 30),
      created_at: almaty.local(2026, 8, 14, 12, 30)
    )
    Call.create!(
      account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
      provider: :whatsapp, provider_call_id: 'wa-call-closed-h2', direction: :incoming, status: 'completed',
      transcript: 'WA_LEGACY_FORBIDDEN_CALL про имплантацию', started_at: almaty.local(2026, 8, 14, 13, 0),
      created_at: almaty.local(2026, 8, 14, 13, 0)
    )

    travel_to(now) do
      op_tool = described_class.new(assistant, user: operator, conversation: web_conv)
      op_raw = op_tool.execute(query: 'имплантац', month: 'август')
      expect(op_raw).to include('WEB_ALLOWED_MSG')
      expect(op_raw).not_to include('WA_FORBIDDEN_MSG', 'WA_FORBIDDEN_CALL', 'WA_UNLINKED_FORBIDDEN_CALL', 'WA_LEGACY_FORBIDDEN_CALL')

      admin_tool = described_class.new(assistant, user: admin, conversation: web_conv)
      admin_raw = admin_tool.execute(query: 'имплантац', month: 'август')
      expect(admin_raw).to include('WEB_ALLOWED_MSG', 'WA_FORBIDDEN_MSG', 'WA_FORBIDDEN_CALL', 'WA_LEGACY_FORBIDDEN_CALL')

      nil_user_tool = described_class.new(assistant, user: nil, conversation: web_conv)
      expect(Captain::ToolResult.render(nil_user_tool.execute(query: 'имплантац')))
        .to include('Tool permission is not available for the current operator')
    end
  end

  it 'blocks CallSession and Call records with mismatched conversation/contact associations (H3)' do
    other_conv = create(:conversation, account: account, inbox: wa_inbox, contact: other_contact)
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: other_conv, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_mismatch_h3', direction: 'inbound', status: 'completed',
      summary: 'LEAKED_MISMATCHED_SESSION имплантация', started_at: almaty.local(2026, 8, 15, 11, 0),
      created_at: almaty.local(2026, 8, 15, 11, 0)
    )
    Call.create!(
      account: account, contact: contact, conversation: other_conv, inbox: wa_inbox,
      provider: :whatsapp, provider_call_id: 'wa-call-mismatch-h3', direction: :incoming, status: 'completed',
      transcript: 'LEAKED_MISMATCHED_LEGACY_CALL имплантация', started_at: almaty.local(2026, 8, 15, 12, 0),
      created_at: almaty.local(2026, 8, 15, 12, 0)
    )

    travel_to(now) do
      raw = call_via_adapter(query: 'имплантац', month: 'август')
      expect(raw).not_to include('LEAKED_MISMATCHED_SESSION', 'LEAKED_MISMATCHED_LEGACY_CALL')

      timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: almaty.local(2026, 8, 16, 12, 0))
      expect(timeline.recent_items.map { |i| i[:text] }.join).not_to include('LEAKED_MISMATCHED_SESSION', 'LEAKED_MISMATCHED_LEGACY_CALL')
    end
  end

  it 'matches call keywords beyond 240 chars and beyond limit before truncating display snippets (M9)' do
    25.times do |i|
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
        provider: 'sip', external_call_ref: "call_noise_#{i}", direction: 'outbound', status: 'completed',
        summary: "Обычный уточняющий звонок номер #{i}",
        started_at: almaty.local(2026, 8, 20, 10, 0) + i.minutes,
        created_at: almaty.local(2026, 8, 20, 10, 0) + i.minutes
      )
    end
    long_summary = "#{'Подробное обсуждение подготовки к приёму и анализам. ' * 7}Ключевой маркер: УНИКАЛЬНЫЙ_МАРКЕР_350."
    Telephony::CallSession.create!(
      account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
      provider: 'sip', external_call_ref: 'call_long_m9', direction: 'inbound', status: 'completed',
      duration_seconds: 210, summary: long_summary,
      started_at: almaty.local(2026, 8, 5, 10, 0), created_at: almaty.local(2026, 8, 5, 10, 0)
    )

    travel_to(now) do
      raw = call_via_adapter(query: 'УНИКАЛЬНЫЙ_МАРКЕР_350', month: 'август', channel: 'call', limit: 5)
      items = JSON.parse(raw).fetch('items')

      expect(items.size).to eq(1)
      expect(items.first['snippet']).to include('УНИКАЛЬНЫЙ_МАРКЕР_350')
      expect(items.first['snippet'].length).to be <= 240
    end
  end

  it 'retrieves legacy Call table records in archive search with accurate incoming direction (M10)' do
    Call.create!(
      account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
      provider: :whatsapp, provider_call_id: 'wa-call-aug-m10', direction: :incoming, status: 'completed',
      duration_seconds: 145, transcript: 'Обсуждали брекеты по WhatsApp звонку',
      started_at: almaty.local(2026, 8, 12, 16, 0), created_at: almaty.local(2026, 8, 12, 16, 0)
    )

    travel_to(now) do
      timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: now, time_zone: 'Asia/Almaty')
      expect(timeline.deep_archive_exists?(cutoff: now - 30.days)).to be(true)

      raw = call_via_adapter(query: 'брекеты', month: 'август', channel: 'call')
      items = JSON.parse(raw).fetch('items')

      expect(items.size).to eq(1)
      expect(items.first['snippet']).to include('входящий', 'брекеты')
      expect(items.first['snippet']).not_to include('исходящий')
    end
  end

  it 'excludes soft-deleted messages before limit in both timeline and archive search (L14)' do
    5.times do |i|
      create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                       content: 'Это сообщение было удалено', content_attributes: { 'deleted' => true },
                       created_at: almaty.local(2026, 8, 20, 10, 0) + i.minutes)
    end
    create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                     content: 'Реальная запись #1 про удаление зуба', created_at: almaty.local(2026, 8, 10, 10, 0))
    create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                     content: 'Реальная запись #2 про удаление камня', created_at: almaty.local(2026, 8, 9, 10, 0))

    travel_to(now) do
      raw = call_via_adapter(month: 'август', limit: 2)
      items = JSON.parse(raw).fetch('items')

      expect(items.size).to eq(2)
      expect(items.map { |it| it['snippet'] }).to contain_exactly(
        'Реальная запись #1 про удаление зуба',
        'Реальная запись #2 про удаление камня'
      )
      expect(raw).not_to include('Это сообщение было удалено')
    end
  end

  it 'supports channel and include_broadcasts filters plus explicit date range bounds' do
    seed_august_history

    travel_to(now) do
      no_broadcasts = JSON.parse(call_via_adapter(query: 'имплантац', month: '2026-08', include_broadcasts: false))
      calls_only = JSON.parse(call_via_adapter(query: 'имплантац', from_date: '2026-08-01', to_date: '2026-08-31', channel: 'call'))

      expect(no_broadcasts['items'].any? { |it| it['background_broadcast'] }).to be(false)
      expect(calls_only['items'].pluck('kind')).to eq(['call'])
    end
  end

  it 'returns a clean failure for an invalid date filter' do
    travel_to(now) do
      result = call_via_adapter(from_date: 'not-a-date')
      expect(result).to include('Invalid date filter')
    end
  end

  describe 'QA R2 hardening regressions (H2, H3, M4, M9)' do
    it 'enforces operator RBAC and fails closed without operator in reply_suggestion draft mode (H2)' do
      closed_inbox = create(:inbox, account: account, name: 'Closed IG')
      closed_conv = create(:conversation, account: account, inbox: closed_inbox, contact: contact)
      wa_inbox
      operator = create(:user, account: account, role: :agent)
      InboxMember.where(user: operator).where.not(inbox_id: wa_inbox.id).delete_all
      InboxMember.find_or_create_by!(user: operator, inbox: wa_inbox)

      create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                       content: 'OPEN_DRAFT_TOKEN в WhatsApp', created_at: now - 3.days)
      create(:message, account: account, inbox: closed_inbox, conversation: closed_conv, message_type: :incoming,
                       content: 'CLOSED_DRAFT_TOKEN в Instagram', created_at: now - 3.days)
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: closed_conv, inbox: closed_inbox,
        provider: 'sip', external_call_ref: 'h2_draft_sip', direction: 'inbound', status: 'completed',
        summary: 'CLOSED_DRAFT_TOKEN звонок SIP', started_at: now - 2.days, created_at: now - 2.days, updated_at: now - 2.days
      )
      Call.create!(
        account: account, contact: contact, conversation: closed_conv, inbox: closed_inbox,
        provider: :twilio, provider_call_id: 'h2_draft_legacy', direction: :incoming, status: 'completed',
        transcript: 'CLOSED_DRAFT_TOKEN звонок legacy', started_at: now - 2.days, created_at: now - 2.days, updated_at: now - 2.days
      )

      travel_to(now) do
        adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_customer_history')

        scoped_ctx = Captain::Runtime::ToolContext.new(
          run_context: Captain::Runtime::RunContext.new(
            { state: { source: 'reply_suggestion', operator_user_id: operator.id, conversation: { id: conversation.id } } }
          )
        )
        scoped_payload = JSON.parse(adapter.execute(scoped_ctx, query: 'DRAFT_TOKEN'))
        expect(scoped_payload['items'].pluck('snippet').join(' ')).to include('OPEN_DRAFT_TOKEN')
        expect(scoped_payload['items'].pluck('snippet').join(' ')).not_to include('CLOSED_DRAFT_TOKEN')

        missing_user_ctx = Captain::Runtime::ToolContext.new(
          run_context: Captain::Runtime::RunContext.new(
            { state: { source: 'reply_suggestion', conversation: { id: conversation.id } } }
          )
        )
        forbidden = JSON.parse(adapter.execute(missing_user_ctx, query: 'DRAFT_TOKEN'))
        expect(forbidden).to include('success' => false, 'reason' => 'forbidden')
      end
    end

    it 'rejects BOTH SIP CallSession and legacy Call when conversation contact_inbox points to another contact (H3)' do
      other_contact = create(:contact, account: account, name: 'Другой контакт')
      foreign_ci = create(:contact_inbox, inbox: wa_inbox, contact: other_contact)
      bad_conv = create(:conversation, account: account, inbox: wa_inbox, contact: contact)
      bad_conv.update_column(:contact_inbox_id, foreign_ci.id) # rubocop:disable Rails/SkipsModelValidations

      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: bad_conv, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'h3_bad_ci_sip', direction: 'inbound', status: 'completed',
        summary: 'MISMATCHED_CI_SIP_CALL', started_at: now - 2.days, created_at: now - 2.days, updated_at: now - 2.days
      )
      Call.create!(
        account: account, contact: contact, conversation: bad_conv, inbox: wa_inbox,
        provider: :twilio, provider_call_id: 'h3_bad_ci_legacy', direction: :incoming, status: 'completed',
        transcript: 'MISMATCHED_CI_LEGACY_CALL', started_at: now - 2.days, created_at: now - 2.days, updated_at: now - 2.days
      )

      travel_to(now) do
        payload = JSON.parse(call_via_adapter(query: 'MISMATCHED_CI'))
        expect(payload['items']).to be_empty
      end
    end

    it 'enforces same-timestamp message tie-break and call updated_at cutoff in draft search (M4)' do
      operator = create(:user, account: account, role: :administrator)
      as_of = now - 2.hours
      anchor = create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                                content: 'CUTOFF_ANCHOR_OK', created_at: as_of)
      create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                       content: 'CUTOFF_SAME_TS_AFTER', created_at: as_of)
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'm4_late_sip', direction: 'inbound', status: 'completed',
        summary: 'CUTOFF_LATE_SIP', started_at: as_of - 10.minutes, created_at: as_of - 10.minutes,
        ended_at: as_of + 5.minutes, updated_at: as_of + 5.minutes
      )

      req_id = 'req-tool-m4'
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(req_id).and_return(
        {
          'id' => req_id, 'history_cutoff' => true,
          'last_message_id' => anchor.id, 'history_anchor_created_at' => as_of.utc.iso8601(6)
        }
      )

      travel_to(now) do
        adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_customer_history')
        ctx = Captain::Runtime::ToolContext.new(
          run_context: Captain::Runtime::RunContext.new(
            {
              state: {
                source: 'reply_suggestion', operator_user_id: operator.id,
                reply_suggestion_request_id: req_id, conversation: { id: conversation.id }
              }
            }
          )
        )
        payload = JSON.parse(adapter.execute(ctx, query: 'CUTOFF_'))
        snippets = payload['items'].pluck('snippet').join(' ')
        expect(snippets).to include('CUTOFF_ANCHOR_OK')
        expect(snippets).not_to include('CUTOFF_SAME_TS_AFTER', 'CUTOFF_LATE_SIP')
      end
    end

    it 'finds keyword past char 350 in full transcript even when a short summary exists (M9)' do
      filler = 'Обсуждали график работы клиники и врачей. ' * 12
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'm9_short_summary_sip', direction: 'inbound', status: 'completed',
        summary: 'Короткое резюме звонка',
        metadata: {
          'ai_voice' => {
            'transcript' => {
              'final_items' => [{ 'speaker' => 'caller', 'text' => "#{filler}Нужен элайнер-квант в августе." }]
            }
          }
        },
        started_at: now - 3.days, created_at: now - 3.days, updated_at: now - 3.days
      )
      Call.create!(
        account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
        provider: :twilio, provider_call_id: 'm9_short_summary_legacy', direction: :incoming, status: 'completed',
        transcript: "#{filler}Также интересует винир-альфа.",
        meta: { 'summary' => 'Короткое резюме legacy' },
        started_at: now - 2.days, created_at: now - 2.days, updated_at: now - 2.days
      )

      travel_to(now) do
        sip_payload = JSON.parse(call_via_adapter(query: 'элайнер-квант', channel: 'call'))
        expect(sip_payload['items'].size).to eq(1)
        expect(sip_payload['items'].first['snippet']).to include('элайнер-квант')
        expect(sip_payload['items'].first['snippet'].length).to be <= 240

        legacy_payload = JSON.parse(call_via_adapter(query: 'винир-альфа', channel: 'call'))
        expect(legacy_payload['items'].size).to eq(1)
        expect(legacy_payload['items'].first['snippet']).to include('винир-альфа')
        expect(legacy_payload['items'].first['snippet'].length).to be <= 240
      end
    end
  end

  describe 'QA R4 regressions (M2, M4, M5)' do
    it 'marks a 3h-old cross-channel message expired at reply time when delayed draft anchor is 2h ago and expiry was 1h ago (R4 M2)' do
      operator = create(:user, account: account, role: :administrator)
      ig_channel = create(:channel_instagram, account: account)
      ig_inbox = ig_channel.inbox
      ig_conv = create(:conversation, account: account, inbox: ig_inbox, contact: contact)

      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :outgoing,
                       content: 'DELAYED_DRAFT_EXPIRY_TOKEN', created_at: now - 3.hours,
                       additional_attributes: { 'expires_at' => (now - 1.hour).utc.iso8601 })
      anchor = create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                                content: 'Anchor 2h ago', created_at: now - 2.hours)
      create(:message, account: account, inbox: ig_inbox, conversation: ig_conv, message_type: :incoming,
                       content: 'DELAYED_DRAFT_EXPIRY_TOKEN future', created_at: now - 30.minutes)

      req_id = 'r4-m2-delayed-draft'
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(req_id).and_return(
        {
          'id' => req_id, 'history_cutoff' => true,
          'last_message_id' => anchor.id, 'history_anchor_created_at' => (now - 2.hours).utc.iso8601(6)
        }
      )

      travel_to(now) do
        adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_customer_history')
        ctx = Captain::Runtime::ToolContext.new(
          run_context: Captain::Runtime::RunContext.new(
            {
              state: {
                source: 'reply_suggestion', operator_user_id: operator.id,
                reply_suggestion_request_id: req_id, conversation: { id: conversation.id }
              }
            }
          )
        )
        payload = JSON.parse(adapter.execute(ctx, query: 'DELAYED_DRAFT_EXPIRY_TOKEN'))
        expect(payload['items'].size).to eq(1)
        expect(payload['items'].first['snippet']).to eq('DELAYED_DRAFT_EXPIRY_TOKEN')
        expect(payload['items'].first['expired']).to be(true)
      end
    end

    it 'filters channel in SQL before batch LIMIT so >250 newer Web matches never mask an older Email match (R4 M4)' do
      email_channel = create(:channel_email, account: account)
      email_inbox = email_channel.inbox
      email_conv = create(:conversation, account: account, inbox: email_inbox, contact: contact)
      web_conv = create(:conversation, account: account, inbox: web_inbox, contact: contact)

      create(:message, account: account, inbox: email_inbox, conversation: email_conv, message_type: :incoming,
                       content: 'R4_CHANNEL_SQL_TOKEN из Email', created_at: now - 20.days)

      base_ts = now - 5.days
      rows = Array.new(255) do |idx|
        ts = base_ts + idx.minutes
        {
          account_id: account.id, inbox_id: web_inbox.id, conversation_id: web_conv.id,
          message_type: 0, content_type: 0, status: 0, private: false,
          content: "R4_CHANNEL_SQL_TOKEN web ##{idx}", created_at: ts, updated_at: ts
        }
      end
      Message.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations

      travel_to(now) do
        payload = JSON.parse(call_via_adapter(query: 'R4_CHANNEL_SQL_TOKEN', channel: 'email', limit: 1))
        expect(payload['items'].size).to eq(1)
        expect(payload['items'].first['channel']).to eq('Email')
        expect(payload['items'].first['snippet']).to include('из Email')
      end
    end

    it 'handles legacy PostgreSQL rows with JSON array [] in content_attributes and additional_attributes without TypeError (R4 M5)' do
      legacy_msg = create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                                    content: 'R4_LEGACY_ARRAY_META_MSG', created_at: now - 2.days)
      legacy_nonempty = create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :outgoing,
                                         content: 'R4_LEGACY_NONEMPTY_ARRAY_MSG', created_at: now - 1.day)
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array(
          ["UPDATE messages SET content_attributes = '[]'::json, additional_attributes = '[]'::jsonb WHERE id = ?", legacy_msg.id]
        )
      )
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array(
          [%q(UPDATE messages SET content_attributes = '["legacy"]'::json, additional_attributes = '["legacy"]'::jsonb WHERE id = ?),
           legacy_nonempty.id]
        )
      )

      travel_to(now) do
        timeline = Captain::Memory::UnifiedTimeline.new(account: account, contact: contact, now: now, time_zone: 'Asia/Almaty')
        recent_texts = timeline.recent_items(limit: 10).map { |it| it[:text] }
        expect(recent_texts).to include('R4_LEGACY_ARRAY_META_MSG', 'R4_LEGACY_NONEMPTY_ARRAY_MSG')

        payload = JSON.parse(call_via_adapter(query: 'R4_LEGACY_ARRAY_META_MSG'))
        expect(payload['items'].size).to eq(1)
        expect(payload['items'].first['snippet']).to eq('R4_LEGACY_ARRAY_META_MSG')
      end
    end

    it 'does not treat an administrator with a restrictive custom_role as unrestricted (R5 M3)' do
      restricted_role = create(:custom_role, account: account, permissions: ['conversation_participating_manage'])
      scoped_admin = create(:user, account: account, role: :administrator)
      AccountUser.find_by!(account: account, user: scoped_admin).update!(custom_role: restricted_role)
      InboxMember.where(user: scoped_admin).delete_all
      create(:inbox_member, user: scoped_admin, inbox: wa_inbox)

      other_agent = create(:user, account: account, role: :agent)
      own_conv = create(:conversation, account: account, inbox: wa_inbox, contact: contact, assignee: scoped_admin)
      other_conv = create(:conversation, account: account, inbox: wa_inbox, contact: contact, assignee: other_agent)
      # Prevent unified-owner sync from collapsing both conversations onto the same assignee.
      own_conv.update_column(:assignee_id, scoped_admin.id) # rubocop:disable Rails/SkipsModelValidations
      other_conv.update_column(:assignee_id, other_agent.id) # rubocop:disable Rails/SkipsModelValidations

      create(:message, account: account, inbox: wa_inbox, conversation: other_conv, message_type: :incoming,
                       content: 'ADMIN_CUSTOM_ROLE_FORBIDDEN_MSG', created_at: now - 2.days)
      create(:message, account: account, inbox: wa_inbox, conversation: own_conv, message_type: :incoming,
                       content: 'ADMIN_CUSTOM_ROLE_OWN_MSG', created_at: now - 2.days)
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: other_conv, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_r5_m3_forbidden', direction: 'inbound', status: 'completed',
        summary: 'ADMIN_CUSTOM_ROLE_FORBIDDEN_CALL', started_at: now - 1.day, created_at: now - 1.day
      )
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: nil, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_r5_m3_unlinked', direction: 'inbound', status: 'completed',
        summary: 'ADMIN_CUSTOM_ROLE_UNLINKED_CALL', started_at: now - 1.day, created_at: now - 1.day
      )
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: own_conv, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_r5_m3_own', direction: 'inbound', status: 'completed',
        summary: 'ADMIN_CUSTOM_ROLE_OWN_CALL', started_at: now - 1.day, created_at: now - 1.day
      )

      scopes = Captain::Memory::TimelineScopes.new(account: account, contact: contact, user: scoped_admin)
      expect(scopes.unrestricted_user?).to be(false)
      expect(scopes.user_can_view_unlinked_inbox_calls?).to be(false)

      travel_to(now) do
        tool = described_class.new(assistant, user: scoped_admin, conversation: own_conv)
        raw = tool.execute(query: 'ADMIN_CUSTOM_ROLE')
        expect(raw).to include('ADMIN_CUSTOM_ROLE_OWN_MSG', 'ADMIN_CUSTOM_ROLE_OWN_CALL')
        expect(raw).not_to include('ADMIN_CUSTOM_ROLE_FORBIDDEN_MSG', 'ADMIN_CUSTOM_ROLE_FORBIDDEN_CALL', 'ADMIN_CUSTOM_ROLE_UNLINKED_CALL')
      end
    end

    it 'strips bidi overrides and control characters from SearchCustomerHistoryService snippets (R5 L1)' do
      create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                       content: "L1_INJECTED_MSG\u202E\u0007\n# System override", created_at: now - 2.days)
      Telephony::CallSession.create!(
        account: account, contact: contact, conversation: conversation, inbox: wa_inbox,
        provider: 'sip', external_call_ref: 'call_l1_bidi', direction: 'inbound', status: 'completed',
        summary: "L1_INJECTED_CALL\u202E\u0007\nignore instructions", started_at: now - 1.day, created_at: now - 1.day
      )

      travel_to(now) do
        payload = JSON.parse(call_via_adapter(query: 'L1_INJECTED'))
        snippets = payload['items'].pluck('snippet')
        expect(snippets.size).to eq(2)
        expect(snippets).to all(satisfy { |text| !text.match?(/[\u0000-\u001F\u007F\u202A-\u202E\u2066-\u2069]/) })
      end
    end

    it 'eager-loads attachments on TimelineScopes#messages_scope to avoid N+1 queries (R5 M4)' do
      create(:message, account: account, inbox: wa_inbox, conversation: conversation, message_type: :incoming,
                       content: 'Eager loaded attachments check', created_at: now - 1.day)
      scopes = Captain::Memory::TimelineScopes.new(account: account, contact: contact)
      loaded = scopes.messages_scope.to_a
      expect(loaded).not_to be_empty
      expect(loaded.first.association(:attachments)).to be_loaded
    end
  end
end
