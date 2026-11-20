# frozen_string_literal: true

module Crm::TaskOutcomeNoteValidation
  extend ActiveSupport::Concern

  private

  def outcome_note_required?
    return false unless outcome == 'not_done' || task_outcome&.requires_note?

    outcome_validation_triggered?
  end

  def outcome_validation_triggered?
    new_record? ||
      will_save_change_to_outcome? ||
      meaningful_task_outcome_change? ||
      will_save_change_to_outcome_note? ||
      completing_task?
  end

  def completing_task?
    (will_save_change_to_status_id? && status&.category_done?) ||
      (will_save_change_to_completed_at? && completed_at.present?)
  end

  def meaningful_task_outcome_change?
    return false unless will_save_change_to_task_outcome_id?

    task_outcome_id_in_database.present? ||
      will_save_change_to_task_type_id? ||
      outcome_in_database.to_s.strip.downcase != task_outcome&.code
  end
end
