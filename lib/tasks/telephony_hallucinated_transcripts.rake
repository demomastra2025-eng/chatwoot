# frozen_string_literal: true

namespace :telephony do
  desc 'Audit or clean hallucinated call transcripts for an account (dry-run by default; zero PII). ' \
       'Usage: rake "telephony:cleanup_hallucinated_transcripts[ACCOUNT_ID,false,LIMIT,IDS]"'
  task :cleanup_hallucinated_transcripts, %i[account_id apply limit call_session_ids] => :environment do |_t, args|
    account_id = args[:account_id].presence&.to_i
    abort 'ACCOUNT_ID is required' unless account_id&.positive?

    apply = args[:apply].to_s.casecmp?('true')
    limit = (args[:limit].presence || 500).to_i
    ids = args[:call_session_ids].to_s.split(/[,\s;]+/).map(&:to_i).select(&:positive?).presence

    report = Telephony::HallucinatedTranscriptCleanupService.new(
      account_id: account_id,
      apply: apply,
      limit: limit,
      call_session_ids: ids
    ).perform

    puts JSON.pretty_generate(report)
  end
end
