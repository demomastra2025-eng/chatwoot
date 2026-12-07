# frozen_string_literal: true

# The compact answer of search_available_slots for the patient-facing agent. The model re-reads every tool result on every later
# step of a run, so the answer holds what it needs to offer a time and to book it: per specialist and day a few start times spread
# over the day and how many more there are. A slot is never repeated with the specialist's name, the timezone and the cabinet, and
# the service and specialist cards are not attached. Staff and Copilot keep the full payload; this module is for the agent scope.
#
#   { service_id: 12, duration_min: 30, total: 41,
#     days: [{ resource_id: 5, name: 'Dr A', date: '2026-04-20', times: ['09:00', '11:00', '13:00', '15:00', '17:30'], more: 13 }] }
#
# A time is the clinic's clock in the specialist's timezone; the booking takes date + "T" + time as the local start.
module Captain::Tools::Agent::SlotsPayload
  # At most this many start times per specialist and day: more would only be read again on every step.
  TIMES_PER_DAY = 5
  # How many specialist-days an answer lists when the agent gives no limit, and at most.
  DEFAULT_DAYS = 10
  MAX_DAYS = 31
  # After an empty range: the specialist-days of the nearest free time.
  NEXT_AVAILABLE_DAYS = 3
  # Said once when a day lists fewer starts than it has: a time that is not listed may be free (the eval of 26.10: a draft called 11:40
  # taken because the day listed 11:20 and 12:10 and counted 17 more).
  TIMES_NOTE = 'times are a sample of the free starts; a time that is not listed may be free. To know whether one time is free, ' \
               'search that exact time (from = to) and call it taken only when that search returns no start.'
  DEGRADED_NOTE = 'The MedElement schedule could not be checked, so it is not known whether there is free time. ' \
                  'Do not tell the patient that there is none. A price from search_scheduling_services does not depend on the ' \
                  'schedule: give it.'
  PARTIAL_DEGRADED_NOTE = 'Listed times are confirmed and can be offered and booked. Some other days or specialists in this range ' \
                          'could not be checked in MedElement; do not tell the patient that unlisted days or specialists have no ' \
                          'free time. A price from search_scheduling_services does not depend on the schedule: give it.'

  module_function

  # payload: the result of the slot search holding every free start of the range (see Scheduling::CompleteSlotSearchService).
  def answer(payload, days_limit: nil, priority_resource_ids: nil)
    slots = Array(payload[:slots])
    days = day_entries(slots, priority_resource_ids: priority_resource_ids)
    listed = days.first(days_count(days_limit))
    duration = shared_duration(slots, payload)
    {
      service_id: payload[:requested_service_id],
      duration_min: duration,
      total: slots.size,
      days: listed.map { |day| duration ? day.except(:duration_min) : day },
      more_days: (days.size - listed.size if days.size > listed.size),
      times_note: (TIMES_NOTE if listed.any? { |day| day[:more].to_i.positive? })
    }.merge(degraded(payload)).merge(verification_scope(payload)).compact
  end

  # One entry per specialist and local day, in the order of the days: { resource_id, name, date, times, more }. The times are the
  # starts "HH:MM" of the specialist's clock, at most TIMES_PER_DAY of them spread over the day; more counts the others.
  def day_entries(slots, priority_resource_ids: nil)
    rows = slots.map { |slot| row(slot) }
    entries = rows.group_by { |item| item.values_at(:resource_id, :date) }.values.map { |group| entry(group) }
    sort_day_entries(entries, normalized_priority_index(priority_resource_ids))
  end

  # The nearest free time after an empty range: the first specialist-days. A patient who asked for the afternoon is shown the
  # afternoon starts when there are any.
  def next_available(slots, requested_from: nil, days: NEXT_AVAILABLE_DAYS, priority_resource_ids: nil)
    candidates = slots
    if requested_from.present? && requested_from.hour >= 12
      minimum = (requested_from.hour * 60) + requested_from.min
      afternoon = slots.select { |slot| minute_of_day(local_time(slot)) >= minimum }
      candidates = afternoon if afternoon.present?
    end
    day_entries(candidates, priority_resource_ids: priority_resource_ids).first(days).map { |day| day.except(:duration_min) }
  end

  # Up to `count` of the sorted minutes, spread over the span: the first and the last, then each time the one farthest from those
  # already taken (the earlier on a tie), so the picks are not neighbours and the end of the day is in them.
  def spread(minutes, count = TIMES_PER_DAY)
    return minutes if minutes.size <= count

    chosen = [minutes.first, minutes.last]
    while chosen.size < count
      pick = (minutes - chosen).max_by { |minute| [chosen.map { |taken| (minute - taken).abs }.min, -minute] }
      chosen << pick
    end
    chosen.sort
  end

  def sort_day_entries(entries, priority_index)
    return entries.sort_by { |item| [item[:date], item[:name].to_s, item[:resource_id].to_i] } if priority_index.empty?

    fallback_rank = priority_index.size
    entries.sort_by { |item| [priority_index.fetch(item[:resource_id].to_i, fallback_rank), item[:date], item[:name].to_s, item[:resource_id].to_i] }
  end

  def normalized_priority_index(priority_resource_ids)
    Array(priority_resource_ids).filter_map { |value| Integer(value, exception: false)&.then { |n| n if n.positive? } }.uniq.each_with_index.to_h
  end

  def days_count(limit)
    limit.to_i.positive? ? [limit.to_i, MAX_DAYS].min : DEFAULT_DAYS
  end

  def row(slot)
    local = local_time(slot)
    { resource_id: slot[:resource_id], name: slot[:resource_name], date: local.strftime('%Y-%m-%d'), minute: minute_of_day(local),
      duration_min: slot[:duration_min] }
  end

  def entry(group)
    minutes = group.pluck(:minute).uniq.sort
    picked = spread(minutes)
    first = group.first
    { resource_id: first[:resource_id], name: first[:name], date: first[:date], times: picked.map { |minute| clock(minute) },
      more: minutes.size - picked.size, duration_min: first[:duration_min] }.compact
  end

  # The one visit length of the answer, to be said once at the top; nil when the slots differ in length (each entry then keeps its own).
  def shared_duration(slots, payload)
    durations = slots.filter_map { |slot| slot[:duration_min] }.uniq
    return payload[:duration_min] if durations.empty?

    durations.first if durations.one?
  end

  def degraded(payload)
    return {} unless payload.dig(:availability, :status) == 'degraded'

    { availability: 'degraded', availability_note: Array(payload[:slots]).empty? ? DEGRADED_NOTE : PARTIAL_DEGRADED_NOTE }
  end

  def verification_scope(payload)
    scopes = Array(payload.dig(:availability, :resources)).filter_map { |item| item[:verification_scope] || item['verification_scope'] }.uniq
    return {} if scopes.empty?

    { verification_scope: scopes.include?('working_hours_only') ? 'working_hours_only' : scopes.first }
  end

  # The start as the clock of the specialist: the slot carries its timezone next to the ISO time.
  def local_time(slot)
    time = Time.iso8601(slot[:starts_at].to_s)
    zone = ActiveSupport::TimeZone[slot[:timezone].to_s]
    zone ? time.in_time_zone(zone) : time
  end

  def minute_of_day(time) = (time.hour * 60) + time.min
  def clock(minute) = format('%<hour>02d:%<minute>02d', hour: minute / 60, minute: minute % 60)

  private_class_method :sort_day_entries, :normalized_priority_index, :days_count, :row, :entry,
                       :shared_duration, :degraded, :verification_scope, :local_time, :minute_of_day, :clock
end
