# frozen_string_literal: true

require 'digest'

class Captain::RolloutEnrollment < ApplicationRecord
  self.table_name = 'captain_rollout_enrollments'

  def self.for(conversation)
    create_or_find_by!(account_id: conversation.account_id, conversation_id: conversation.id) do |row|
      agents = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(conversation)).candidates
      row.cohort = agents.to_h do |assistant|
        rollout = Captain::Rollout.for(assistant)
        bucket = Digest::SHA256.hexdigest("#{conversation.account_id}:#{conversation.id}:#{assistant.id}").to_i(16) % 100
        [assistant.id.to_s,
         { 'selected' => bucket < rollout.percentage && conversation.created_at >= rollout.stage_started_at, 'generation' => rollout.generation,
           'percentage' => rollout.percentage }]
      end
    end
  end

  def live?(assistant)
    return false if human_owned || assistant.account_id != account_id

    selection = cohort[assistant.id.to_s].to_h
    rollout = Captain::Rollout.for(assistant).reload
    selection['selected'] == true && rollout.percentage.positive? && selection['generation'] == rollout.generation
  end
end
