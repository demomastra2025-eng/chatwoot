# frozen_string_literal: true

class Reports::EndToEnd::RevenueLedger
  def self.fetch_appointments(account_id:, where_sql:, binds:, inbox_id: nil)
    base = Reports::EndToEnd::LedgerSqlQueries::APPOINTMENTS_SQL
    sql = ActiveRecord::Base.sanitize_sql_array(["#{base} AND (#{where_sql})", binds.merge(account_id: account_id, inbox_id: inbox_id)])
    ActiveRecord::Base.connection.select_all(sql, 'EndToEnd Appointments').map { |row| Reports::EndToEnd::LedgerRowParser.cast_appointment(row) }
  end

  def self.fetch_deals(account_id:, where_sql:, binds:, inbox_id: nil, pipeline_id: nil)
    base = Reports::EndToEnd::LedgerSqlQueries::DEALS_SQL
    full_binds = binds.merge(account_id: account_id, inbox_id: inbox_id, pipeline_id: pipeline_id)
    sql = ActiveRecord::Base.sanitize_sql_array(["#{base} AND (#{where_sql})", full_binds])
    ActiveRecord::Base.connection.select_all(sql, 'EndToEnd Deals').map { |row| Reports::EndToEnd::LedgerRowParser.cast_deal(row) }
  end

  def self.fetch_kaspi_payments(account_id:, where_sql:, binds:, inbox_id: nil)
    base = Reports::EndToEnd::LedgerSqlQueries::KASPI_SQL
    sql = ActiveRecord::Base.sanitize_sql_array(["#{base} AND (#{where_sql})", binds.merge(account_id: account_id, inbox_id: inbox_id)])
    ActiveRecord::Base.connection.select_all(sql, 'EndToEnd Kaspi').map { |row| Reports::EndToEnd::LedgerRowParser.cast_kaspi(row) }
  end

  def self.commercial_units(appointments: [], deals: [], kaspi_payments: [])
    appts = appointments.uniq { |item| item[:id] }
    dls = deals.uniq { |item| item[:id] }
    kaspis = kaspi_payments.uniq { |item| item[:id] }
    by_appt, by_deal, standalone = partition_kaspi(appts, dls, kaspis)
    cluster_units(appts, dls, kaspis, by_appt, by_deal) + standalone_units(standalone)
  end

  def self.summarize(appointments: [], deals: [], kaspi_payments: [])
    kaspis = kaspi_payments.uniq { |item| item[:id] }
    units = commercial_units(appointments: appointments, deals: deals, kaspi_payments: kaspis)
    build_summary_hash(units, kaspis)
  end

  class << self
    private

    def build_summary_hash(units, kaspis)
      appt_rev = units.sum { |unit| unit[:appointments_revenue_kzt] }
      deal_rev = units.sum { |unit| unit[:deals_revenue_kzt] }
      standalone_kzt = units.sum { |unit| unit[:standalone_kaspi_paid_kzt] }
      appt_lost = units.sum { |unit| unit[:appointments_lost_revenue_kzt] }
      deal_lost = units.sum { |unit| unit[:lost_deals_revenue_kzt] }
      {
        revenue_kzt: appt_rev + deal_rev + standalone_kzt,
        appointments_revenue_kzt: appt_rev, deals_revenue_kzt: deal_rev,
        kaspi_paid_kzt: kaspis.sum { |pay| pay[:net_amount_kzt].to_i }, kaspi_paid_count: kaspis.size,
        standalone_kaspi_paid_kzt: standalone_kzt,
        lost_revenue_kzt: appt_lost + deal_lost,
        appointments_lost_revenue_kzt: appt_lost, lost_deals_revenue_kzt: deal_lost
      }
    end

    def partition_kaspi(appts, dls, kaspis)
      appt_ids = appts.to_set { |item| item[:id] }
      deals_by_id = dls.index_by { |item| item[:id] }
      won_by_conv = dls.select { |item| item[:outcome] == 'won' && item[:conversation_id] }.group_by { |item| item[:conversation_id] }
      by_appt = Hash.new { |hash, key| hash[key] = [] }
      by_deal = Hash.new { |hash, key| hash[key] = [] }
      standalone = []
      kaspis.each { |pay| route_kaspi_payment(pay, appt_ids, deals_by_id, won_by_conv, by_appt, by_deal, standalone) }
      [by_appt, by_deal, standalone]
    end

    def route_kaspi_payment(pay, appt_ids, deals_by_id, won_by_conv, by_appt, by_deal, standalone) # rubocop:disable Metrics/ParameterLists
      if pay[:appointment_id] && appt_ids.include?(pay[:appointment_id])
        by_appt[pay[:appointment_id]] << pay
      elsif pay[:crm_deal_id] && deals_by_id.key?(pay[:crm_deal_id])
        by_deal[pay[:crm_deal_id]] << pay
      elsif pay[:conversation_id] && won_by_conv.key?(pay[:conversation_id])
        by_deal[won_by_conv[pay[:conversation_id]].first[:id]] << pay
      else
        standalone << pay
      end
    end

    def cluster_units(appts, dls, kaspis, by_appt, by_deal)
      connected_components(appts, dls, kaspis).map do |c_appts, c_deals|
        build_cluster_unit(c_appts, c_deals, by_appt, by_deal)
      end
    end

    def connected_components(appts, dls, kaspis)
      appts_by_id = appts.index_by { |item| item[:id] }
      deals_by_id = dls.index_by { |item| item[:id] }
      adj = build_cluster_adjacency(appts, dls, kaspis, appts_by_id, deals_by_id)
      nodes = appts.map { |a| [:appt, a[:id]] } + dls.map { |d| [:deal, d[:id]] }
      collect_components(nodes, adj, appts_by_id, deals_by_id)
    end

    def build_cluster_adjacency(appts, dls, kaspis, appts_by_id, deals_by_id)
      adj = Hash.new { |hash, key| hash[key] = [] }
      link_appt_deals(adj, appts, deals_by_id)
      link_deal_appts(adj, dls, appts_by_id)
      link_kaspi_pairs(adj, kaspis, appts_by_id, deals_by_id)
      adj
    end

    def link_appt_deals(adj, appts, deals_by_id)
      appts.each { |a| link_nodes(adj, [:appt, a[:id]], [:deal, a[:crm_deal_id]]) if deals_by_id.key?(a[:crm_deal_id]) }
    end

    def link_deal_appts(adj, dls, appts_by_id)
      dls.each { |d| link_nodes(adj, [:deal, d[:id]], [:appt, d[:selected_appointment_id]]) if appts_by_id.key?(d[:selected_appointment_id]) }
    end

    def link_kaspi_pairs(adj, kaspis, appts_by_id, deals_by_id)
      kaspis.each do |pay|
        next unless appts_by_id.key?(pay[:appointment_id]) && deals_by_id.key?(pay[:crm_deal_id])

        link_nodes(adj, [:appt, pay[:appointment_id]], [:deal, pay[:crm_deal_id]])
      end
    end

    def link_nodes(adj, lhs, rhs)
      adj[lhs] << rhs
      adj[rhs] << lhs
    end

    def collect_components(nodes, adj, appts_by_id, deals_by_id)
      visited = Set.new
      nodes.each_with_object([]) do |start_node, comps|
        next if visited.include?(start_node)

        comp_nodes = bfs_component(start_node, adj, visited)
        c_appts = comp_nodes.filter_map { |pair| appts_by_id[pair[1]] if pair[0] == :appt }
        c_deals = comp_nodes.filter_map { |pair| deals_by_id[pair[1]] if pair[0] == :deal }
        comps << [c_appts, c_deals]
      end
    end

    def bfs_component(start_node, adj, visited)
      visited.add(start_node)
      queue = [start_node]
      idx = 0
      while idx < queue.size
        adj[queue[idx]].each do |neighbor|
          next if visited.include?(neighbor)

          visited.add(neighbor)
          queue << neighbor
        end
        idx += 1
      end
      queue
    end

    def build_cluster_unit(c_appts, c_deals, by_appt, by_deal)
      c_kaspis = cluster_kaspi_list(c_appts, c_deals, by_appt, by_deal)
      appt_rev = cluster_appt_revenue(c_appts, by_appt)
      appt_lost = c_appts.sum { |a| a[:true_no_show] ? a[:price_kzt].to_i : 0 }
      deal_rev = cluster_net_deal_rev(c_deals, c_kaspis, appt_rev)
      deal_lost = cluster_net_deal_lost(c_deals, appt_lost)
      {
        kind: :cluster, appointments: c_appts, deals: c_deals, kaspi_payments: c_kaspis,
        appointments_revenue_kzt: appt_rev, deals_revenue_kzt: deal_rev, standalone_kaspi_paid_kzt: 0,
        revenue_kzt: appt_rev + deal_rev, revenue_tranches: Reports::EndToEnd::RevenueTranches.build(c_appts, c_deals, c_kaspis),
        appointments_lost_revenue_kzt: appt_lost, lost_deals_revenue_kzt: deal_lost, lost_revenue_kzt: appt_lost + deal_lost
      }
    end

    def cluster_kaspi_list(c_appts, c_deals, by_appt, by_deal)
      (c_appts.flat_map { |a| by_appt[a[:id]] } + c_deals.flat_map { |d| by_deal[d[:id]] }).uniq { |p| p[:id] }
    end

    def cluster_appt_revenue(c_appts, by_appt)
      c_appts.sum do |appt|
        [appt[:completed] ? appt[:price_kzt].to_i : 0, by_appt[appt[:id]].sum { |pay| pay[:net_amount_kzt].to_i }].max
      end
    end

    def cluster_net_deal_rev(c_deals, c_kaspis, appt_rev)
      won_kzt = c_deals.select { |d| d[:outcome] == 'won' }.sum { |d| d[:amount_kzt].to_i }
      kaspi_kzt = c_kaspis.sum { |p| p[:net_amount_kzt].to_i }
      [[won_kzt - appt_rev, 0].max, [kaspi_kzt - appt_rev, 0].max].max
    end

    def cluster_net_deal_lost(c_deals, appt_lost)
      lost_kzt = c_deals.select { |d| d[:outcome] == 'lost' }.sum { |d| d[:amount_kzt].to_i }
      [lost_kzt - appt_lost, 0].max
    end

    def standalone_units(standalone)
      standalone.map do |pay|
        amt = pay[:net_amount_kzt].to_i
        {
          kind: :standalone_kaspi, appointments: [], deals: [], kaspi_payments: [pay],
          appointments_revenue_kzt: 0, deals_revenue_kzt: 0, standalone_kaspi_paid_kzt: amt, revenue_kzt: amt,
          revenue_tranches: [{ at: pay[:effective_at], amount_kzt: amt }],
          appointments_lost_revenue_kzt: 0, lost_deals_revenue_kzt: 0, lost_revenue_kzt: 0
        }
      end
    end
  end
end
