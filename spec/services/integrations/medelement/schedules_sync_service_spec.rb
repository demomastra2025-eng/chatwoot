require 'rails_helper'

RSpec.describe Integrations::Medelement::SchedulesSyncService do
  let(:account) { create(:account) }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:configuration) { Integrations::Medelement::Configuration.new(hook: hook) }
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:now) { Time.zone.parse('2026-10-07 09:00:00 +0500') }
  let(:date) { now.in_time_zone(configuration.time_zone).to_date }
  let(:resource) { specialist(account, 'doctor-1', now) }

  before do
    account.enable_features!('scheduling')
    Redis::Alfred.delete("MEDELEMENT_SCHEDULES_RETRY::#{hook.id}")
    allow(Integrations::Medelement::ScheduleChangeTracker).to receive(:new).and_return(instance_double(
                                                                                         Integrations::Medelement::ScheduleChangeTracker, changes_for: {}
                                                                                       ))
  end

  def specialist(owner, code, seen_at, active: true)
    create(:scheduling_resource, account: owner, active: active, custom_attributes: {
             'medelement_specialist_code' => code,
             'medelement_last_seen_at' => seen_at.iso8601
           })
  end

  def answer(starts_on, ends_on)
    (starts_on..ends_on).to_h { |day| [day.strftime('%d.%m.%Y'), yield(day)] }
  end

  def working_day(day, rows = [working_row(day)])
    {
      'timetable' => rows,
      'clinicWorkingHours' => { 'start' => day.strftime('%d.%m.%Y 08:00'), 'end' => day.strftime('%d.%m.%Y 18:00') },
      'specialistWorkingHours' => {
        'start' => day.strftime('%d.%m.%Y 08:00'), 'end' => day.strftime('%d.%m.%Y 18:00'),
        'start_lunch' => '', 'end_lunch' => '', 'time_off' => []
      }
    }
  end

  def day_off
    { 'timetable' => [], 'specialistWorkingHours' => 'day off' }
  end

  def clinic_day_off
    { 'timetable' => [], 'clinicWorkingHours' => 'day off' }
  end

  def working_row(day, value: true)
    {
      'start' => day.strftime('%d.%m.%Y 09:00'),
      'end' => day.strftime('%d.%m.%Y 10:00'),
      'working' => value,
      'cabinetCode' => 'room-1',
      'type' => 'work'
    }
  end

  def sync(at: now)
    described_class.new(hook: hook, client: client, configuration: configuration, now: at).perform
  end

  def stub_timetable
    allow(client).to receive(:timetable) do |**options|
      if (options.fetch(:ends_on) - options.fetch(:starts_on)).to_i >= Integrations::Medelement::Client::MAX_TIMETABLE_DAYS
        raise Integrations::Medelement::Client::ApiError.new('Range exceeds seven days', status: 400)
      end

      yield(**options)
    end
  end

  it 'stores all 90 days through 13 requests of at most seven days' do
    resource
    requests = []
    stub_timetable do |starts_on:, ends_on:, **|
      requests << [starts_on, ends_on]
      answer(starts_on, ends_on) do |day|
        working_day(day, [true, 1, 'true', '1'].map { |value| working_row(day, value: value) })
      end
    end

    result = sync
    stored = Integrations::Medelement::ScheduleDay.where(account: account, hook: hook)

    expect(result).to include(created_count: 90, request_count: 13, unverified_count: 0, skipped_count: 0)
    expect(requests).to eq((0..12).map do |index|
      [date + (index * 7), [date + (index * 7) + 6, date + 89].min]
    end)
    expect(stored.count).to eq(90)
    expect(stored.find_by!(resource: resource, date: date).windows.map { |window| window['working'] }).to eq([true, 1, 'true', '1'])
    expect(stored.find_by!(resource: resource, date: date + 1).windows.first).to include(
      'start_minute' => 540, 'end_minute' => 600, 'cabinet_code' => 'room-1', 'type' => 'work'
    )
    expect(sync).to include(request_count: 0, skipped_count: 0)
  end

  it 'refreshes near, far and long days at their own intervals' do
    resource
    requested_dates = []
    stub_timetable do |starts_on:, ends_on:, **|
      requested_dates << [starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 241.minutes).iso8601))
    requested_dates.clear

    expect(sync(at: now + 241.minutes)).to include(request_count: 1, updated_count: 2)
    expect(requested_dates).to eq([[date, date + 1]])

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 13.hours).iso8601))
    requested_dates.clear
    expect(sync(at: now + 13.hours)).to include(request_count: 3, updated_count: 15)
    expect(requested_dates).to eq([[date, date + 6], [date + 7, date + 13], [date + 14, date + 14]])

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 25.hours).iso8601))
    requested_dates.clear
    expect(Integrations::Medelement::ScheduleDay.find_by(resource: resource, date: date + 90)).to be_nil
    expect(sync(at: now + 25.hours)).to include(request_count: 4, updated_count: 15, created_count: 1)
    expect(requested_dates.flat_map { |start_date, end_date| (start_date..end_date).to_a }.sort).to eq((date + 1..date + 15).to_a + [date + 90])
  end

  it 'refreshes a long-range day early when the reception delta changed that specialist and date' do
    resource
    requested = []
    stub_timetable do |starts_on:, ends_on:, **|
      requested << [starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    tracker = instance_double(Integrations::Medelement::ScheduleChangeTracker,
                              changes_for: { (date + 30).iso8601 => (now + 30.minutes).iso8601 })
    allow(Integrations::Medelement::ScheduleChangeTracker).to receive(:new).and_return(tracker)
    requested.clear

    expect(sync(at: now + 4.hours)).to include(request_count: 2, updated_count: 3)
    expect(requested).to eq([[date, date + 1], [date + 30, date + 30]])
  end

  it 'caps HTTP windows and leaves unrefreshed days due for later runs' do
    stub_const('Integrations::Medelement::SchedulesSyncService::REQUEST_CAP', 2)
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }

    expect(sync).to include(request_count: 2, created_count: 14, skipped_count: 76)
    expect(sync).to include(request_count: 2, created_count: 14, skipped_count: 62)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource).count).to eq(28)
  end

  it 'reads the total and first-fill window budgets from the environment' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }

    with_modified_env(MEDELEMENT_SCHEDULE_REQUEST_CAP: '1', MEDELEMENT_SCHEDULE_FIRST_FILL_CAP: '2') do
      expect(sync).to include(request_count: 1, created_count: 7)
    end
    with_modified_env(MEDELEMENT_SCHEDULE_REQUEST_CAP: '3', MEDELEMENT_SCHEDULE_FIRST_FILL_CAP: '1') do
      expect(sync).to include(request_count: 1, created_count: 7)
    end
  end

  it 'paces a 32-doctor first fill and continues on the next run without delaying near days' do
    doctors = Array.new(32) { |index| specialist(account, "doctor-#{index}", now) }
    requests = []
    stub_timetable do |specialist_code:, starts_on:, ends_on:, **|
      requests << [specialist_code, starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    expect(sync).to include(request_count: 40, created_count: 280, skipped_count: 2600)
    expect(requests.first(32).pluck(1, 2)).to all(eq([date, date + 6]))
    expect(doctors.all? do |doctor|
      Integrations::Medelement::ScheduleDay.exists?(resource: doctor, date: date + 1)
    end).to be(true)

    requests.clear
    expect(sync).to include(request_count: 40, created_count: 280, skipped_count: 2320)
    expect(requests.none? { |_code, starts_on, _ends_on| starts_on < date + 7 }).to be(true)

    doctors.each do |doctor|
      doctor.update!(custom_attributes: doctor.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    end
    requests.clear
    sync(at: now + 4.hours)
    expect(requests.first(32).pluck(1, 2)).to all(eq([date, date + 1]))
  end

  it 'stops this hook on a rate limit without attempting later windows' do
    resource
    requests = []
    stub_timetable do |starts_on:, ends_on:, **|
      requests << [starts_on, ends_on]
      raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429)
    end

    expect(sync).to include(request_count: 1, unverified_count: 7, skipped_count: 90)
    expect(requests).to eq([[date, date + 6]])
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource).count).to eq(7)
    expect(sync).to include(request_count: 1)
    expect(requests.last).to eq([date + 7, date + 13])
  end

  it 'stops the hook when the local budget refuses a window without marking days unverified or losing skipped_count' do
    resource
    confirmed_day = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', windows: [{ 'start_minute' => 540, 'end_minute' => 600, 'working' => true }],
      source_checked_at: now - 5.hours
    )
    requests = []
    stub_timetable do |starts_on:, ends_on:, **|
      requests << [starts_on, ends_on]
      raise Integrations::Medelement::Client::RateLimitedError.new(operation: 'timetable', retry_after_ms: 30_000)
    end

    expect(sync).to include(request_count: 1, unverified_count: 0, skipped_count: 90)
    expect(requests).to eq([[date, date]])
    expect(confirmed_day.reload).to have_attributes(status: 'confirmed', last_attempted_at: nil)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource, status: 'unverified').count).to eq(0)
  end

  it 'serves near windows before the oldest checked far window when capped' do
    other = specialist(account, 'doctor-2', now)
    resource
    requested = []
    stub_timetable do |specialist_code:, starts_on:, ends_on:, **|
      requested << [specialist_code, starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync
    Integrations::Medelement::ScheduleDay.where(resource: other, date: (date + 21)..(date + 27))
                                         .find_each { |day| day.update!(source_checked_at: now - 2.days) }
    [resource, other].each do |doctor|
      doctor.update!(custom_attributes: doctor.custom_attributes.merge('medelement_last_seen_at' => (now + 13.hours).iso8601))
    end
    stub_const('Integrations::Medelement::SchedulesSyncService::REQUEST_CAP', 3)
    requested.clear

    expect(sync(at: now + 13.hours)).to include(request_count: 3, skipped_count: 16)
    expect(requested.first(2).map { |_code, starts_on, _ends_on| starts_on }).to eq([date, date])
    expect(requested.last).to eq(['doctor-2', date + 21, date + 27])
  end

  it 'requests only due dates when they have gaps' do
    resource
    requested = []
    stub_timetable do |starts_on:, ends_on:, **|
      requested << [starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync
    Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date + 2, date + 5])
                                         .find_each { |day| day.update!(source_checked_at: nil) }
    requested.clear

    expect(sync).to include(request_count: 2, updated_count: 2)
    expect(requested).to eq([[date + 2, date + 2], [date + 5, date + 5]])
  end

  it 'continues after failing windows and doctors, then raises the first API error' do
    resource
    specialist(account, 'doctor-2', now)
    first_error = Integrations::Medelement::Client::ApiError.new('First failure', status: 503)
    second_error = Integrations::Medelement::Client::ApiError.new('Second failure', status: 503)
    stub_timetable do |specialist_code:, starts_on:, ends_on:, **|
      raise first_error if specialist_code == 'doctor-1' && starts_on == date + 7
      raise second_error if specialist_code == 'doctor-2' && starts_on == date + 14

      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    expect { sync }.to raise_error(Integrations::Medelement::Client::ApiError) do |error|
      expect(error).to equal(first_error)
    end
    expect(client).to have_received(:timetable).exactly(26).times
    days = Integrations::Medelement::ScheduleDay.where(account: account, hook: hook)
    expect(days.count).to eq(180)
    expect(days.where(status: 'unverified').count).to eq(14)
    expect(days.where(resource: resource, date: date + 7).first.source_checked_at).to be_nil
    expect(days.where(resource: resource, date: date + 14).first.source_checked_at).to eq(now)
  end

  it 'prunes only this hook\'s rows older than yesterday after a successful run' do
    resource
    other_account = create(:account)
    other_account.enable_features!('scheduling')
    other_resource = specialist(other_account, 'other-doctor', now)
    other_hook = create(:integrations_hook, :medelement, account: other_account)
    old = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date - 2
    )
    yesterday = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date - 1
    )
    foreign = Integrations::Medelement::ScheduleDay.create!(
      account: other_account, hook: other_hook, resource: other_resource, specialist_code: 'other-doctor', date: date - 2
    )
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }

    sync

    expect(Integrations::Medelement::ScheduleDay.exists?(old.id)).to be(false)
    expect(Integrations::Medelement::ScheduleDay.exists?(yesterday.id)).to be(true)
    expect(Integrations::Medelement::ScheduleDay.exists?(foreign.id)).to be(true)
  end

  it 'preserves old windows through a first empty answer and confirms only the second' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { day_off } }
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))

    sync(at: now + 4.hours)
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    expect(stored.reload).to have_attributes(status: 'empty_unconfirmed', consecutive_empty_count: 1)
    expect(stored.windows).not_to be_empty

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 8.hours).iso8601))
    sync(at: now + 8.hours)
    expect(stored.reload).to have_attributes(status: 'empty_confirmed', consecutive_empty_count: 2, windows: [])
  end

  it 'confirms a clinic day off after two reads using the existing empty-day rule' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { clinic_day_off } }

    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    expect(stored).to have_attributes(status: 'empty_unconfirmed', consecutive_empty_count: 1)

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    sync(at: now + 4.hours)
    expect(stored.reload).to have_attributes(status: 'empty_confirmed', consecutive_empty_count: 2, windows: [])
  end

  it 'treats a clinic day-off marker with working rows as a working day' do
    resource
    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) do |day|
        working_day(day).merge('clinicWorkingHours' => 'day off')
      end
    end

    sync
    expect(Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)).to have_attributes(status: 'confirmed')
  end

  it 'splits mixed range days and leaves empty-hours, reversed-hours and missing days unverified' do
    resource
    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync
    records = Integrations::Medelement::ScheduleDay.where(resource: resource, date: date..(date + 3))
    records.update_all(source_checked_at: now - 12.hours)
    prior = records.index_by(&:date).transform_values { |record| [record.windows, record.source_checked_at, record.raw_digest] }
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) do |day|
        case (day - date).to_i
        when 0 then day_off
        when 1 then working_day(day, [])
        when 2
          working_day(day).merge('specialistWorkingHours' => {
                                   'start' => day.strftime('%d.%m.%Y 08:00'), 'end' => day.strftime('%d.%m.%Y 00:00')
                                 })
        else working_day(day)
        end
      end.except((date + 3).strftime('%d.%m.%Y'))
    end

    expect(sync(at: now + 4.hours)).to include(request_count: 1, unverified_count: 3)
    expect(records.find_by!(date: date).reload).to have_attributes(status: 'empty_unconfirmed', consecutive_empty_count: 1)
    [date + 1, date + 2, date + 3].each do |day|
      saved = records.find_by!(date: day).reload
      expect(saved).to have_attributes(status: 'unverified', consecutive_empty_count: 1,
                                       windows: prior.fetch(day)[0], source_checked_at: prior.fetch(day)[1],
                                       raw_digest: prior.fetch(day)[2])
    end
  end

  it 'marks a partial answer unverified without changing the saved data or source timestamp' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    original_windows = stored.windows
    original_checked_at = stored.source_checked_at
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    stub_timetable { {} }

    expect(sync(at: now + 4.hours)).to include(unverified_count: 2, request_count: 1)
    expect(stored.reload).to have_attributes(status: 'unverified', windows: original_windows,
                                             source_checked_at: original_checked_at)

    stub_timetable { [] }
    expect(sync(at: now + 4.hours)).to include(unverified_count: 0, request_count: 0)
    expect(stored.reload).to have_attributes(status: 'unverified', windows: original_windows,
                                             source_checked_at: original_checked_at)
    expect(sync(at: now + 4.hours + 15.minutes)).to include(unverified_count: 2, request_count: 1)
    expect(stored.reload).to have_attributes(consecutive_empty_count: 2)
    expect(sync(at: now + 4.hours + 30.minutes)).to include(unverified_count: 0, request_count: 0)
  end

  it 'does not count a malformed working row as a day off' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    old_windows = stored.windows
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) { |day| working_day(day, [{ 'working' => true }]) }
    end

    sync(at: now + 4.hours)

    expect(stored.reload).to have_attributes(status: 'unverified', consecutive_empty_count: 1, windows: old_windows)

    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) { |day| working_day(day, [working_row(day, value: false)]) }
    end
    sync(at: now + 4.hours)
    expect(stored.reload).to have_attributes(status: 'unverified', consecutive_empty_count: 1, windows: old_windows)
  end

  it 'keeps saved windows on a provider error and lets the existing job retry the phase' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    old_windows = stored.windows
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    error = Integrations::Medelement::Client::ApiError.new('Provider unavailable', status: 503)
    stub_timetable { raise error }

    expect { sync(at: now + 4.hours) }.to raise_error(error)
    expect(stored.reload).to have_attributes(status: 'confirmed', windows: old_windows,
                                             source_checked_at: now, last_attempted_at: now + 4.hours)
  end

  [429, 500].each do |status|
    it "keeps a confirmed day and backs off after an API #{status} failure" do
      resource
      stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
      sync
      stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
      windows = stored.windows
      resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
      stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Unavailable', status: status) }

      status == 429 ? sync(at: now + 4.hours) : (expect { sync(at: now + 4.hours) }.to raise_error(Integrations::Medelement::Client::ApiError))
      expect(stored.reload).to have_attributes(status: 'confirmed', windows: windows, source_checked_at: now,
                                               last_attempted_at: now + 4.hours)
      expect(sync(at: now + 4.hours + 14.minutes)).to include(request_count: 0)

      stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
      expect(sync(at: now + 4.hours + 15.minutes)).to include(request_count: 1)
      expect(stored.reload).to have_attributes(status: 'confirmed', source_checked_at: now + 4.hours + 15.minutes)
    end
  end

  it 'keeps a confirmed empty day and its empty count after an API failure' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { clinic_day_off } }
    sync
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 4.hours).iso8601))
    sync(at: now + 4.hours)
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 8.hours).iso8601))
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Unavailable', status: 500) }

    expect { sync(at: now + 8.hours) }.to raise_error(Integrations::Medelement::Client::ApiError)
    expect(stored.reload).to have_attributes(status: 'empty_confirmed', consecutive_empty_count: 2,
                                             windows: [], source_checked_at: now + 4.hours,
                                             last_attempted_at: now + 8.hours)
  end

  it 'skips inactive, stale and foreign-account doctors' do
    active = resource
    specialist(account, 'inactive', now, active: false)
    specialist(account, 'stale', now - 2.hours)
    other_account = create(:account)
    other_account.enable_features!('scheduling')
    specialist(other_account, 'foreign', now)
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }

    expect(sync).to include(request_count: 13)
    expect(Integrations::Medelement::ScheduleDay.distinct.pluck(:resource_id)).to eq([active.id])
  end

  it 'uses retry_429: true for sync_near windows and retry_429: false for sync_far windows' do
    resource
    calls = []
    stub_timetable do |starts_on:, ends_on:, retry_429:, lane:, **|
      calls << [starts_on, ends_on, lane, retry_429]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    sync

    expect(calls.first).to eq([date, date + 6, :sync_near, true])
    expect(calls.drop(1)).to all(satisfy { |_s, _e, lane, retry_429| lane == :sync_far && retry_429 == false })
  end

  it 'stops before starting another window once the shared near wall-clock deadline expires' do
    resource
    specialist(account, 'doctor-2', now)
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    calls = []
    stub_timetable do |specialist_code:, starts_on:, ends_on:, **|
      calls << [specialist_code, starts_on]
      elapsed = 19.5
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    result = described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_deadline: deadline).perform

    expect(calls.size).to eq(1)
    expect(result[:request_count]).to eq(1)
    expect(result[:skipped_count]).to be_positive
  end

  it 'prevents stale or partial responses from overwriting a concurrently confirmed ScheduleDay' do
    day_row = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', source_checked_at: now - 6.hours, windows: [{ 'start_minute' => 540, 'end_minute' => 600 }]
    )
    concurrent_windows = [{ 'start_minute' => 600, 'end_minute' => 720 }]
    stub_timetable do |starts_on:, ends_on:, **|
      if starts_on == date
        day_row.update!(status: 'confirmed', source_checked_at: now + 1.second, windows: concurrent_windows)
        {}
      else
        answer(starts_on, ends_on) { |day| working_day(day) }
      end
    end

    sync

    expect(day_row.reload).to have_attributes(status: 'confirmed', windows: concurrent_windows, source_checked_at: now + 1.second)
  end

  it 'recovers from both RecordNotUnique and uniqueness RecordInvalid on concurrent ScheduleDay inserts' do
    fresh_windows = [{ 'start_minute' => 600, 'end_minute' => 720 }]
    winning_row = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', source_checked_at: now + 1.second, windows: fresh_windows
    )
    [ActiveRecord::RecordNotUnique.new('duplicate key'), :record_invalid].each do |conflict|
      missed_once = false
      allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
        relation = orig.call(*args)
        if missed_once
          relation
        else
          missed_once = true
          instance_double(ActiveRecord::Relation, find_by: nil)
        end
      end
      if conflict.is_a?(ActiveRecord::RecordNotUnique)
        raised_once = false
        allow(Integrations::Medelement::ScheduleDay).to receive(:new).and_wrap_original do |orig, *args, **kwargs|
          record = orig.call(*args, **kwargs)
          unless raised_once
            raised_once = true
            allow(record).to receive(:update!).and_raise(conflict)
          end
          record
        end
      end
      stub_timetable { {} }

      expect { sync }.not_to raise_error
      expect(winning_row.reload).to have_attributes(status: 'confirmed', windows: fresh_windows, source_checked_at: now + 1.second)
    end
  end

  it 'refreshes both near days at 10:15:00 after a 06:15:30 check despite 30s drift while preserving 4h freshness interval' do
    resource
    checked_at = Time.zone.parse('2026-10-07 06:15:30 +0500')
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => checked_at.iso8601))
    requested = []
    stub_timetable do |starts_on:, ends_on:, **|
      requested << [starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    sync(at: checked_at)

    early = Time.zone.parse('2026-10-07 09:00:00 +0500')
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => early.iso8601))
    requested.clear
    expect(sync(at: early)).to include(request_count: 0, updated_count: 0)

    next_run = Time.zone.parse('2026-10-07 10:15:00 +0500')
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => next_run.iso8601))
    expect(sync(at: next_run)).to include(request_count: 1, updated_count: 2)
    expect(requested).to eq([[date, date + 1]])
    expect(described_class.refresh_interval(0)).to eq(4.hours)
  end

  it 'counts skipped confirmed near days on 429 Retry-After and enqueues one deduplicated delayed retry' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    limiter = instance_double(Integrations::Medelement::RequestRateLimiter, active_pause_ms: 930_000)
    allow(Integrations::Medelement::RequestRateLimiter).to receive(:new).and_return(limiter)
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429) }

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    first = sync(at: later)
    second = sync(at: later + 16.minutes)

    expect(first).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    expect(second).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:args]).to eq([hook.id, nil, ['schedules']])
    expect(retry_jobs.first[:at]).to be >= Time.current.to_f + 930
  end

  it 'bounds DB persist by the shared near deadline, preserves outer lock_timeout, and enqueues one deduped retry' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    conn = Integrations::Medelement::ScheduleDay.connection

    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    stub_timetable do |starts_on:, ends_on:, **|
      elapsed = 10.4
      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_raise(ActiveRecord::LockWaitTimeout, 'lock timeout')

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    result = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform

    expect(result).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    expect(conn.select_value('SHOW lock_timeout')).to eq('1900ms')
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:args]).to eq([hook.id, nil, ['schedules']])

    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_call_original
    elapsed = 10.4
    ok = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform
    expect(ok).to include(request_count: 1, updated_count: 2, skipped_count: 0)
    expect(conn.select_value('SHOW lock_timeout')).to eq('1900ms')
  end

  it 'recomputes remaining DB timeout between locked read and write while preserving outer timeouts' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    conn = Integrations::Medelement::ScheduleDay.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")

    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    stub_timetable do |starts_on:, ends_on:, **|
      elapsed = 10.4
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    timeouts_before_read = []
    timeouts_before_write = []
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
      relation = orig.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_orig, **kwargs|
        timeouts_before_read << [conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]
        elapsed = 16.4
        record = find_orig.call(**kwargs)
        allow(record).to receive(:update!).and_wrap_original do |upd_orig, *uargs, **ukwargs|
          timeouts_before_write << [conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]
          upd_orig.call(*uargs, **ukwargs)
        end
        record
      end
      relation
    end

    ok = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform
    expect(ok).to include(request_count: 1, updated_count: 2, skipped_count: 0)
    expect(timeouts_before_read.first).to eq(%w[8600ms 8600ms])
    expect(timeouts_before_write.first).to eq(%w[2600ms 2600ms])
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end

  it 'aborts before the second SQL write when <= 100ms remain after locked read and preserves outer timeouts' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    conn = Integrations::Medelement::ScheduleDay.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")

    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    stub_timetable do |starts_on:, ends_on:, **|
      elapsed = 10.4
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    write_called = false
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
      relation = orig.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_orig, **kwargs|
        elapsed = 18.95
        record = find_orig.call(**kwargs)
        allow(record).to receive(:update!).and_wrap_original do |upd_orig, *uargs, **ukwargs|
          write_called = true
          upd_orig.call(*uargs, **ukwargs)
        end
        record
      end
      relation
    end

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    aborted = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform
    expect(aborted).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    expect(write_called).to be(false)
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end

  it 'counts skipped unconfirmed near days on 429 Retry-After 930s and refreshes both on the +935s retry' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date, date + 1]).find_each do |day|
      day.update!(status: 'unverified', consecutive_empty_count: 1, source_checked_at: nil, last_attempted_at: later - 20.minutes)
    end
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    limiter = instance_double(Integrations::Medelement::RequestRateLimiter, active_pause_ms: 930_000)
    allow(Integrations::Medelement::RequestRateLimiter).to receive(:new).and_return(limiter)
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429) }

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    rate_limited = sync(at: later)
    expect(rate_limited).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)

    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    recovered = sync(at: later + 935.seconds)
    expect(recovered).to include(request_count: 1, updated_count: 2, skipped_count: 0)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date, date + 1]).pluck(:status)).to eq(%w[confirmed confirmed])
  end

  it 'refreshes missed near days on the +3605s retry after a 429 Retry-After 3600s pause' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    limiter = instance_double(Integrations::Medelement::RequestRateLimiter, active_pause_ms: 3_600_000)
    allow(Integrations::Medelement::RequestRateLimiter).to receive(:new).and_return(limiter)
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429) }

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    rate_limited = sync(at: later)
    expect(rate_limited).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:at]).to be >= Time.current.to_f + 3600

    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    recovered = sync(at: later + 3605.seconds)
    expect(recovered).to include(request_count: 1, updated_count: 2, skipped_count: 0)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date, date + 1]).pluck(:source_checked_at))
      .to all(eq(later + 3605.seconds))
  end

  it 'counts each skipped day once when 429 is followed by PG write cancellation on two near days' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    conn = Integrations::Medelement::ScheduleDay.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429) }

    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { 12.0 })
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
      relation = orig.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_orig, **kwargs|
        record = find_orig.call(**kwargs)
        allow(record).to receive(:update!).and_raise(
          ActiveRecord::QueryCanceled, 'PG::QueryCanceled: ERROR: canceling statement due to statement timeout'
        )
        record
      end
      relation
    end

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    result = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform

    expect(result).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:args]).to eq([hook.id, nil, ['schedules']])
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end

  it 'preserves 429 retry delay after day-1 update and day-2 PG write cancellation so retry refreshes both days (M2)' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    later = now + 4.hours
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => later.iso8601))
    limiter = instance_double(Integrations::Medelement::RequestRateLimiter, active_pause_ms: 60_000)
    allow(Integrations::Medelement::RequestRateLimiter).to receive(:new).and_return(limiter)
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429) }

    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { 12.0 })
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
      relation = orig.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_orig, **kwargs|
        record = find_orig.call(**kwargs)
        if kwargs[:date] == date + 1
          allow(record).to receive(:update!).and_raise(
            ActiveRecord::QueryCanceled, 'PG::QueryCanceled: ERROR: canceling statement due to statement timeout'
          )
        end
        record
      end
      relation
    end

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    result = described_class.new(hook: hook, client: client, configuration: configuration, now: later, near_deadline: deadline).perform

    expect(result).to include(request_count: 1, updated_count: 0, skipped_count: 2)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:at]).to be >= Time.current.to_f + 900

    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_call_original
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    recovered = sync(at: later + 905.seconds)
    expect(recovered).to include(request_count: 1, updated_count: 2, skipped_count: 0)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date, date + 1]).pluck(:source_checked_at))
      .to all(eq(later + 905.seconds))
  end

  it 'upgrades a schedules-only retry to specialists+schedules without blocking and deduplicates covered narrower retries (R8 M2)' do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)

    service.send(:schedule_interrupted_retry!, Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429), phases: ['schedules'])
    service.schedule_followup_retry!(phases: %w[specialists schedules])
    service.schedule_followup_retry!(phases: ['schedules'])
    service.schedule_followup_retry!(phases: %w[specialists schedules])

    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.map { |job| job[:args] }).to eq(
      [[hook.id, nil, ['schedules']], [hook.id, nil, %w[specialists schedules]]]
    )
  end

  it 're-enqueues specialists+schedules after a second timeout when the earlier schedules-only retry still has TTL (R9 M1b)' do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    travel_to(now) do
      service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
      service.send(:schedule_interrupted_retry!, Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429), phases: ['schedules'])

      travel 61.seconds
      service.schedule_followup_retry!(phases: %w[specialists schedules])
      service.schedule_followup_retry!(phases: %w[specialists schedules])

      travel 300.seconds
      service.schedule_followup_retry!(phases: %w[specialists schedules])

      retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
      expect(retry_jobs.map { |job| job[:args] }).to eq(
        [[hook.id, nil, ['schedules']], [hook.id, nil, %w[specialists schedules]], [hook.id, nil, %w[specialists schedules]]]
      )
    end
  end

  it 'preserves confirmed retry coverage when an unconfirmed concurrent caller fails without clobbering (R9 M1a / R12 M1)' do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"

    expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(%w[needed schedules])
    service.send(:retry_state_op, key, 'confirm', 'specialists,schedules', 300)

    expect(service.send(:retry_state_op, key, 'check', 'specialists,schedules')).to eq(['covered'])
    expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(['covered'])
  end

  it 'stops far-only pass 2 at the shared near_deadline before extra HTTP or DB writes (R11 H1)' do
    clock_now = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 15.0, clock: -> { clock_now })
    # Pre-confirm near days so only far windows are selected (pass-2 scenario)
    (0..1).each do |offset|
      Integrations::Medelement::ScheduleDay.create!(
        account: account, hook: hook, resource: resource, specialist_code: 'doc-1',
        date: now.in_time_zone(configuration.time_zone).to_date + offset,
        status: 'confirmed', windows: [{ 'start_minute' => 540, 'end_minute' => 600 }], source_checked_at: now
      )
    end
    sent = 0
    allow(client).to receive(:timetable) do |starts_on:, ends_on:, **|
      sent += 1
      clock_now += 5.2
      (starts_on..ends_on).each_with_object({}) do |day, payload|
        label = day.strftime('%d.%m.%Y')
        payload[label] = { 'timetable' => [{ 'start' => "#{label} 09:00", 'end' => "#{label} 10:00", 'working' => 1 }] }
      end
    end

    result = described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_deadline: deadline).perform

    expect(sent).to eq(3)
    expect(result[:request_count]).to eq(3)
    expect(result[:skipped_count]).to be > 0
  end

  it 'handles ActiveJob false enqueue without NoMethodError or stale Redis coverage and lets healthy calls enqueue (R12 M1)' do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"
    configured = instance_double(ActiveJob::ConfiguredJob)
    healthy_job = instance_double(Integrations::Medelement::SyncJob, successfully_enqueued?: true)
    allow(Integrations::Medelement::SyncJob).to receive(:set).and_return(configured)
    allow(configured).to receive(:perform_later).and_return(false, false, healthy_job)

    3.times { service.schedule_followup_retry!(phases: ['schedules']) }
    service.schedule_followup_retry!(phases: ['schedules'])

    expect(configured).to have_received(:perform_later).with(hook.id, nil, ['schedules']).exactly(3).times
    expect(Redis::Alfred.get(key)).to include('schedules:')
    expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(['covered'])
  end

  it 'does not suppress a concurrent caller while an earlier unconfirmed enqueue fails (R12 M1)' do
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"
    configured = instance_double(ActiveJob::ConfiguredJob)
    healthy_job = instance_double(Integrations::Medelement::SyncJob, successfully_enqueued?: true)
    allow(Integrations::Medelement::SyncJob).to receive(:set).and_return(configured)
    calls = 0
    allow(configured).to receive(:perform_later) do
      calls += 1
      if calls == 1
        service.schedule_followup_retry!(phases: ['schedules'])
        false
      else
        healthy_job
      end
    end

    service.schedule_followup_retry!(phases: ['schedules'])

    expect(calls).to eq(2)
    expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(['covered'])
  end

  it 'enforces confirmed-only retry coalescing invariants atomically in real Redis Lua when REDIS_URL is available (R12 M1 Lua)' do
    next if ENV['REDIS_URL'].blank?

    redis = Redis.new(url: ENV.fetch('REDIS_URL'))
    begin
      redis.ping
    rescue StandardError
      next
    end
    key = "R12_SPEC_RETRY_LUA::#{SecureRandom.hex(6)}"
    ord = Integrations::Medelement::SyncRun::PHASES.join(',')
    lua = described_class::RETRY_STATE_LUA

    begin
      expect(redis.eval(lua, keys: [key], argv: ['check', ord, 'schedules', 0])).to eq(%w[needed schedules])
      expect(redis.get(key)).to be_nil

      redis.eval(lua, keys: [key], argv: ['confirm', ord, 'schedules', 1])
      expect(redis.eval(lua, keys: [key], argv: ['check', ord, 'schedules', 0])).to eq(['covered'])
      expect(redis.eval(lua, keys: [key], argv: ['check', ord, 'specialists,schedules', 0])).to eq(%w[needed specialists,schedules])

      sleep 1.15
      expect(redis.eval(lua, keys: [key], argv: ['check', ord, 'schedules', 0])).to eq(%w[needed schedules])
      expect(redis.get(key)).to be_nil
    ensure
      redis.del(key)
      redis.close
    end
  end

  it 'bounds prune_old_days DELETE to the remaining DB deadline and rescues lock timeout safely (R12 H1)' do
    old_day = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doc-1',
      date: now.in_time_zone(configuration.time_zone).to_date - 3,
      status: 'confirmed', windows: [{ 'start_minute' => 540, 'end_minute' => 600 }], source_checked_at: now - 3.days
    )
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 1.0)
    allow(Integrations::Medelement::RequestDeadline).to receive(:with_db_transaction)
      .with(Integrations::Medelement::ScheduleDay, kind_of(Integrations::Medelement::RequestDeadline))
      .and_raise(Integrations::Medelement::RequestDeadline::ExceededError)
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_deadline: deadline)
    service.instance_variable_set(:@today, now.in_time_zone(configuration.time_zone).to_date)

    expect { service.send(:prune_old_days, deadline) }.not_to raise_error
    expect(Integrations::Medelement::ScheduleDay.exists?(old_day.id)).to be(true)
  end

  it 'does not confirm Redis coverage when SidekiqAdapter#enqueue_at returns false and lets a healthy retry enqueue (R13 M1)' do
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"
    previous_adapter = Integrations::Medelement::SyncJob.queue_adapter
    wrapper = ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper

    Sidekiq::Testing.fake! do
      wrapper.clear
      Integrations::Medelement::SyncJob.queue_adapter = :sidekiq
      adapter = Integrations::Medelement::SyncJob.queue_adapter
      calls = 0
      allow(adapter).to receive(:enqueue_at).and_wrap_original do |orig, *args|
        calls += 1
        calls == 1 ? false : orig.call(*args)
      end

      service.schedule_followup_retry!(phases: ['schedules'])
      expect(wrapper.jobs.size).to eq(0)
      expect(Redis::Alfred.get(key)).to be_nil

      2.times { service.schedule_followup_retry!(phases: ['schedules']) }
      expect(wrapper.jobs.size).to eq(1)
      expect(Redis::Alfred.get(key)).to include('schedules:')
      expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(['covered'])
    ensure
      wrapper.clear
      Integrations::Medelement::SyncJob.queue_adapter = previous_adapter
    end
  end

  it 'does not confirm Redis coverage when Sidekiq client middleware halts enqueue and lets a healthy retry enqueue (R13 M1)' do
    service = described_class.new(hook: hook, client: client, configuration: configuration, now: now)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"
    previous_adapter = Integrations::Medelement::SyncJob.queue_adapter
    wrapper = ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper
    halt = true
    middleware = Class.new { define_method(:call) { |_cls, _job, _q, _pool, &blk| halt ? false : blk.call } }

    Sidekiq::Testing.fake! do
      wrapper.clear
      Integrations::Medelement::SyncJob.queue_adapter = :sidekiq
      Sidekiq.configure_client { |cfg| cfg.client_middleware { |chain| chain.add middleware } }

      service.schedule_followup_retry!(phases: ['schedules'])
      expect(wrapper.jobs.size).to eq(0)
      expect(Redis::Alfred.get(key)).to be_nil

      halt = false
      2.times { service.schedule_followup_retry!(phases: ['schedules']) }
      expect(wrapper.jobs.size).to eq(1)
      expect(Redis::Alfred.get(key)).to include('schedules:')
      expect(service.send(:retry_state_op, key, 'check', 'schedules')).to eq(['covered'])
    ensure
      Sidekiq.configure_client { |cfg| cfg.client_middleware { |chain| chain.remove middleware } }
      wrapper.clear
      Integrations::Medelement::SyncJob.queue_adapter = previous_adapter
    end
  end
end
