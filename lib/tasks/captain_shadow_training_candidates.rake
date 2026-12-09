# frozen_string_literal: true

namespace :captain do
  namespace :shadow_training do
    desc 'Close a pending candidate (ACCOUNT_ID, CANDIDATE_ID, STATUS, REASON, optional NOTE)'
    task close_candidate: :environment do
      candidates = Captain::ShadowTraining::Candidate.where(account_id: Integer(ENV.fetch('ACCOUNT_ID')))
      candidate = candidates.find(Integer(ENV.fetch('CANDIDATE_ID')))
      candidate.close!(status: ENV.fetch('STATUS'), reason: ENV.fetch('REASON'), note: ENV.fetch('NOTE', nil))
      puts "Candidate #{candidate.id}: #{candidate.status}"
    end

    desc 'Export reviewed synthetic cases (REVIEWED_BANK, CASE_MAP candidate-id to case-id JSON, FORMAT=json|yaml, optional INCLUDE_PENDING=1)'
    task export_regressions: :environment do
      result = Captain::ShadowTraining::RegressionExport.call(
        bank: JSON.parse(File.read(ENV.fetch('REVIEWED_BANK'))),
        mapping: JSON.parse(ENV.fetch('CASE_MAP')), include_pending: ENV.fetch('INCLUDE_PENDING', nil) == '1'
      )
      case ENV.fetch('FORMAT', 'json')
      when 'json' then puts JSON.pretty_generate(result)
      when 'yaml' then puts YAML.dump(result)
      else abort 'FORMAT must be json or yaml'
      end
    end
  end
end
