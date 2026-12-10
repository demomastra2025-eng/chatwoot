json.array! @campaigns do |campaign|
  json.partial! 'api/v1/models/campaign', formats: [:json], resource: campaign, retryable_counts_by_run_id: @retryable_counts_by_run_id
end
