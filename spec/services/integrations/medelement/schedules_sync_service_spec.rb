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
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 61.minutes).iso8601))
    requested_dates.clear

    expect(sync(at: now + 61.minutes)).to include(request_count: 1, updated_count: 2)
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
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    tracker = instance_double(Integrations::Medelement::ScheduleChangeTracker,
                              changes_for: { (date + 30).iso8601 => (now + 30.minutes).iso8601 })
    allow(Integrations::Medelement::ScheduleChangeTracker).to receive(:new).and_return(tracker)
    requested.clear

    expect(sync(at: now + 1.hour)).to include(request_count: 2, updated_count: 3)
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
      doctor.update!(custom_attributes: doctor.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    end
    requests.clear
    sync(at: now + 1.hour)
    expect(requests.first(32).pluck(1, 2)).to all(eq([date, date + 1]))
  end

  it 'stops this hook on a rate limit without attempting later windows' do
    resource
    requests = []
    stub_timetable do |starts_on:, ends_on:, **|
      requests << [starts_on, ends_on]
      raise Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429)
    end

    expect(sync).to include(request_count: 1, unverified_count: 7, skipped_count: 83)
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
      source_checked_at: now - 2.hours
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
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))

    sync(at: now + 1.hour)
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    expect(stored.reload).to have_attributes(status: 'empty_unconfirmed', consecutive_empty_count: 1)
    expect(stored.windows).not_to be_empty

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 2.hours).iso8601))
    sync(at: now + 2.hours)
    expect(stored.reload).to have_attributes(status: 'empty_confirmed', consecutive_empty_count: 2, windows: [])
  end

  it 'confirms a clinic day off after two reads using the existing empty-day rule' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { clinic_day_off } }

    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    expect(stored).to have_attributes(status: 'empty_unconfirmed', consecutive_empty_count: 1)

    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    sync(at: now + 1.hour)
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
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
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

    expect(sync(at: now + 1.hour)).to include(request_count: 1, unverified_count: 3)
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
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    stub_timetable { {} }

    expect(sync(at: now + 1.hour)).to include(unverified_count: 2, request_count: 1)
    expect(stored.reload).to have_attributes(status: 'unverified', windows: original_windows,
                                             source_checked_at: original_checked_at)

    stub_timetable { [] }
    expect(sync(at: now + 1.hour)).to include(unverified_count: 0, request_count: 0)
    expect(stored.reload).to have_attributes(status: 'unverified', windows: original_windows,
                                             source_checked_at: original_checked_at)
    expect(sync(at: now + 1.hour + 15.minutes)).to include(unverified_count: 2, request_count: 1)
    expect(stored.reload).to have_attributes(consecutive_empty_count: 2)
    expect(sync(at: now + 1.hour + 30.minutes)).to include(unverified_count: 0, request_count: 0)
  end

  it 'does not count a malformed working row as a day off' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    old_windows = stored.windows
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) { |day| working_day(day, [{ 'working' => true }]) }
    end

    sync(at: now + 1.hour)

    expect(stored.reload).to have_attributes(status: 'unverified', consecutive_empty_count: 1, windows: old_windows)

    stub_timetable do |starts_on:, ends_on:, **|
      answer(starts_on, ends_on) { |day| working_day(day, [working_row(day, value: false)]) }
    end
    sync(at: now + 1.hour)
    expect(stored.reload).to have_attributes(status: 'unverified', consecutive_empty_count: 1, windows: old_windows)
  end

  it 'keeps saved windows on a provider error and lets the existing job retry the phase' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    sync
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    old_windows = stored.windows
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    error = Integrations::Medelement::Client::ApiError.new('Provider unavailable', status: 503)
    stub_timetable { raise error }

    expect { sync(at: now + 1.hour) }.to raise_error(error)
    expect(stored.reload).to have_attributes(status: 'confirmed', windows: old_windows,
                                             source_checked_at: now, last_attempted_at: now + 1.hour)
  end

  [429, 500].each do |status|
    it "keeps a confirmed day and backs off after an API #{status} failure" do
      resource
      stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
      sync
      stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
      windows = stored.windows
      resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
      stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Unavailable', status: status) }

      status == 429 ? sync(at: now + 1.hour) : (expect { sync(at: now + 1.hour) }.to raise_error(Integrations::Medelement::Client::ApiError))
      expect(stored.reload).to have_attributes(status: 'confirmed', windows: windows, source_checked_at: now,
                                               last_attempted_at: now + 1.hour)
      expect(sync(at: now + 1.hour + 14.minutes)).to include(request_count: 0)

      stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
      expect(sync(at: now + 1.hour + 15.minutes)).to include(request_count: 1)
      expect(stored.reload).to have_attributes(status: 'confirmed', source_checked_at: now + 1.hour + 15.minutes)
    end
  end

  it 'keeps a confirmed empty day and its empty count after an API failure' do
    resource
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { clinic_day_off } }
    sync
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 1.hour).iso8601))
    sync(at: now + 1.hour)
    stored = Integrations::Medelement::ScheduleDay.find_by!(resource: resource, date: date)
    resource.update!(custom_attributes: resource.custom_attributes.merge('medelement_last_seen_at' => (now + 2.hours).iso8601))
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Unavailable', status: 500) }

    expect { sync(at: now + 2.hours) }.to raise_error(Integrations::Medelement::Client::ApiError)
    expect(stored.reload).to have_attributes(status: 'empty_confirmed', consecutive_empty_count: 2,
                                             windows: [], source_checked_at: now + 1.hour,
                                             last_attempted_at: now + 2.hours)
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

  it 'schedules a 5-minute retry when rate-limited with near-horizon days remaining, but not for far-only rate limits' do
    resource
    job_proxy = instance_double(ActiveJob::ConfiguredJob, perform_later: true)
    allow(Integrations::Medelement::ScheduledSyncJob).to receive(:set).with(wait: 5.minutes).and_return(job_proxy)
    stub_timetable do |starts_on:, ends_on:, **|
      raise Integrations::Medelement::Client::RateLimitedError.new(operation: 'timetable', retry_after_ms: 30_000) if starts_on < date + 2

      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    sync
    expect(job_proxy).to have_received(:perform_later).with(hook.id, %w[schedules], near_only: true).once

    allow(job_proxy).to receive(:perform_later)
    stub_timetable do |starts_on:, ends_on:, **|
      raise Integrations::Medelement::Client::RateLimitedError.new(operation: 'timetable', retry_after_ms: 30_000) if starts_on >= date + 7

      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    sync
    expect(job_proxy).to have_received(:perform_later).once
  end

  it 'refreshes specific resource days via live_refresh lane without 429 retries' do
    resource
    received = nil
    stub_timetable do |**params|
      received = params.slice(:specialist_code, :starts_on, :ends_on, :lane, :retry_429)
      answer(params[:starts_on], params[:ends_on]) { |day| working_day(day) }
    end

    described_class.new(hook: hook, client: client, configuration: configuration, now: now)
                   .refresh_resource_days(resource, [date, date + 1])

    expect(received).to eq(specialist_code: 'doctor-1', starts_on: date, ends_on: date + 1, lane: :live_refresh, retry_429: false)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource, date: [date, date + 1]).pluck(:status)).to eq(%w[confirmed confirmed])
  end

  it 'deduplicates 5-minute near retries across 8 partial runs and caps the retry chain until near progress occurs' do
    resource
    job_proxy = instance_double(ActiveJob::ConfiguredJob, perform_later: true)
    allow(Integrations::Medelement::ScheduledSyncJob).to receive(:set).with(wait: 5.minutes).and_return(job_proxy)
    stub_timetable { raise Integrations::Medelement::Client::RateLimitedError.new(operation: 'timetable', retry_after_ms: 30_000) }

    8.times { sync }
    expect(job_proxy).to have_received(:perform_later).with(hook.id, %w[schedules], near_only: true).once

    # Executing follow-ups with zero near progress stops after NEAR_RETRY_MAX_CHAIN (3).
    (Integrations::Medelement::ScheduleRefreshGuard::NEAR_RETRY_MAX_CHAIN - 1).times do
      described_class.clear_near_retry_dedupe!(hook: hook)
      sync
    end
    expect(job_proxy).to have_received(:perform_later).exactly(Integrations::Medelement::ScheduleRefreshGuard::NEAR_RETRY_MAX_CHAIN).times

    described_class.clear_near_retry_dedupe!(hook: hook)
    sync
    expect(job_proxy).to have_received(:perform_later).exactly(Integrations::Medelement::ScheduleRefreshGuard::NEAR_RETRY_MAX_CHAIN).times

    # Partial progress does NOT reset the retry chain until all target near days succeed.
    other = specialist(account, 'doctor-2', now)
    stub_timetable do |specialist_code:, starts_on:, ends_on:, **|
      raise Integrations::Medelement::Client::RateLimitedError.new(operation: 'timetable', retry_after_ms: 30_000) if specialist_code == 'doctor-2'

      answer(starts_on, ends_on) { |day| working_day(day) }
    end
    described_class.clear_near_retry_dedupe!(hook: hook)
    described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_only: true).perform

    expect(other).to be_present
    expect(job_proxy).to have_received(:perform_later).exactly(Integrations::Medelement::ScheduleRefreshGuard::NEAR_RETRY_MAX_CHAIN).times

    # Full completion of all target near days resets the retry chain.
    stub_timetable { |starts_on:, ends_on:, **| answer(starts_on, ends_on) { |day| working_day(day) } }
    described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_only: true).perform
    expect(described_class.refresh_guard.reserve_near_retry!(hook: hook)).to be(true)
  end

  it 'schedules HTTP 429 near follow-up after the 15-minute backoff clears instead of waking up mid-pause' do
    resource
    job_proxy = instance_double(ActiveJob::ConfiguredJob, perform_later: true)
    waits = []
    allow(Integrations::Medelement::ScheduledSyncJob).to receive(:set) do |wait:|
      waits << wait
      job_proxy
    end
    stub_timetable { raise Integrations::Medelement::Client::ApiError.new('Too many requests', status: 429) }

    described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_only: true).perform

    expect(waits.sole).to be >= described_class::FAILURE_BACKOFF
    expect(job_proxy).to have_received(:perform_later).with(hook.id, %w[schedules], near_only: true).once
  end

  it 'recovers from ActiveRecord::RecordInvalid uniqueness conflicts on concurrent ScheduleDay inserts' do
    fresh_windows = [{ 'start_minute' => 600, 'end_minute' => 720 }]
    winning_row = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', source_checked_at: now + 1.second, windows: fresh_windows
    )
    first_lock_missed = false
    allow(Integrations::Medelement::ScheduleDay).to receive(:lock).and_wrap_original do |orig, *args|
      relation = orig.call(*args)
      if first_lock_missed
        relation
      else
        first_lock_missed = true
        instance_double(ActiveRecord::Relation, find_by: nil)
      end
    end
    stub_timetable { {} }

    described_class.new(hook: hook, client: client, configuration: configuration, now: now).refresh_resource_days(resource, [date])

    expect(winning_row.reload).to have_attributes(status: 'confirmed', windows: fresh_windows, source_checked_at: now + 1.second)
  end

  it 'scans only days 0..1 when near_only is enabled' do
    resource
    requested = []
    stub_timetable do |starts_on:, ends_on:, **|
      requested << [starts_on, ends_on]
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    result = described_class.new(hook: hook, client: client, configuration: configuration, now: now, near_only: true).perform

    expect(requested).to eq([[date, date + 1]])
    expect(result).to include(created_count: 2, request_count: 1)
    expect(Integrations::Medelement::ScheduleDay.where(resource: resource).pluck(:date).sort).to eq([date, date + 1])
  end

  it 'does not let a late partial HTTP 200 or late empty response overwrite a freshly confirmed row saved concurrently' do
    day_row = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', source_checked_at: now - 6.hours, windows: [{ 'start_minute' => 540, 'end_minute' => 600 }]
    )
    concurrent_windows = [{ 'start_minute' => 600, 'end_minute' => 720 }]

    stub_timetable do |**_params|
      # Simulate another request concurrently refreshing and confirming this day while our request is in-flight.
      day_row.update!(status: 'confirmed', source_checked_at: now + 1.second, windows: concurrent_windows)
      {}
    end

    described_class.new(hook: hook, client: client, configuration: configuration, now: now).refresh_resource_days(resource, [date])

    expect(day_row.reload).to have_attributes(status: 'confirmed', windows: concurrent_windows, source_checked_at: now + 1.second)
  end

  it 'does not persist schedule rows when the lookup deadline expires during the timetable request' do
    day_row = Integrations::Medelement::ScheduleDay.create!(
      account: account, hook: hook, resource: resource, specialist_code: 'doctor-1', date: date,
      status: 'confirmed', source_checked_at: now - 6.hours, windows: [{ 'start_minute' => 540, 'end_minute' => 600 }]
    )
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 1.0, clock: -> { elapsed })
    stub_timetable do |starts_on:, ends_on:, **|
      elapsed = 2.0
      answer(starts_on, ends_on) { |day| working_day(day) }
    end

    expect do
      described_class.new(hook: hook, client: client, configuration: configuration, now: now)
                     .refresh_resource_days(resource, [date], deadline: deadline)
    end.to raise_error(Timeout::Error)
    expect(day_row.reload.source_checked_at).to eq(now - 6.hours)
  end

  it 'skips duplicate HTTP calls and cooldown writes when another container holds the single-flight live refresh lock' do
    resource
    guard = described_class.refresh_guard
    expect(Integrations::Medelement::Client).not_to receive(:new)

    result = guard.with_live_refresh_lock(hook: hook, resource: resource, dates: [date]) do
      described_class.refresh_near_days(
        hook: hook, resource: resource, dates: [date], deadline: Integrations::Medelement::RequestDeadline.new(seconds: 2)
      )
    end

    expect(result).to be(false)
    expect(described_class.live_refresh_cooling_down?(hook: hook, resource: resource)).to be(false)
  end
end
