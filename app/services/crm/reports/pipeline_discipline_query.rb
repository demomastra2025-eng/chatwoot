class Crm::Reports::PipelineDisciplineQuery
  OPEN_TASK_CATEGORIES = %w[open in_progress].freeze

  attr_reader :account, :open_deals_scope, :currency

  def initialize(account:, open_deals_scope:, currency:)
    @account = account
    @open_deals_scope = open_deals_scope
    @currency = currency
  end

  def total_without_next_action
    tenant_scoped_open_deals
      .where(waiting_until: nil)
      .where("NOT EXISTS (#{open_tasks_exists_sql})")
      .count
  end

  def perform
    rows = fetch_grouped_rows
    owner_names = resolve_owner_names(rows)
    mapped = rows.map { |row| serialize_row(row, owner_names) }
    mapped.sort_by do |row|
      [-row[:deals_without_next_action_count], -row[:at_risk_amount_minor], row[:stage_position]]
    end
  end

  private

  def open_tasks_exists_sql
    account.crm_tasks
           .where(archived_at: nil)
           .joins(:status)
           .where(crm_task_statuses: { account_id: account.id, category: OPEN_TASK_CATEGORIES })
           .where('crm_tasks.deal_id = crm_deals.id')
           .select('1')
           .reorder(nil)
           .to_sql
  end

  def active_visit_join_sql
    sql = <<~SQL.squish
      LEFT JOIN crm_stage_visits active_visits
        ON active_visits.deal_id = crm_deals.id
        AND active_visits.stage_id = crm_deals.stage_id
        AND active_visits.exited_at IS NULL
        AND active_visits.account_id = ?
    SQL
    ActiveRecord::Base.sanitize_sql_array([sql, account.id])
  end

  def select_projections
    conn = ActiveRecord::Base.connection
    no_action = "crm_deals.waiting_until IS NULL AND NOT EXISTS (#{open_tasks_exists_sql})"
    at_risk = "((#{no_action}) OR (crm_deals.expected_close_on < #{conn.quote(Time.zone.today)}))"
    now_q = conn.quote(Time.current)
    risk_case = "CASE WHEN #{at_risk} AND crm_deals.currency = #{conn.quote(currency)} "
    risk_case += 'THEN COALESCE(crm_deals.amount_minor, 0) ELSE 0 END'
    [
      'crm_pipelines.id AS pipeline_id, crm_pipelines.name AS pipeline_name',
      'crm_stages.id AS stage_id, crm_stages.name AS stage_name, crm_stages.position AS stage_position',
      'crm_deals.owner_id AS owner_id, COUNT(*) AS open_deals_count',
      "SUM(CASE WHEN #{no_action} THEN 1 ELSE 0 END) AS no_action_count",
      "AVG(GREATEST(EXTRACT(EPOCH FROM (#{now_q}::timestamptz - COALESCE(active_visits.entered_at, crm_deals.created_at))), 0)) AS avg_seconds",
      "COALESCE(SUM(#{risk_case}), 0) AS risk_minor"
    ]
  end

  def tenant_scoped_open_deals
    open_deals_scope.where(
      crm_deals: { account_id: account.id },
      crm_pipelines: { account_id: account.id },
      crm_stages: { account_id: account.id }
    )
  end

  def fetch_grouped_rows
    query = tenant_scoped_open_deals
            .joins(active_visit_join_sql)
            .select(*select_projections)
            .group(
              'crm_pipelines.id', 'crm_pipelines.name',
              'crm_stages.id', 'crm_stages.name', 'crm_stages.position',
              'crm_deals.owner_id'
            )
    ActiveRecord::Base.connection.select_all(query.to_sql).to_a
  end

  def resolve_owner_names(rows)
    ids = rows.filter_map { |row| row['owner_id']&.to_i }.uniq
    return {} if ids.empty?

    account.users.where(id: ids).pluck(:id, :name, :email).to_h do |id, name, email|
      [id, name.presence || email]
    end
  end

  def serialize_row(row, owner_names)
    owner_id = row['owner_id']&.to_i
    {
      pipeline_id: row['pipeline_id'].to_i,
      pipeline_name: row['pipeline_name'],
      stage_id: row['stage_id'].to_i,
      stage_name: row['stage_name'],
      stage_position: row['stage_position'].to_i,
      owner_id: owner_id,
      owner_name: owner_id ? owner_names[owner_id] : nil,
      open_deals_count: row['open_deals_count'].to_i,
      deals_without_next_action_count: row['no_action_count'].to_i,
      avg_stage_duration_seconds: row['avg_seconds']&.to_f&.round || 0,
      at_risk_amount_minor: row['risk_minor'].to_i
    }
  end
end
