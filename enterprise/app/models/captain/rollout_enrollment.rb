# frozen_string_literal: true

require 'digest'

class Captain::RolloutEnrollment < ApplicationRecord
  self.table_name = 'captain_rollout_enrollments'

  def self.for(conversation)
    create_or_find_by!(account_id: conversation.account_id, conversation_id: conversation.id) do |row|
      agents = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(conversation)).candidates
      row.cohort = agents.to_h { |assistant| [assistant.id.to_s, cohort_entry(conversation, assistant)] }
    end
  end

  def self.cohort_entry(conversation, assistant)
    rollout = Captain::Rollout.for(assistant)
    bucket = Digest::SHA256.hexdigest("#{conversation.account_id}:#{conversation.id}:#{assistant.id}").to_i(16) % 100
    full_rollout = rollout.percentage >= 100 && rollout.pause.to_h['reason'].blank?
    selected = full_rollout || (bucket < rollout.percentage && conversation.created_at >= rollout.stage_started_at)
    { 'selected' => selected, 'generation' => rollout.generation, 'percentage' => rollout.percentage }
  end
  private_class_method :cohort_entry

  def live?(assistant)
    return false if human_owned || assistant.account_id != account_id

    selection = cohort[assistant.id.to_s].to_h
    rollout = Captain::Rollout.for(assistant).reload
    selection['selected'] == true && rollout.percentage.positive? && selection['generation'] == rollout.generation
  end
end
