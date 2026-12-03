require 'rails_helper'

RSpec.describe Telephony::CallTranscriptsExportService do
  let(:account) { create(:account) }
  let(:agent_binding) { create(:telephony_agent_binding, account: account) }
  let(:call) do
    create(:telephony_call_session, account: account, started_at: Time.zone.parse('2026-10-20 12:00'),
                                    agent_binding: agent_binding,
                                    metadata: { 'recording' => { 'transcription' => {
                                      'channels' => 2, 'summary' => 'Пациент записался.', 'outcome' => 'booked',
                                      'topics' => ['запись'], 'transcript_items' => [
                                        { 'speaker' => 'operator', 'speaker_label' => 'Сотрудник',
                                          'timestamp' => '00:02', 'text' => 'Добрый день' }
                                      ]
                                    } } })
  end

  it 'exports structured dialogue, outcome and filters the period' do
    call
    service = described_class.new(relation: account.telephony_call_sessions.strict_loading,
                                  since: '2026-10-20', until_at: '2026-10-21')

    expect(service.rows.first).to include('outcome' => 'booked', 'channels' => 2,
                                          'assignee_name' => agent_binding.user.name,
                                          'conversation_display_id' => call.conversation.display_id,
                                          'transcript' => '[00:02] Сотрудник: Добрый день')
    expect(CSV.parse(service.csv).first).to include('summary', 'topics', 'transcript')
    expect(described_class.new(relation: account.telephony_call_sessions,
                               since: '2026-10-22', until_at: '2026-10-23').rows).to be_empty
  end

  it 'maps caller/callee speaker roles accurately for outbound and inbound calls in JSON and CSV exports' do
    turns = [
      { 'speaker' => 'caller', 'start_sec' => 0, 'text' => 'Звоню из клиники' },
      { 'speaker' => 'callee', 'start_sec' => 3, 'text' => 'Алло, слушаю' }
    ]
    create(:telephony_call_session, account: account, direction: 'outbound',
                                    started_at: Time.zone.parse('2026-10-20 13:00'),
                                    metadata: { 'recording' => { 'transcription' => { 'transcript_items' => turns } } })
    create(:telephony_call_session, account: account, direction: 'inbound',
                                    started_at: Time.zone.parse('2026-10-20 14:00'),
                                    metadata: { 'recording' => { 'transcription' => { 'transcript_items' => turns } } })

    exported = described_class.new(relation: account.telephony_call_sessions, since: '2026-10-20', until_at: '2026-10-20').rows
    expected = [
      "[00:00] Сотрудник: Звоню из клиники\n[00:03] Клиент: Алло, слушаю",
      "[00:00] Клиент: Звоню из клиники\n[00:03] Сотрудник: Алло, слушаю"
    ]
    expect(exported.map { |r| r['transcript'] }).to eq(expected)
  end

  it 'sanitizes legacy raw JSON in summary, topics, and transcript across JSON rows and CSV export' do
    create(:telephony_call_session, account: account, direction: 'outbound',
                                    started_at: Time.zone.parse('2026-10-20 15:00'),
                                    metadata: { 'recording' => { 'transcription' => {
                                      'summary' => '{"segments":[]}',
                                      'topics' => ['консультация', '{"bad":1}'],
                                      'text' => '```json
{"segments":[{"broken":1'
                                    } } })

    service = described_class.new(relation: account.telephony_call_sessions, since: '2026-10-20', until_at: '2026-10-20')
    row = service.rows.first
    expect(row).to include('summary' => '', 'topics' => ['консультация'], 'transcript' => '')
    expect(service.csv).not_to include('segments')
  end

  it 'returns null for malformed recording and quality metadata' do
    call.update!(metadata: { 'recording' => { 'transcription' => { 'call_quality' => 'invalid' } } })
    service = described_class.new(relation: account.telephony_call_sessions,
                                  since: '2026-10-20', until_at: '2026-10-21')

    expect(service.rows.first).to include('call_quality' => nil)
    call.update!(metadata: { 'recording' => 'invalid' })
    expect(service.rows.first).to include('call_quality' => nil)
  end

  it 'omits details of associations from another workspace' do
    foreign_binding = create(:telephony_agent_binding)
    foreign_conversation = create(:conversation, account: foreign_binding.account)
    call.update!(agent_binding: foreign_binding, conversation: foreign_conversation)
    service = described_class.new(relation: account.telephony_call_sessions,
                                  since: '2026-10-20', until_at: '2026-10-21')

    expect(service.rows.first).to include('assignee_name' => nil, 'conversation_display_id' => nil)
  end

  it 'resolves a recorded answer, a claimed SIP profile and an outbound SIP starter consistently' do
    operator = agent_binding.user
    other_binding = create(:telephony_agent_binding, account: account)
    profile = create(:telephony_sip_profile, account: account, user: operator)
    answered = create_period_call(direction: 'inbound', answered_by: "user:#{operator.id}", agent_binding: other_binding)
    claimed = create_period_call(direction: 'inbound', metadata: { 'operator_claim' => { 'sip_profile_id' => profile.id.to_s } })
    outbound = create_period_call(metadata: { 'metadata' => { 'chatwoot_user_id' => operator.id } })
    outbound_profile = create_period_call(metadata: { 'operator_identity' => { 'sip_profile_id' => profile.id } })
    candidates_only = create_period_call(direction: 'inbound', metadata: { 'metadata' => { 'operator_candidate_user_ids' => [operator.id] } })

    expected = [answered, claimed, outbound, outbound_profile].map { |session| include('call_id' => session.id, 'assignee_name' => operator.name) }
    expect(period_export.rows).to contain_exactly(*expected, include('call_id' => candidates_only.id, 'assignee_name' => nil))
    expect(period_export(user_id: operator.id).rows).to match_array(expected)
    expect(period_export(user_id: other_binding.user_id).rows).to be_empty
  end

  it 'does not resolve a foreign operator or SIP profile' do
    foreign_profile = create(:telephony_sip_profile)
    claim = { 'user_id' => foreign_profile.user_id, 'user_name' => foreign_profile.user.name }
    direct = create_period_call(direction: 'inbound', metadata: { 'operator_claim' => claim })
    via_profile = create_period_call(metadata: { 'operator_identity' => { 'sip_profile_id' => foreign_profile.id } })

    expect(period_export.rows).to contain_exactly(
      include('call_id' => direct.id, 'assignee_name' => nil), include('call_id' => via_profile.id, 'assignee_name' => nil)
    )
    expect(period_export(user_id: foreign_profile.user_id).rows).to be_empty
  end

  it 'uses the same number of queries to filter one and eight SIP calls' do
    operator = agent_binding.user
    attributes = { direction: 'inbound', metadata: { 'operator_claim' => { 'user_id' => operator.id } } }
    create_period_call(**attributes)
    single = sql_queries_during { expect(period_export(user_id: operator.id).rows.size).to eq(1) }
    7.times { create_period_call(**attributes) }

    many = sql_queries_during { expect(period_export(user_id: operator.id).rows.size).to eq(8) }

    expect(many.size).to eq(single.size)
  end

  context 'with a saved Binotel call' do
    let(:binotel_attributes) do
      conversation = create(:conversation, account: account)
      number_binding = create(:telephony_number_binding, account: account, inbox: conversation.inbox)
      {
        conversation: conversation, number_binding: number_binding, provider: 'binotel', direction: 'inbound', status: 'completed',
        answered_at: Time.zone.parse('2026-10-20 12:01'),
        metadata: { 'metadata' => { 'binotel_internal_number' => '801', 'binotel_disposition' => 'ANSWER' } }
      }
    end
    let(:binotel_call) { create_period_call(**binotel_attributes) }

    it 'ignores the same extension in other inboxes and accounts' do
      binotel_call
      other_inbox_profile = create(:telephony_sip_profile, account: account, internal_extension: '801')
      other_account_profile = create(:telephony_sip_profile, internal_extension: '801')

      expect(period_export.rows).to contain_exactly(include('call_id' => binotel_call.id, 'assignee_name' => nil))
      expect(period_export(user_id: other_inbox_profile.user_id).rows).to be_empty
      expect(period_export(user_id: other_account_profile.user_id).rows).to be_empty
    end

    it 'leaves the operator unknown when multiple profiles match in the call inbox' do
      first_profile = create(:telephony_sip_profile, account: account, inbox: binotel_call.inbox, internal_extension: '801')
      second_profile = create(:telephony_sip_profile, account: account, inbox: binotel_call.inbox)
      # Simulate ambiguous legacy profiles without removing the current unique index.
      profiles = Telephony::SipProfile.where(id: [first_profile.id, second_profile.id])
                                      .select(:id, :account_id, :inbox_id, :user_id, :profile_kind, "'801' AS internal_extension")
      relation = account.telephony_call_sessions.with(telephony_sip_profiles: profiles)
      service = described_class.new(relation: relation, since: '2026-10-20', until_at: '2026-10-21')

      expect(service.rows).to contain_exactly(include('call_id' => binotel_call.id, 'assignee_name' => nil))
    end

    it 'requires a confirmed Binotel answer for extension attribution' do
      profile = create(:telephony_sip_profile, account: account, inbox: binotel_call.inbox, internal_extension: '801')
      without_answer = create_period_call(**binotel_attributes, answered_at: nil)
      missed_metadata = { 'metadata' => { 'binotel_internal_number' => '801', 'binotel_disposition' => 'NOANSWER' } }
      binotel_call.update!(metadata: missed_metadata)

      expect(period_export.rows).to contain_exactly(
        include('call_id' => binotel_call.id, 'assignee_name' => nil), include('call_id' => without_answer.id, 'assignee_name' => nil)
      )
      expect(period_export(user_id: profile.user_id).rows).to be_empty
    end

    it 'uses the same number of queries to filter one and eight Binotel calls' do
      profile = create(:telephony_sip_profile, account: account, inbox: binotel_call.inbox, internal_extension: '801')
      create(:telephony_sip_profile, account: account, internal_extension: '801', agent_aor: nil)
      single = sql_queries_during { expect(period_export(user_id: profile.user_id).rows.size).to eq(1) }
      7.times { create_period_call(**binotel_attributes) }

      many = sql_queries_during { expect(period_export(user_id: profile.user_id).rows.size).to eq(8) }

      expect(many.size).to eq(single.size)
    end
  end

  it 'rejects impossible dates in both boundaries, including dates with a time and offset' do
    expect do
      described_class.new(relation: account.telephony_call_sessions, since: '2026-02-29T12:00:00+05:00', until_at: '2026-03-03')
    end.to raise_error(ArgumentError, /valid calendar date/)
    expect do
      described_class.new(relation: account.telephony_call_sessions, since: '2026-02-01', until_at: '2026-02-31')
    end.to raise_error(ArgumentError, /valid calendar date/)
  end

  def create_period_call(**attributes)
    create(:telephony_call_session, account: account, started_at: Time.zone.parse('2026-10-20 12:00'), **attributes)
  end

  def period_export(filters = {})
    described_class.new(relation: account.telephony_call_sessions.strict_loading,
                        since: '2026-10-20', until_at: '2026-10-21', filters: filters)
  end
end
