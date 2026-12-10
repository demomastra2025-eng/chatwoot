require 'rails_helper'

RSpec.describe Reports::DailyResponseQuery do
  let(:account) { create(:account, settings: { 'timezone' => 'Asia/Almaty' }) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account) }

  describe '#perform' do
    it 'calculates daily totals, same-day answered counts, and average response/wait times' do
      day_one = Time.find_zone('Asia/Almaty').local(2026, 4, 10, 11, 0, 0)
      day_two = Time.find_zone('Asia/Almaty').local(2026, 4, 11, 14, 0, 0)

      conv_answered = travel_to(day_one) do
        create(:conversation, account: account, inbox: inbox, contact: contact)
      end
      travel_to(day_one + 5.minutes) do
        create(:conversation, account: account, inbox: inbox, contact: contact)
      end

      ReportingEvent.create!(
        account: account,
        inbox: inbox,
        conversation: conv_answered,
        name: 'first_response',
        value: 180,
        event_start_time: day_one,
        event_end_time: day_one + 3.minutes,
        created_at: day_one + 3.minutes,
        updated_at: day_one + 3.minutes
      )

      ReportingEvent.create!(
        account: account,
        inbox: inbox,
        conversation: conv_answered,
        name: 'reply_time',
        value: 420,
        event_start_time: day_one + 10.minutes,
        event_end_time: day_one + 17.minutes,
        created_at: day_one + 17.minutes,
        updated_at: day_one + 17.minutes
      )

      travel_to(day_two) do
        create(:conversation, account: account, inbox: inbox, contact: contact)
      end

      result = described_class.new(
        account: account,
        params: { from_date: '2026-04-10', to_date: '2026-04-11' }
      ).perform

      expect(result[:summary]).to eq(
        days: 2,
        total: 3,
        answered: 1,
        unanswered: 2,
        answered_share_percent: 33.3,
        avg_first_response_seconds: 180,
        avg_reply_wait_seconds: 420
      )

      expect(result[:rows].size).to eq(2)
      first_row = result[:rows].first
      expect(first_row[:date]).to eq('2026-04-10')
      expect(first_row[:total]).to eq(2)
      expect(first_row[:answered]).to eq(1)
      expect(first_row[:unanswered]).to eq(1)
      expect(first_row[:answered_share_percent]).to eq(50.0)
      expect(first_row[:avg_first_response_seconds]).to eq(180)
      expect(first_row[:avg_reply_wait_seconds]).to eq(420)
    end

    it 'isolates daily response metrics strictly to the selected inbox_id' do
      inbox_b = create(:inbox, account: account, name: 'Instagram')
      day_one = Time.utc(2026, 4, 10, 9, 0, 0)
      conv_a = nil
      conv_b = nil
      travel_to(day_one) do
        conv_a = create(:conversation, account: account, inbox: inbox, contact: contact)
        conv_b = create(:conversation, account: account, inbox: inbox_b, contact: contact)
        create(:conversation, account: account, inbox: inbox_b, contact: contact)
      end

      ReportingEvent.create!(
        account: account, inbox: inbox, conversation: conv_a, name: 'first_response',
        value: 120, event_start_time: day_one, event_end_time: day_one + 2.minutes,
        created_at: day_one + 2.minutes, updated_at: day_one + 2.minutes
      )
      ReportingEvent.create!(
        account: account, inbox: inbox_b, conversation: conv_b, name: 'first_response',
        value: 600, event_start_time: day_one, event_end_time: day_one + 10.minutes,
        created_at: day_one + 10.minutes, updated_at: day_one + 10.minutes
      )
      ReportingEvent.create!(
        account: account, inbox: inbox_b, conversation: conv_b, name: 'reply_time',
        value: 900, event_start_time: day_one, event_end_time: day_one + 15.minutes,
        created_at: day_one + 15.minutes, updated_at: day_one + 15.minutes
      )

      res_a = described_class.new(account: account, params: { from_date: '2026-04-10', to_date: '2026-04-10', inbox_id: inbox.id }).perform
      res_b = described_class.new(account: account, params: { from_date: '2026-04-10', to_date: '2026-04-10', inbox_id: inbox_b.id }).perform

      expect(res_a[:summary]).to include(total: 1, answered: 1, unanswered: 0, avg_first_response_seconds: 120, avg_reply_wait_seconds: nil)
      expect(res_b[:summary]).to include(total: 2, answered: 1, unanswered: 1, avg_first_response_seconds: 600, avg_reply_wait_seconds: 900)
    end
  end

  it 'QA R3 #7: counts a fast post-midnight reply (23:59 -> 00:01, 120s) within the selected period as answered' do
    berlin_account = create(:account, settings: { 'timezone' => 'Europe/Berlin' })
    berlin_inbox = create(:inbox, account: berlin_account)
    berlin_contact = create(:contact, account: berlin_account)
    zone = Time.find_zone('Europe/Berlin')

    opened_at = zone.local(2026, 3, 29, 23, 59, 0)
    replied_at = zone.local(2026, 3, 30, 0, 1, 0)

    conv = travel_to(opened_at) do
      create(:conversation, account: berlin_account, inbox: berlin_inbox, contact: berlin_contact)
    end

    ReportingEvent.create!(
      account: berlin_account, inbox: berlin_inbox, conversation: conv,
      name: 'first_response', value: 120,
      event_start_time: opened_at, event_end_time: replied_at,
      created_at: replied_at, updated_at: replied_at
    )

    result = described_class.new(
      account: berlin_account,
      params: { from_date: '2026-03-29', to_date: '2026-03-30' }
    ).perform

    expect(result[:summary]).to include(total: 1, answered: 1, unanswered: 0, avg_first_response_seconds: 120)
    day_one_row = result[:rows].find { |r| r[:date] == '2026-03-29' }
    expect(day_one_row).to include(total: 1, answered: 1, unanswered: 0, avg_first_response_seconds: 120)
  end

  describe 'business_hours support' do
    let(:zone) { Time.find_zone('Asia/Almaty') }
    let(:day_one) { zone.local(2026, 4, 13, 11, 0, 0) }

    it 'uses value_in_business_hours when configured and falls back safely to value for legacy nil rows' do
      account.update!(
        workspace_timezone: 'Asia/Almaty',
        workspace_working_hours: AccountWorkspaceWorkingHours::DEFAULT_SCHEDULE
      )

      conv_one = travel_to(day_one) { create(:conversation, account: account, inbox: inbox, contact: contact) }
      conv_two = travel_to(day_one + 1.minute) { create(:conversation, account: account, inbox: inbox, contact: contact) }

      ReportingEvent.create!(
        account: account, inbox: inbox, conversation: conv_one, name: 'first_response',
        value: 3600, value_in_business_hours: 0.0,
        event_start_time: day_one, event_end_time: day_one + 1.hour,
        created_at: day_one + 1.hour, updated_at: day_one + 1.hour
      )
      ReportingEvent.create!(
        account: account, inbox: inbox, conversation: conv_two, name: 'first_response',
        value: 600, value_in_business_hours: nil,
        event_start_time: day_one + 1.minute, event_end_time: day_one + 11.minutes,
        created_at: day_one + 11.minutes, updated_at: day_one + 11.minutes
      )
      ReportingEvent.create!(
        account: account, inbox: inbox, conversation: conv_one, name: 'reply_time',
        value: 7200, value_in_business_hours: 120,
        event_start_time: day_one + 2.hours, event_end_time: day_one + 4.hours,
        created_at: day_one + 4.hours, updated_at: day_one + 4.hours
      )

      raw_result = described_class.new(
        account: account,
        params: { from_date: '2026-04-13', to_date: '2026-04-13', business_hours: false }
      ).perform
      expect(raw_result[:summary]).to include(avg_first_response_seconds: 2100, avg_reply_wait_seconds: 7200)

      bh_result = described_class.new(
        account: account,
        params: { from_date: '2026-04-13', to_date: '2026-04-13', business_hours: 'true' }
      ).perform
      # (0.0 + 600 fallback) / 2 = 300; reply_time = 120
      expect(bh_result[:summary]).to include(avg_first_response_seconds: 300, avg_reply_wait_seconds: 120)
      expect(bh_result[:rows].first).to include(avg_first_response_seconds: 300, avg_reply_wait_seconds: 120)
    end

    it 'falls back to raw value when workspace working hours are not configured' do
      conv = travel_to(day_one) { create(:conversation, account: account, inbox: inbox, contact: contact) }
      ReportingEvent.create!(
        account: account, inbox: inbox, conversation: conv, name: 'first_response',
        value: 3600, value_in_business_hours: 60,
        event_start_time: day_one, event_end_time: day_one + 1.hour,
        created_at: day_one + 1.hour, updated_at: day_one + 1.hour
      )

      result = described_class.new(
        account: account,
        params: { from_date: '2026-04-13', to_date: '2026-04-13', business_hours: true }
      ).perform
      expect(result[:summary]).to include(avg_first_response_seconds: 3600)
    end
  end
end
