require 'rails_helper'

RSpec.describe Scheduling::AvailableSlotSearchService do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 4, 19, 20)) { example.run } }

  let(:account) { create(:account) }
  let(:zone) { ActiveSupport::TimeZone['Asia/Almaty'] }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:resource) do
    create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                 custom_attributes: {
                                   'medelement_specialist_code' => 'specialist-1',
                                   'medelement_cabinets' => [{ 'companyCabinetCode' => 'cabinet-1' }]
                                 })
  end

  before do
    account.enable_features!('scheduling')
    hook
    Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(resource)
  end

  def day(date, status: 'confirmed', start_minute: 15 * 60, end_minute: 17 * 60, checked_at: Time.current)
    Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'specialist-1', date: date,
      status: status, source_checked_at: checked_at,
      windows: status == 'confirmed' ? [{ start_minute: start_minute, end_minute: end_minute }] : []
    )
  end

  def search(date, limit: 50)
    described_class.new(account: account, resource_ids: [resource.id],
                        from: zone.local(date.year, date.month, date.day, 9),
                        to: zone.local(date.year, date.month, date.day, 18),
                        duration_min: 30, limit: limit).perform
  end

  it 'finds afternoon windows from the table without requesting the provider' do
    day(Date.new(2026, 4, 20))
    expect(Integrations::Medelement::Client).not_to receive(:new)

    payload = search(Date.new(2026, 4, 20))

    expect(payload[:availability][:status]).to eq('fresh')
    expect(payload[:slots].first[:starts_at]).to eq(zone.local(2026, 4, 20, 15).iso8601)
    expect(payload[:slots].first[:medelement_cabinet_code]).to eq('cabinet-1')
  end

  describe 'checking one exact time' do
    let(:date) { Date.new(2026, 4, 20) }

    def check(hour, minute, ends: minute + 1)
      described_class.new(account: account, resource_ids: [resource.id], duration_min: 30,
                          from: zone.local(date.year, date.month, date.day, hour, minute),
                          to: zone.local(date.year, date.month, date.day, hour, ends)).perform
    end

    it 'finds a free time of the provider table with a one-minute window' do
      day(date)
      expect(Integrations::Medelement::Client).not_to receive(:new)

      payload = check(16, 0)

      expect(payload[:slots].pluck(:starts_at)).to eq([zone.local(2026, 4, 20, 16).iso8601])
      expect(payload[:slots].first[:ends_at]).to eq(zone.local(2026, 4, 20, 16, 30).iso8601)
      expect(payload[:availability][:status]).to eq('fresh')
    end

    it 'reports a taken time as no slot instead of offering the next start' do
      day(date)
      create(:scheduling_appointment, account: account, resource: resource,
                                      starts_at: zone.local(2026, 4, 20, 16), ends_at: zone.local(2026, 4, 20, 16, 30))

      expect(check(16, 0)[:slots]).to be_empty
    end

    it 'does not offer a time outside the provider hours' do
      day(date)

      expect(check(14, 0)[:slots]).to be_empty
    end
  end

  it 'uses provider hours on Sunday despite local rules, holiday, vacation and break' do
    date = Date.new(2026, 4, 26)
    day(date, start_minute: 10 * 60, end_minute: 12 * 60)
    create(:scheduling_holiday, account: account, date: date)
    create(:scheduling_time_off, account: account, resource: resource,
                                 starts_at: zone.local(2026, 4, 26, 10), ends_at: zone.local(2026, 4, 26, 11))
    expect(search(date)[:slots].first[:starts_at]).to eq(zone.local(2026, 4, 26, 10).iso8601)
  end

  it 'subtracts local and imported appointments, including completed visits' do
    date = Date.new(2026, 4, 20)
    day(date)
    create(:scheduling_appointment, account: account, resource: resource,
                                    starts_at: zone.local(2026, 4, 20, 15), ends_at: zone.local(2026, 4, 20, 15, 30))
    create(:scheduling_appointment, account: account, resource: resource, source: 'medelement', status: 'completed',
                                    starts_at: zone.local(2026, 4, 20, 15, 30), ends_at: zone.local(2026, 4, 20, 16))

    expect(search(date)[:slots].first[:starts_at]).to eq(zone.local(2026, 4, 20, 16).iso8601)
  end

  it 'does not offer an unconfirmed, missing or stale day' do
    date = Date.new(2026, 4, 20)
    day(date, status: 'empty_unconfirmed')
    expect(search(date)[:slots]).to be_empty
    expect(search(date)[:availability][:status]).to eq('degraded')

    missing_date = date + 1
    expect(search(missing_date)[:slots]).to be_empty
    stale_date = date + 2
    day(stale_date, checked_at: 17.hours.ago)
    expect(search(stale_date)[:slots]).to be_empty
  end

  it 'uses confirmed on-demand hours across the background cache boundary' do
    last_date = Date.new(2026, 7, 18)
    day(last_date, start_minute: 10 * 60, end_minute: 12 * 60)
    client = instance_double(Integrations::Medelement::Client, get_receptions: [])
    allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
    payload = (last_date..(last_date + 2)).to_h do |date|
      key = date.strftime('%d.%m.%Y')
      [key, { 'timetable' => [{ 'start' => "#{key} 10:00", 'end' => "#{key} 12:00", 'working' => true }] }]
    end
    allow(client).to receive(:timetable).and_return(payload)

    payload = described_class.new(account: account, resource_ids: [resource.id],
                                  from: zone.local(2026, 7, 18, 9), to: zone.local(2026, 7, 20, 9),
                                  duration_min: 30).perform

    expect(payload[:slots].pluck(:starts_at)).to include(zone.local(2026, 7, 18, 10).iso8601)
    expect(search(Date.new(2026, 7, 19))[:slots].pluck(:starts_at)).to include(zone.local(2026, 7, 19, 10).iso8601)
    expect(payload[:availability][:status]).to eq('fresh')
  end

  it 'does not list an unpublished specialist' do
    resource.update!(active: false, custom_attributes: resource.custom_attributes.merge('medelement_schedule_published' => false))
    expect { search(Date.new(2026, 4, 20)) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  describe 'stale near-horizon schedule recovery and degradation' do
    let(:today_date) { Date.new(2026, 4, 20) }

    before do
      day(today_date, checked_at: 6.hours.ago)
      day(today_date + 1, checked_at: 6.hours.ago)
      day(today_date + 2, checked_at: 2.hours.ago)
    end

    def multi_day_search(resource_ids: [resource.id])
      described_class.new(
        account: account, resource_ids: resource_ids,
        from: zone.local(2026, 4, 20, 9), to: zone.local(2026, 4, 22, 18), duration_min: 30, limit: 50
      ).perform
    end

    it 'recovers today and tomorrow slots via live refresh when MedElement responds' do
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_return(
        '20.04.2026' => {
          'specialistWorkingHours' => { 'start' => '20.04.2026 15:00', 'end' => '20.04.2026 16:00' },
          'timetable' => [{ 'start' => '20.04.2026 15:00', 'end' => '20.04.2026 16:00', 'working' => true }]
        },
        '21.04.2026' => {
          'specialistWorkingHours' => { 'start' => '21.04.2026 15:00', 'end' => '21.04.2026 16:00' },
          'timetable' => [{ 'start' => '21.04.2026 15:00', 'end' => '21.04.2026 16:00', 'working' => true }]
        }
      )

      payload = multi_day_search

      expect(payload[:availability][:status]).to eq('fresh')
      expect(payload[:slots].map { |slot| Time.iso8601(slot[:starts_at]).in_time_zone(zone).to_date }.uniq)
        .to eq([today_date, today_date + 1, today_date + 2])
    end

    it 'reports degraded availability instead of silently offering fresh slots from day +2 when live refresh fails' do
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_raise(Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429))

      payload = multi_day_search

      expect(payload[:availability][:status]).to eq('degraded')
      expect(payload[:slots].map { |slot| Time.iso8601(slot[:starts_at]).in_time_zone(zone).to_date }.uniq).to eq([today_date + 2])
    end

    it 'caps live near refreshes per search across multiple stale specialists' do
      extra_resources = (2..5).map do |idx|
        doc = create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                           custom_attributes: {
                                             'medelement_specialist_code' => "specialist-#{idx}",
                                             'medelement_cabinets' => [{ 'companyCabinetCode' => 'cabinet-1' }]
                                           })
        Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(doc)
        Integrations::Medelement::ScheduleDay.create!(
          account: account, hook: hook, resource: doc, specialist_code: "specialist-#{idx}", date: today_date,
          status: 'confirmed', source_checked_at: 6.hours.ago, windows: [{ start_minute: 15 * 60, end_minute: 17 * 60 }]
        )
        doc
      end
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_return(
        '20.04.2026' => {
          'specialistWorkingHours' => { 'start' => '20.04.2026 15:00', 'end' => '20.04.2026 16:00' },
          'timetable' => [{ 'start' => '20.04.2026 15:00', 'end' => '20.04.2026 16:00', 'working' => true }]
        },
        '21.04.2026' => {
          'specialistWorkingHours' => { 'start' => '21.04.2026 15:00', 'end' => '21.04.2026 16:00' },
          'timetable' => [{ 'start' => '21.04.2026 15:00', 'end' => '21.04.2026 16:00', 'working' => true }]
        }
      )

      allow(Integrations::Medelement::SchedulesSyncService).to receive(:live_refresh_cooling_down?).and_call_original

      payload = multi_day_search(resource_ids: [resource.id, *extra_resources.map(&:id)])

      expect(client).to have_received(:timetable).exactly(described_class::MAX_LIVE_NEAR_REFRESHES).times
      expect(Integrations::Medelement::SchedulesSyncService)
        .to have_received(:live_refresh_cooling_down?).exactly(described_class::MAX_LIVE_NEAR_REFRESHES).times
      expect(payload.dig(:availability, :resources).first[:verification_scope]).to eq('working_hours_only')
    end
  end
end
