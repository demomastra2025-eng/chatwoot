module Crm::Reports::FunnelsBreakdowns
  private

  def by_inbox
    select_by_inbox_rows.map { |row| build_by_inbox_row(row) }.sort_by do |item|
      [-item[:won_amount_minor], -item[:won_deals_count], -item[:created_deals_count]]
    end
  end

  def select_by_inbox_rows
    conn = ActiveRecord::Base.connection
    created_cond = period_between_sql('crm_deals.created_at')
    won_cond = "crm_stages.outcome = #{conn.quote('won')} AND #{period_between_sql('crm_deals.closed_at')}"
    conn.select_all(by_inbox_relation(created_cond, won_cond).to_sql)
  end

  def by_inbox_relation(created_cond, won_cond)
    conv_join = tenant_join_sql('INNER JOIN conversations breakdown_conv', 'breakdown_conv', 'crm_deals.originating_conversation_id')
    inbox_join = tenant_join_sql('INNER JOIN inboxes breakdown_inbox', 'breakdown_inbox', 'breakdown_conv.inbox_id')
    won_amt = "CASE WHEN #{won_cond} AND crm_deals.currency = #{quoted_currency} THEN COALESCE(crm_deals.amount_minor, 0) ELSE 0 END"
    active_deals_scope.joins(conv_join).joins(inbox_join).where("(#{created_cond}) OR (#{won_cond})").select(
      Arel.sql('breakdown_inbox.id AS inbox_id, breakdown_inbox.name AS inbox_name'),
      Arel.sql("SUM(CASE WHEN #{created_cond} THEN 1 ELSE 0 END) AS created_deals_count"),
      Arel.sql("SUM(CASE WHEN #{won_cond} THEN 1 ELSE 0 END) AS won_deals_count"),
      Arel.sql("COALESCE(SUM(#{won_amt}), 0) AS won_amount_minor")
    ).group('breakdown_inbox.id', 'breakdown_inbox.name')
  end

  def period_between_sql(column_sql)
    conn = ActiveRecord::Base.connection
    "#{column_sql} >= #{conn.quote(since_time)} AND #{column_sql} < #{conn.quote(until_time_exclusive)}"
  end

  def build_by_inbox_row(row)
    { inbox_id: row['inbox_id'].to_i, inbox_name: row['inbox_name'], created_deals_count: row['created_deals_count'].to_i,
      won_deals_count: row['won_deals_count'].to_i, won_amount_minor: row['won_amount_minor'].to_i, currency: currency }
  end

  def source_performance
    select_source_performance_rows.map { |row| build_source_performance_row(row) }.sort_by { |item| -item[:deal_count] }
  end

  def select_source_performance_rows
    source_expr = "COALESCE(NULLIF(LOWER(BTRIM(crm_deals.custom_attributes->>'source')), ''), 'manual')"
    sql = period_deals_scope.select(
      Arel.sql("#{source_expr} AS source"), Arel.sql('COUNT(*) AS deal_count'),
      Arel.sql("#{outcome_count_sql_string('open')} AS open_count"), Arel.sql("#{outcome_count_sql_string('won')} AS won_count"),
      Arel.sql("#{outcome_count_sql_string('lost')} AS lost_count"), Arel.sql("#{currency_amount_sum_sql_string} AS amount_minor"),
      Arel.sql("#{outcome_currency_amount_sum_sql_string('won')} AS won_amount_minor")
    ).group(Arel.sql(source_expr)).to_sql
    ActiveRecord::Base.connection.select_all(sql)
  end

  def build_source_performance_row(row)
    won_count = row['won_count'].to_i
    lost_count = row['lost_count'].to_i
    { source: row['source'], deal_count: row['deal_count'].to_i, open_count: row['open_count'].to_i,
      won_count: won_count, lost_count: lost_count, amount_minor: row['amount_minor'].to_i,
      won_amount_minor: row['won_amount_minor'].to_i, win_rate: percentage(won_count, won_count + lost_count) }
  end

  def owner_performance
    rows = select_owner_performance_rows
    owner_names = owner_names_for(rows.filter_map(&:first))
    rows.map { |row| build_owner_performance_row(row, owner_names) }.sort_by { |item| -item[:amount_minor] }.first(8)
  end

  def select_owner_performance_rows
    period_deals_scope.group(:owner_id).pluck(
      :owner_id, Arel.sql('COUNT(*)'), outcome_count_sql('open'), outcome_count_sql('won'), outcome_count_sql('lost'),
      currency_amount_sum_sql, outcome_currency_amount_sum_sql('won')
    )
  end

  def build_owner_performance_row(row, owner_names)
    owner_id, count, open_count, won_count, lost_count, amount, won_amount = row
    { owner_id: owner_id, owner_name: owner_names[owner_id], deal_count: count.to_i, open_count: open_count.to_i,
      won_count: won_count.to_i, lost_count: lost_count.to_i, amount_minor: amount.to_i, won_amount_minor: won_amount.to_i,
      win_rate: percentage(won_count, won_count.to_i + lost_count.to_i) }
  end

  def outcome_count_sql(outcome) = Arel.sql(outcome_count_sql_string(outcome))

  def outcome_count_sql_string(outcome)
    "SUM(CASE WHEN crm_stages.outcome = #{ActiveRecord::Base.connection.quote(outcome)} THEN 1 ELSE 0 END)"
  end

  def outcome_currency_amount_sum_sql(outcome) = Arel.sql(outcome_currency_amount_sum_sql_string(outcome))

  def outcome_currency_amount_sum_sql_string(outcome)
    quoted = ActiveRecord::Base.connection.quote(outcome)
    "COALESCE(SUM(CASE WHEN crm_stages.outcome = #{quoted} AND crm_deals.currency = #{quoted_currency} " \
      'THEN COALESCE(crm_deals.amount_minor, 0) ELSE 0 END), 0)'
  end

  def owner_names_for(owner_ids)
    return {} if owner_ids.blank?

    account.users.where(id: owner_ids).pluck(:id, :name, :email).to_h { |id, name, email| [id, name.presence || email] }
  end
end
