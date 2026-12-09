class Api::V1::Accounts::CallsJournalController < Api::V1::Accounts::BaseController
  def index
    result = Calls::JournalQuery.new(
      user: Current.user,
      account: Current.account,
      params: permitted_params
    ).perform

    render json: {
      payload: result[:calls],
      meta: result[:meta]
    }
  end

  private

  def permitted_params
    params.permit(:inbox_id, :missed_only, :waiting_for_callback, :q, :sort_by, :page, :per_page)
  end
end
