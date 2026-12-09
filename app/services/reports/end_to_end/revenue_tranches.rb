# frozen_string_literal: true

class Reports::EndToEnd::RevenueTranches
  class << self
    def build(appts, deals, payments)
      tranches = visit_payment_tranches(appts, payments)
      # Reserve all visit/payment revenue before assigning any deal remainder, even for an earlier win.
      recognized = tranches.sum { |tranche| tranche[:amount_kzt] }
      won_total = 0
      deals.select { |deal| deal[:outcome] == 'won' }.sort_by { |deal| won_at(deal) }.each do |deal|
        won_total += deal[:amount_kzt].to_i
        amount = [won_total - recognized, 0].max
        tranches << { at: won_at(deal), amount_kzt: amount } if amount.positive?
        recognized += amount
      end
      tranches
    end

    private

    def won_at(deal) = deal[:closed_at] || deal[:updated_at] || deal[:created_at]

    def recognition_events(appts, payments)
      events = appts.select { |appt| appt[:completed] }.map { |appt| [appt[:starts_at] || appt[:created_at], :visit, appt] }
      events += payments.map { |pay| [pay[:effective_at], :payment, pay] }
      events.sort_by { |at, kind, record| [at || Time.zone.at(0), kind.to_s, record[:id]] }
    end

    def visit_payment_tranches(appts, payments)
      state = { visits: Hash.new(0), paid: Hash.new(0), appointments: 0, payments: 0, recognized: 0 }
      appt_ids = appts.to_set { |appt| appt[:id] }
      recognition_events(appts, payments).filter_map do |at, kind, record|
        update_recognition_state(state, kind, record, appt_ids)
        total = [state[:appointments], state[:payments]].max
        amount = total - state[:recognized]
        state[:recognized] = total
        { at: at, amount_kzt: amount } if amount.positive?
      end
    end

    def update_recognition_state(state, kind, record, appt_ids)
      id = kind == :visit ? record[:id] : record[:appointment_id]
      visits, paid = state.values_at(:visits, :paid)
      before = [visits[id], paid[id]].max
      if kind == :visit
        visits[id] = record[:price_kzt].to_i
      else
        state[:payments] += record[:net_amount_kzt].to_i
        paid[id] += record[:net_amount_kzt].to_i if appt_ids.include?(id)
      end
      state[:appointments] += [visits[id], paid[id]].max - before
    end
  end
end
