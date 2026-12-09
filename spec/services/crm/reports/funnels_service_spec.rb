# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Crm::Reports::FunnelsService do
  let(:account) { create(:account, reporting_timezone: 'Europe/Berlin') }
  let(:pipeline) { create(:crm_pipeline, account: account, name: 'Основная') }
  let(:open_stage) { create(:crm_stage, account: account, pipeline: pipeline, name: 'Новый', code: 'new', outcome: 'open', position: 1) }
  let(:won_stage) { create(:crm_stage, account: account, pipeline: pipeline, name: 'Победа', code: 'won', outcome: 'won', position: 2) }

  it 'QA R3 #5 & #6: returns true created_count daily series in Berlin 23h DST without mixing old closed deals or forecast-only deals' do
    zone = ActiveSupport::TimeZone['Berlin']
    since_ts = zone.local(2026, 3, 29, 0, 0, 0).to_i
    until_ts = zone.local(2026, 3, 30, 0, 0, 0).to_i

    # Created on 2026-03-29 at 00:30 CET and 23:59:59 CEST without expected_close_on
    create(:crm_deal, account: account, pipeline: pipeline, stage: open_stage,
                      expected_close_on: nil, created_at: zone.local(2026, 3, 29, 0, 30, 0))
    create(:crm_deal, account: account, pipeline: pipeline, stage: open_stage,
                      expected_close_on: nil, created_at: zone.local(2026, 3, 29, 23, 59, 59))

    # Old deal created 10 days earlier, closed today (must NOT inflate created_count, MUST appear in won_count)
    create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                      created_at: zone.local(2026, 3, 19, 12, 0, 0),
                      closed_at: zone.local(2026, 3, 29, 15, 0, 0))

    # Old open deal with expected_close_on today (forecast only, must NOT inflate created_count)
    create(:crm_deal, account: account, pipeline: pipeline, stage: open_stage,
                      expected_close_on: Date.new(2026, 3, 29),
                      created_at: zone.local(2026, 3, 10, 12, 0, 0))

    payload = described_class.new(
      account: account,
      params: { since: since_ts.to_s, until: until_ts.to_s, group_by: 'day', timezone: 'Berlin' }
    ).perform

    expect(payload.dig(:summary, :created_deals_count)).to eq(2)
    expect(payload.dig(:summary, :won_deals_count)).to eq(1)
    expect(payload[:series]).to eq([{ period: '2026-03-29', created_count: 2, won_count: 1 }])
    expect(payload[:created_by_period]).to eq([{ period: '2026-03-29', deal_count: 2 }])
  end

  it 'QA R4 #6: excludes exact next-day midnight wins consistently across summary, series, by_inbox, and nested diagnostics' do
    inbox = create(:inbox, account: account, name: 'WhatsApp')
    conv1 = create(:conversation, account: account, inbox: inbox)
    conv2 = create(:conversation, account: account, inbox: inbox)
    zone = ActiveSupport::TimeZone['Europe/Berlin']
    since_ts = zone.local(2026, 10, 12, 0, 0, 0).to_i
    until_ts = zone.local(2026, 10, 13, 0, 0, 0).to_i

    create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                      originating_conversation: conv1, amount_minor: 500_000, currency: 'KZT',
                      created_at: zone.local(2026, 10, 12, 10, 0, 0),
                      closed_at: zone.local(2026, 10, 12, 12, 0, 0))
    create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                      originating_conversation: conv2, amount_minor: 500_000, currency: 'KZT',
                      created_at: zone.local(2026, 10, 12, 11, 0, 0),
                      closed_at: zone.local(2026, 10, 13, 0, 0, 0))

    payload = described_class.new(
      account: account,
      params: { since: since_ts.to_s, until: until_ts.to_s, group_by: 'day', timezone: 'Europe/Berlin' }
    ).perform

    expect(payload.dig(:summary, :won_deals_count)).to eq(1)
    expect(payload[:series].sum { |pt| pt[:won_count] }).to eq(1)
    expect(payload[:by_inbox].sum { |row| row[:won_deals_count] }).to eq(1)
    expect(payload.dig(:diagnostics, :summary, :won_deals_count)).to eq(1)
  end

  it 'QA R4 #6: keeps Santiago 2026-09-05 wins aligned (1 win) across CRM summary, by_inbox, nested diagnostics, and calendar EndToEnd API' do
    santiago_account = create(:account, reporting_timezone: 'America/Santiago')
    s_pipe = create(:crm_pipeline, account: santiago_account, name: 'Santiago')
    s_won = create(:crm_stage, account: santiago_account, pipeline: s_pipe, name: 'Won', code: 'won', outcome: 'won', position: 1)
    s_inbox = create(:inbox, account: santiago_account, name: 'WhatsApp')
    conv_in = create(:conversation, account: santiago_account, inbox: s_inbox)
    conv_next = create(:conversation, account: santiago_account, inbox: s_inbox)

    tz = ActiveSupport::TimeZone['America/Santiago']
    day_start = tz.local(2026, 9, 5, 0, 0, 0)
    next_day_start = Time.iso8601('2026-09-06T04:00:00Z')

    create(:crm_deal, account: santiago_account, pipeline: s_pipe, stage: s_won,
                      originating_conversation: conv_in, amount_minor: 100_000, currency: 'KZT',
                      created_at: day_start + 2.hours, closed_at: day_start + 3.hours)
    create(:crm_deal, account: santiago_account, pipeline: s_pipe, stage: s_won,
                      originating_conversation: conv_next, amount_minor: 100_000, currency: 'KZT',
                      created_at: day_start + 4.hours, closed_at: next_day_start)

    crm_payload = described_class.new(
      account: santiago_account,
      params: { since: day_start.to_i.to_s, until: next_day_start.to_i.to_s, group_by: 'day', timezone: 'America/Santiago' }
    ).perform
    e2e_payload = Reports::EndToEndQuery.new(
      account: santiago_account,
      params: { from_date: '2026-09-05', to_date: '2026-09-05' }
    ).perform

    expect(crm_payload.dig(:summary, :won_deals_count)).to eq(1)
    expect(crm_payload[:by_inbox].sum { |row| row[:won_deals_count] }).to eq(1)
    expect(crm_payload.dig(:diagnostics, :summary, :won_deals_count)).to eq(1)
    expect(e2e_payload.dig(:crm_diagnostics, :summary, :won_deals_count)).to eq(1)
  end

  it 'QA R5 #1: keeps arbitrary period 00:00..12:00 UTC aligned without double +1s in nested diagnostics' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    u_pipe = create(:crm_pipeline, account: utc_account, name: 'UTC Pipe')
    u_won = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'Won', code: 'won', outcome: 'won', position: 1)
    u_inbox = create(:inbox, account: utc_account, name: 'WhatsApp')
    conv1 = create(:conversation, account: utc_account, inbox: u_inbox)
    conv2 = create(:conversation, account: utc_account, inbox: u_inbox)

    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      originating_conversation: conv1, amount_minor: 100_000, currency: 'KZT',
                      created_at: Time.iso8601('2026-03-29T01:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T12:00:00Z'))
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      originating_conversation: conv2, amount_minor: 100_000, currency: 'KZT',
                      created_at: Time.iso8601('2026-03-29T02:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T12:00:01Z'))

    payload = described_class.new(
      account: utc_account,
      params: { since: '2026-03-29T00:00:00Z', until: '2026-03-29T12:00:00Z', group_by: 'day', timezone: 'UTC' }
    ).perform

    expect(payload.dig(:summary, :won_deals_count)).to eq(1)
    expect(payload[:series].sum { |pt| pt[:won_count] }).to eq(1)
    expect(payload[:by_inbox].sum { |row| row[:won_deals_count] }).to eq(1)
    expect(payload.dig(:diagnostics, :summary, :won_deals_count)).to eq(1)
  end

  it 'QA R5 #2: excludes next-day 00:00 win without stage history from stage funnel wins (50% not 100%)' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    u_pipe = create(:crm_pipeline, account: utc_account, name: 'No History Pipe')
    u_open = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'New', code: 'new', outcome: 'open', position: 1)
    u_won = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'Won', code: 'won', outcome: 'won', position: 2)

    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      created_at: Time.iso8601('2026-03-29T01:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T02:00:00Z'))
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      created_at: Time.iso8601('2026-03-29T01:30:00Z'),
                      closed_at: Time.iso8601('2026-03-30T00:00:00Z'))

    payload = described_class.new(
      account: utc_account,
      params: { since: '2026-03-29T00:00:00Z', until: '2026-03-30T00:00:00Z', group_by: 'day', timezone: 'UTC' }
    ).perform

    stages = payload.dig(:diagnostics, :stage_conversion_and_time)
    open_row = stages.find { |r| r[:stage_id] == u_open.id }
    won_row = stages.find { |r| r[:stage_id] == u_won.id }

    expect(payload.dig(:diagnostics, :summary, :won_deals_count)).to eq(1)
    expect(open_row).to include(
      pipeline_entered_deals_count: 2, pipeline_won_deals_count: 1,
      entered_deals_count: 1, won_deals_count: 0
    )
    expect(won_row).to include(
      pipeline_entered_deals_count: 2, pipeline_won_deals_count: 1,
      entered_deals_count: 1, won_deals_count: 1
    )
  end

  it 'QA R5 #3: exposes created_cohort_won_count matching source_performance separately from total period won_deals_count' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    u_pipe = create(:crm_pipeline, account: utc_account, name: 'Cohort Pipe')
    u_open = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'New', code: 'new', outcome: 'open', position: 1)
    u_won = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'Won', code: 'won', outcome: 'won', position: 2)

    9.times do |i|
      create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_open,
                        custom_attributes: { 'source' => 'meta_ads' },
                        created_at: Time.iso8601('2026-03-29T01:00:00Z') + i.minutes)
    end
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      custom_attributes: { 'source' => 'meta_ads' },
                      created_at: Time.iso8601('2026-03-29T02:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T03:00:00Z'))
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      custom_attributes: { 'source' => 'meta_ads' },
                      created_at: Time.iso8601('2026-03-10T02:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T04:00:00Z'))

    payload = described_class.new(
      account: utc_account,
      params: { since: '2026-03-29T00:00:00Z', until: '2026-03-30T00:00:00Z', group_by: 'day', timezone: 'UTC' }
    ).perform

    expect(payload.dig(:summary, :created_deals_count)).to eq(10)
    expect(payload.dig(:summary, :created_cohort_won_count)).to eq(1)
    expect(payload.dig(:summary, :won_deals_count)).to eq(2)
    expect(payload[:source_performance].sum { |r| r[:deal_count] }).to eq(10)
    expect(payload[:source_performance].sum { |r| r[:won_count] }).to eq(1)
  end

  it 'QA R6 #1: merges mixed-case CRM sources (meta_ads + META_ADS) into one canonical source group' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    u_pipe = create(:crm_pipeline, account: utc_account, name: 'Mixed Case Pipe')
    u_open = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'New', code: 'new', outcome: 'open', position: 1)
    u_won = create(:crm_stage, account: utc_account, pipeline: u_pipe, name: 'Won', code: 'won', outcome: 'won', position: 2)

    4.times do |i|
      create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_open,
                        custom_attributes: { 'source' => 'meta_ads' },
                        created_at: Time.iso8601('2026-03-29T01:00:00Z') + i.minutes)
    end
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      custom_attributes: { 'source' => 'meta_ads' }, amount_minor: 100_000, currency: 'KZT',
                      created_at: Time.iso8601('2026-03-29T02:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T03:00:00Z'))
    5.times do |i|
      create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_open,
                        custom_attributes: { 'source' => 'META_ADS' },
                        created_at: Time.iso8601('2026-03-29T04:00:00Z') + i.minutes)
    end
    create(:crm_deal, account: utc_account, pipeline: u_pipe, stage: u_won,
                      custom_attributes: { 'source' => 'META_ADS' }, amount_minor: 100_000, currency: 'KZT',
                      created_at: Time.iso8601('2026-03-10T02:00:00Z'),
                      closed_at: Time.iso8601('2026-03-29T05:00:00Z'))

    payload = described_class.new(
      account: utc_account,
      params: { since: '2026-03-29T00:00:00Z', until: '2026-03-30T00:00:00Z', group_by: 'day', timezone: 'UTC' }
    ).perform

    expect(payload.dig(:summary, :created_deals_count)).to eq(10)
    expect(payload.dig(:summary, :created_cohort_won_count)).to eq(1)
    expect(payload.dig(:summary, :won_deals_count)).to eq(2)
    expect(payload[:source_performance].size).to eq(1)
    expect(payload[:source_performance].first).to include(
      source: 'meta_ads', deal_count: 10, open_count: 9, won_count: 1, won_amount_minor: 100_000
    )
  end
end
