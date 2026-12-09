class AddContactAndAppointmentToCrmTasks < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  INDEX_DEFINITIONS = [
    [:account_id, :contact_id, 'index_crm_tasks_on_account_contact', 'contact_id IS NOT NULL'],
    [:account_id, :appointment_id, 'index_crm_tasks_on_account_appointment', 'appointment_id IS NOT NULL'],
    [:contact_id, nil, 'index_crm_tasks_on_contact_id', 'contact_id IS NOT NULL'],
    [:appointment_id, nil, 'index_crm_tasks_on_appointment_id', 'appointment_id IS NOT NULL']
  ].freeze

  def up
    add_column :crm_tasks, :contact_id, :bigint unless column_exists?(:crm_tasks, :contact_id)
    add_column :crm_tasks, :appointment_id, :bigint unless column_exists?(:crm_tasks, :appointment_id)

    add_crm_task_indexes
    add_crm_task_foreign_key(:contacts, :contact_id)
    add_crm_task_foreign_key(:scheduling_appointments, :appointment_id)
  end

  def down
    remove_crm_task_foreign_key(:scheduling_appointments, :appointment_id)
    remove_crm_task_foreign_key(:contacts, :contact_id)
    remove_crm_task_indexes

    remove_column :crm_tasks, :appointment_id if column_exists?(:crm_tasks, :appointment_id)
    remove_column :crm_tasks, :contact_id if column_exists?(:crm_tasks, :contact_id)
  end

  private

  def add_crm_task_indexes
    INDEX_DEFINITIONS.each do |col1, col2, name, condition|
      if index_name_exists?(:crm_tasks, name)
        next if index_valid?(name)

        remove_index :crm_tasks, name: name, algorithm: :concurrently
      end

      columns = col2 ? [col1, col2] : col1
      add_index :crm_tasks, columns, name: name, where: condition, algorithm: :concurrently
    end
  end

  def remove_crm_task_indexes
    INDEX_DEFINITIONS.reverse_each do |_col1, _col2, name, _condition|
      next unless index_name_exists?(:crm_tasks, name)

      remove_index :crm_tasks, name: name, algorithm: :concurrently
    end
  end

  def add_crm_task_foreign_key(to_table, column)
    add_unvalidated_crm_task_foreign_key(to_table, column) unless foreign_key_exists?(:crm_tasks, to_table, column: column)

    validate_foreign_key :crm_tasks, to_table, column: column unless foreign_key_validated?(to_table, column)
  end

  def add_unvalidated_crm_task_foreign_key(to_table, column)
    execute "SET lock_timeout = '5s'"
    add_foreign_key :crm_tasks, to_table, column: column, on_delete: :nullify, validate: false
  ensure
    execute 'RESET lock_timeout'
  end

  def remove_crm_task_foreign_key(to_table, column)
    return unless foreign_key_exists?(:crm_tasks, to_table, column: column)

    remove_foreign_key :crm_tasks, to_table, column: column
  end

  def index_valid?(name)
    value = select_value(
      ActiveRecord::Base.sanitize_sql_array(
        [<<~SQL.squish, name]
          SELECT i.indisvalid
          FROM pg_index i
          JOIN pg_class idx ON idx.oid = i.indexrelid
          WHERE i.indrelid = 'crm_tasks'::regclass
            AND idx.relname = ?
        SQL
      )
    )
    ActiveModel::Type::Boolean.new.cast(value) == true
  end

  def foreign_key_validated?(to_table, column)
    fk = foreign_keys(:crm_tasks).find do |item|
      item.to_table == to_table.to_s && item.column == column.to_s
    end
    return false unless fk

    value = select_value(
      ActiveRecord::Base.sanitize_sql_array(
        [<<~SQL.squish, fk.name]
          SELECT c.convalidated
          FROM pg_constraint c
          WHERE c.conrelid = 'crm_tasks'::regclass
            AND c.conname = ?
        SQL
      )
    )
    ActiveModel::Type::Boolean.new.cast(value) == true
  end
end
