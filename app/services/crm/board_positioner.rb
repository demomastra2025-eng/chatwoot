class Crm::BoardPositioner
  class << self
    def normalize!(scope:)
      new(scope: scope).normalize!
    end

    def place!(scope:, record:, target_position:)
      new(scope: scope, record: record, target_position: target_position).place!
    end
  end

  def initialize(scope:, record: nil, target_position: nil)
    @scope = scope
    @record = record
    @target_position = target_position
  end

  def normalize!
    persist_positions!(ordered_records)
  end

  def place!
    records = ordered_records.reject { |item| item.id == record.id }
    records.insert(normalized_index(records.length), record)
    persist_positions!(records)
  end

  private

  attr_reader :record, :scope, :target_position

  def normalized_index(length)
    requested_position = target_position.to_i
    return length if requested_position <= 0

    (requested_position - 1).clamp(0, length)
  end

  def ordered_records
    scope.reorder(id: :asc).lock('FOR NO KEY UPDATE').to_a.sort_by { |item| [item.position.nil? ? 1 : 0, item.position.to_i, item.id] }
  end

  def persist_positions!(records)
    records.each_with_index do |item, index|
      next_position = index + 1
      next if item.position == next_position

      item.update_columns(position: next_position) # rubocop:disable Rails/SkipsModelValidations
      item.position = next_position
    end
  end
end
