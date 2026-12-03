# frozen_string_literal: true

# Partitions detached post-end redial legs into distinct logical calls by
# confirmed physical_call_id, operator profile, and actual ring-interval overlap.
class Telephony::PostEndRedialDetacher::GroupPartitioner
  class << self
    def partition(candidates)
      candidates.each_with_object([]) do |leg, groups|
        target = groups.find { |group| accepts?(group, leg) }
        target ? target << leg : groups << [leg]
      end
    end

    private

    def accepts?(group, leg)
      return false if group.any? { |member| conflicting_physical_id?(member, leg) }
      return true if group.any? { |member| matching_physical_id?(member, leg) }

      overlapping_phone_legs?(group, leg)
    end

    def overlapping_phone_legs?(group, leg)
      return false if numberless_leg?(leg) || group.any? { |member| numberless_leg?(member) }
      return false if group_has_profile?(group, leg)

      group.any? { |member| overlapping_intervals?(member, leg) }
    end

    def numberless_leg?(leg) = Telephony::SiblingLegGrouping.caller_digits(leg.from_number).blank?

    def group_has_profile?(group, leg)
      profile_id = detacher_helper(:leg_profile_id, leg)
      profile_id.present? && group.any? { |member| detacher_helper(:leg_profile_id, member) == profile_id }
    end

    def matching_physical_id?(left_leg, right_leg)
      left = detacher_helper(:leg_physical_id, left_leg)
      right = detacher_helper(:leg_physical_id, right_leg)
      left.present? && right.present? && left == right
    end

    def conflicting_physical_id?(left_leg, right_leg)
      left = detacher_helper(:leg_physical_id, left_leg)
      right = detacher_helper(:leg_physical_id, right_leg)
      left.present? && right.present? && left != right
    end

    def overlapping_intervals?(left_leg, right_leg)
      left = detacher_helper(:leg_ring_interval, left_leg)
      right = detacher_helper(:leg_ring_interval, right_leg)
      return false if left.blank? || right.blank?
      return false if (left[0] - right[0]).abs > Telephony::SiblingLegGrouping::SIBLING_LEG_WINDOW

      intervals_overlap?(left, right)
    end

    def intervals_overlap?(left, right)
      return closed_overlap?(left, right) if left[1].present? && right[1].present?
      return true if left[1].blank? && right[1].blank?

      closed_and_open_overlap?(left, right)
    end

    def closed_and_open_overlap?(left, right)
      closed = left[1].present? ? left : right
      open = left[1].present? ? right : left
      open[0] < closed[1] || (closed[0] == closed[1] && open[0] == closed[0])
    end

    def closed_overlap?(left, right)
      return left[0] <= right[1] && right[0] <= left[1] if left[0] == left[1] || right[0] == right[1]

      left[0] < right[1] && right[0] < left[1]
    end

    def detacher_helper(name, leg)
      Telephony::PostEndRedialDetacher.send(name, leg)
    end
  end
end
