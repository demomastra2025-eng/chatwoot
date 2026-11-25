# frozen_string_literal: true

# What an action is done to: the person a booking is for, the appointment a change or a cancellation is for.
#
# The guards of a run (Captain::Runtime::OperationGuard, Captain::Runtime::ToolWrapper) claim an action tool once per request and
# refuse the same tool with other arguments afterwards, because the first call may have reached the provider. Two calls that act on
# two different targets are two operations: one agent books a parent and a child, or cancels two appointments, in one message. The
# target is part of the claim; the same target with other arguments is refused as before.
module Captain::Runtime::OperationTarget
  APPOINTMENT_TOOLS = %w[update_appointment cancel_appointment].freeze
  PERSON_FIELDS = %i[first_name last_name middle_name birth_date iin].freeze

  EXTRACTORS = {
    'create_appointment' => ->(args) { person(args[:patient]) },
    'update_appointment' => ->(args) { args[:appointment_id].presence&.to_s },
    'cancel_appointment' => ->(args) { args[:appointment_id].presence&.to_s },
    'add_label_to_conversation' => ->(args) { label_target(args[:label_name]) },
    'remove_label_from_conversation' => ->(args) { label_target(args[:label_name]) },
    'add_private_note' => ->(args) { note_target(args[:note] || args[:content]) },
    'add_contact_note' => ->(args) { note_target(args[:note] || args[:content]) },
    'update_priority' => ->(args) { label_target(args[:priority]) }
  }.freeze

  module_function

  # nil when the call has no target of its own: the person of the conversation, or a tool that is claimed as a whole.
  def of(tool_name, arguments)
    extractor = EXTRACTORS[Captain::Runtime::ToolFailure.canonical_name(tool_name)]
    extractor&.call(arguments.to_h.deep_symbolize_keys)
  rescue StandardError
    nil
  end

  def label_target(label_name)
    label_name.to_s.strip.downcase.presence
  end

  def note_target(content)
    normalized = content.to_s.squish.downcase
    Digest::SHA256.hexdigest(normalized) if normalized.present?
  end

  # The patient parameter of a booking: the same words for the same person, whatever the case or the spaces.
  def person(patient)
    return unless patient.is_a?(Hash)

    fields = patient.deep_symbolize_keys.slice(*PERSON_FIELDS).transform_values { |value| value.to_s.squish.downcase }.compact_blank
    Digest::SHA256.hexdigest(JSON.generate(fields.sort.to_h)) if fields.present?
  end
end
