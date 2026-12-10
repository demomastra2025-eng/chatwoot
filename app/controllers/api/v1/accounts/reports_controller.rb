# frozen_string_literal: true

class Api::V1::Accounts::ReportsController < Api::V1::Accounts::BaseController
  rescue_from ArgumentError, with: :render_unprocessable_entity
  rescue_from ::Reports::AiAgentsQuery::InvalidAssistantFilter, with: :render_invalid_assistant_filter
  before_action :authorize_report_access!, only: %i[calls leads ai_agents daily_response]

  def calls
    report = ::Reports::CallsQuery.new(account: Current.account, params: inbox_scoped_report_params)
    render_payload(report.perform, meta: report.meta)
  end

  def leads
    report = ::Reports::LeadsQuery.new(account: Current.account, params: report_params)
    render_payload(report.perform, meta: report.meta)
  end

  def ai_agents
    values = report_params.to_h.merge(assistant_id: params[:assistant_id], include_benefit: params[:include_benefit])
    report = ::Reports::AiAgentsQuery.new(account: Current.account, params: values)
    render_payload(report.perform, meta: report.meta)
  end

  def daily_response
    report = ::Reports::DailyResponseQuery.new(account: Current.account, params: daily_response_report_params)
    render_payload(report.perform, meta: report.meta)
  end

  private

  def authorize_report_access!
    return if performed?

    authorize :report, :view?
  rescue Pundit::NotAuthorizedError => e
    log_handled_error(e)
    render json: { error: 'You are not authorized to do this action' }, status: :forbidden
  end

  def report_params
    params.permit(:from_date, :to_date)
  end

  def inbox_scoped_report_params
    raw_inbox = params[:inbox_id]
    if raw_inbox.is_a?(Array) || raw_inbox.is_a?(Hash) || raw_inbox.is_a?(ActionController::Parameters)
      raise ArgumentError, 'inbox_id must be a scalar value'
    end

    params.permit(:from_date, :to_date, :inbox_id)
  end

  def daily_response_report_params
    inbox_scoped_report_params.merge(params.permit(:business_hours))
  end

  def render_payload(payload, status: :ok, meta: nil)
    body = { payload: payload }
    body[:meta] = meta if meta.present?
    render json: body, status: status
  end

  def render_unprocessable_entity(error)
    render json: { code: 'INVALID_REPORT_RANGE', error: error.message },
           status: :unprocessable_content
  end

  def render_invalid_assistant_filter(error)
    render json: { code: 'INVALID_REPORT_AGENT', error: error.message }, status: :unprocessable_content
  end
end
