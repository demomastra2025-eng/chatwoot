class AddColorToCrmTaskTypes < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  DEFAULT_COLOR = '#0D9488'.freeze

  STANDARD_COLORS = {
    'task' => '#0D9488',
    'задача' => '#0D9488',
    'тапсырма' => '#0D9488',
    'call' => '#D97706',
    'звонок' => '#D97706',
    'қоңырау' => '#D97706',
    'meeting' => '#6366F1',
    'встреча' => '#6366F1',
    'кездесу' => '#6366F1',
    'message' => '#2563EB',
    'сообщение' => '#2563EB',
    'хабарлама' => '#2563EB',
    'touch' => '#E11D48',
    'reminder' => '#E11D48',
    'напоминание' => '#E11D48',
    'касание' => '#E11D48',
    'еске салу' => '#E11D48'
  }.freeze

  def up
    add_column :crm_task_types, :color, :string, null: false, default: DEFAULT_COLOR unless column_exists?(:crm_task_types, :color)

    say_with_time 'Backfilling CRM task type colors' do
      backfill_colors
    end
  end

  def down
    remove_column :crm_task_types, :color if column_exists?(:crm_task_types, :color)
  end

  private

  def backfill_colors
    palette = STANDARD_COLORS.map { |key, color| "(#{connection.quote(key)}, #{connection.quote(color)})" }.join(', ')
    default = connection.quote(DEFAULT_COLOR)
    execute(<<~SQL.squish)
      WITH colors(key, color) AS (VALUES #{palette}),
      desired AS (
        SELECT types.id, COALESCE(by_code.color, by_name.color) AS color
        FROM crm_task_types types
        LEFT JOIN colors by_code ON by_code.key = LOWER(BTRIM(types.code))
        LEFT JOIN colors by_name ON by_name.key = LOWER(BTRIM(types.name))
      )
      UPDATE crm_task_types types
      SET color = desired.color
      FROM desired
      WHERE types.id = desired.id AND types.color = #{default}
        AND desired.color IS NOT NULL AND desired.color <> types.color
    SQL
  end
end
