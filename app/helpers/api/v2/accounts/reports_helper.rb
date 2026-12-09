module Api::V2::Accounts::ReportsHelper
  END_TO_END_PERMITTED_PARAMS = %i[
    from_date to_date since until inbox_id pipeline_id assistant_id
    call_duration_threshold_seconds section csv
  ].freeze

  def render_end_to_end_report(force_csv: false)
    query = Reports::EndToEndQuery.new(account: Current.account, params: end_to_end_report_params)
    return send_end_to_end_csv(query) if end_to_end_csv_request?(force_csv)

    render json: query.perform
  rescue Reports::AiAgentsQuery::InvalidAssistantFilter => e
    render json: { code: 'INVALID_REPORT_AGENT', error: e.message }, status: :unprocessable_content
  rescue ArgumentError => e
    render json: { code: 'INVALID_REPORT_RANGE', error: e.message }, status: :unprocessable_content
  end

  def generate_agents_report
    reports = V2::Reports::AgentSummaryBuilder.new(
      account: Current.account,
      params: build_params(type: :agent)
    ).build

    Current.account.users.map do |agent|
      report = reports.find { |r| r[:id] == agent.id }
      [agent.name] + generate_readable_report_metrics(report)
    end
  end

  def generate_inboxes_report
    reports = V2::Reports::InboxSummaryBuilder.new(
      account: Current.account,
      params: build_params(type: :inbox)
    ).build

    Current.account.inboxes.map do |inbox|
      report = reports.find { |r| r[:id] == inbox.id }
      [inbox.name, inbox.channel&.name] + generate_readable_report_metrics(report)
    end
  end

  def generate_teams_report
    reports = V2::Reports::TeamSummaryBuilder.new(
      account: Current.account,
      params: build_params(type: :team)
    ).build

    Current.account.teams.map do |team|
      report = reports.find { |r| r[:id] == team.id }
      [team.name] + generate_readable_report_metrics(report)
    end
  end

  def generate_labels_report
    reports = V2::Reports::LabelSummaryBuilder.new(
      account: Current.account,
      params: build_params({})
    ).build

    reports.map do |report|
      [report[:name]] + generate_readable_report_metrics(report)
    end
  end

  def generate_conversations_report
    builder = V2::Reports::Conversations::MetricBuilder.new(Current.account, build_params(type: :account))
    summary = builder.summary

    [generate_conversation_report_metrics(summary)]
  end

  private

  def end_to_end_report_params = params.slice(*END_TO_END_PERMITTED_PARAMS).to_unsafe_h

  def end_to_end_csv_request?(force_csv)
    force_csv || request.format.csv? || params[:format].to_s == 'csv' || ActiveModel::Type::Boolean.new.cast(params[:csv])
  end

  def send_end_to_end_csv(query)
    csv_body = query.to_csv(section: params[:section])
    meta = query.meta
    filename = "end_to_end_report_#{meta[:from_date]}_#{meta[:to_date]}.csv"
    send_data csv_body, type: 'text/csv; charset=utf-8', disposition: "attachment; filename=#{filename}"
  end

  def build_params(base_params)
    base_params.merge(
      {
        since: params[:since],
        until: params[:until],
        business_hours: ActiveModel::Type::Boolean.new.cast(params[:business_hours])
      }
    )
  end

  def report_builder(report_params)
    V2::ReportBuilder.new(Current.account, build_params(report_params))
  end

  def generate_readable_report_metrics(report)
    [
      report[:conversations_count],
      Reports::TimeFormatPresenter.new(report[:avg_first_response_time]).format,
      Reports::TimeFormatPresenter.new(report[:avg_resolution_time]).format,
      Reports::TimeFormatPresenter.new(report[:avg_reply_time]).format,
      report[:resolved_conversations_count]
    ]
  end

  def generate_conversation_report_metrics(summary)
    [
      summary[:conversations_count],
      summary[:incoming_messages_count],
      summary[:outgoing_messages_count],
      Reports::TimeFormatPresenter.new(summary[:avg_first_response_time]).format,
      Reports::TimeFormatPresenter.new(summary[:avg_resolution_time]).format,
      summary[:resolutions_count],
      Reports::TimeFormatPresenter.new(summary[:reply_time]).format
    ]
  end
end
