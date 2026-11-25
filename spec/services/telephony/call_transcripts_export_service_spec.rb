require 'rails_helper'

RSpec.describe Telephony::CallTranscriptsExportService do
  let(:account) { create(:account) }
  let(:call) do
    create(:telephony_call_session, account: account, started_at: Time.zone.parse('2026-10-20 12:00'),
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
    service = described_class.new(relation: account.telephony_call_sessions,
                                  since: '2026-10-20', until_at: '2026-10-21')

    expect(service.rows.first).to include('outcome' => 'booked', 'channels' => 2,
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
end
