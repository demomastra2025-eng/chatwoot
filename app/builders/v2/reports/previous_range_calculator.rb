# frozen_string_literal: true

class V2::Reports::PreviousRangeCalculator
  def self.call(params:, account:)
    new(params: params, account: account).call
  end

  def initialize(params:, account:)
    @params = params
    @account = account
  end

  def call
    return explicit_bounds if @params[:prev_since].present? && @params[:prev_until].present?

    calendar_bounds || fallback_bounds
  end

  private

  def explicit_bounds
    { since: @params[:prev_since].to_s, until: @params[:prev_until].to_s }
  end

  def fallback_bounds
    duration = @params[:until].to_i - @params[:since].to_i
    { since: (@params[:since].to_i - duration).to_s, until: @params[:since] }
  end

  def calendar_bounds
    zone = reporting_timezone
    return unless zone && @params[:since].present? && @params[:until].present?

    since_local, until_local = local_bounds(zone)
    days = (until_local.to_date - since_local.to_date).to_i
    return unless whole_local_day_span?(since_local, until_local, days)

    { since: (since_local.to_date - days).in_time_zone(zone).to_i.to_s, until: @params[:since].to_s }
  end

  def reporting_timezone
    raw_tz = @params[:timezone].presence || @account&.try(:reporting_timezone).presence
    ActiveSupport::TimeZone[raw_tz] if raw_tz.present?
  end

  def local_bounds(zone)
    [Time.zone.at(@params[:since].to_i).in_time_zone(zone), Time.zone.at(@params[:until].to_i).in_time_zone(zone)]
  end

  def whole_local_day_span?(since_local, until_local, days)
    days.positive? &&
      since_local == since_local.beginning_of_day &&
      until_local == until_local.beginning_of_day
  end
end
