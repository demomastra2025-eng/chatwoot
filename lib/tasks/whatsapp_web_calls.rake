namespace :whatsapp_web do
  desc 'Reconcile and close stuck WhatsApp Web calls (DRY_RUN=1 by default; pass APPLY=1 to mutate)'
  task cleanup_stuck_calls: :environment do
    bool_type = ActiveModel::Type::Boolean.new
    apply_requested = bool_type.cast(ENV.fetch('APPLY', nil)) == true
    dry_run_forced = ENV.key?('DRY_RUN') && bool_type.cast(ENV.fetch('DRY_RUN', nil)) == true
    apply_mode = apply_requested && !dry_run_forced

    options = {
      apply: apply_mode,
      conversation_ids: ENV.fetch('CONVERSATION_IDS', nil),
      include_historical_messages: true
    }
    options[:ringing_timeout] = ENV['RINGING_TIMEOUT_SECONDS'].to_i.seconds if ENV['RINGING_TIMEOUT_SECONDS'].present?
    options[:in_progress_timeout] = ENV['IN_PROGRESS_TIMEOUT_SECONDS'].to_i.seconds if ENV['IN_PROGRESS_TIMEOUT_SECONDS'].present?

    result = WhatsappWeb::CallCleanupService.new(**options).perform
    puts JSON.pretty_generate(result.as_json)
  end
end
