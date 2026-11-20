# frozen_string_literal: true

namespace :telephony do
  desc 'Audit or clean hallucinated call transcripts for an account (dry-run by default; zero PII). ' \
       'Usage: APPLY=false CALL_SESSION_IDS="1,2" LIMIT=500 rake "telephony:cleanup_hallucinated_transcripts[ACCOUNT_ID]"'
  task :cleanup_hallucinated_transcripts, %i[account_id apply limit call_session_ids] => :environment do |_t, args|
    account_id = (args[:account_id].presence || ENV.fetch('ACCOUNT_ID', nil).presence)&.to_i
    abort 'ACCOUNT_ID is required' unless account_id&.positive?

    raw_apply = args[:apply].presence || ENV.fetch('APPLY', nil).presence
    apply = ActiveModel::Type::Boolean.new.cast(raw_apply) == true

    raw_limit = args[:limit].presence || ENV.fetch('LIMIT', nil).presence
    limit = raw_limit&.to_i

    abort 'CALL_SESSION_IDS cannot be empty when set' if ENV.key?('CALL_SESSION_IDS') && ENV['CALL_SESSION_IDS'].to_s.strip.empty?

    raw_ids = [args[:call_session_ids], *args.extras, ENV.fetch('CALL_SESSION_IDS', nil)].filter_map(&:presence).join(',')
    ids = if raw_ids.present?
            parsed_ids = raw_ids.split(/[,\s;]+/).map(&:to_i).select(&:positive?).uniq
            abort 'CALL_SESSION_IDS must contain at least one positive integer ID' if parsed_ids.empty?
            parsed_ids
          end

    report = Telephony::HallucinatedTranscriptCleanupService.new(
      account_id: account_id,
      apply: apply,
      limit: limit,
      call_session_ids: ids
    ).perform

    puts JSON.pretty_generate(report)
  end
end
