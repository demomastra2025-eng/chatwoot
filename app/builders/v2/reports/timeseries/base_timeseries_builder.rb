class V2::Reports::Timeseries::BaseTimeseriesBuilder
  include TimezoneHelper
  include DateRangeHelper
  DEFAULT_GROUP_BY = 'day'.freeze

  pattr_initialize :account, :params

  def scope
    case params[:type].to_sym
    when :account
      account
    when :inbox
      inbox
    when :agent
      user
    when :label
      label
    when :team
      team
    end
  end

  def inbox
    @inbox ||= account.inboxes.find(params[:id])
  end

  def user
    @user ||= account.users.find(params[:id])
  end

  def label
    @label ||= account.labels.find(params[:id])
  end

  def team
    @team ||= account.teams.find(params[:id])
  end

  def group_by
    @group_by ||= %w[day week month year hour].include?(params[:group_by]) ? params[:group_by] : DEFAULT_GROUP_BY
  end

  def timezone
    @timezone ||= resolve_reporting_timezone
  end

  private

  def resolve_reporting_timezone
    raw = params[:timezone].presence || account.try(:reporting_timezone).presence
    if raw.present?
      zone = ActiveSupport::TimeZone[raw]
      return zone.tzinfo.name if zone
    end
    timezone_name_from_offset(params[:timezone_offset])
  end

  def filtered_inbox_id
    return @filtered_inbox_id if defined?(@filtered_inbox_id)

    raw = params[:inbox_id]
    @filtered_inbox_id = if raw.blank?
                           nil
                         elsif raw.to_s.match?(/\A[1-9]\d*\z/)
                           account.inboxes.where(account_id: account.id, id: raw.to_i).pick(:id) || :unmatched
                         else
                           :unmatched
                         end
  end

  def apply_reporting_event_inbox_filter(relation)
    return relation if filtered_inbox_id.nil?
    return relation.none if filtered_inbox_id == :unmatched

    relation.where(
      'reporting_events.inbox_id = :inbox_id OR EXISTS (' \
      'SELECT 1 FROM conversations conv ' \
      'WHERE conv.id = reporting_events.conversation_id ' \
      'AND conv.account_id = reporting_events.account_id ' \
      'AND conv.inbox_id = :inbox_id)',
      inbox_id: filtered_inbox_id
    )
  end
end
