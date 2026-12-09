require 'rails_helper'
require Rails.root.join('db/migrate/20261204100500_add_contact_and_appointment_to_crm_tasks')

RSpec.describe AddContactAndAppointmentToCrmTasks, type: :migration do
  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }

  def index_valid?(name)
    value = connection.select_value(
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

  def fk_validated?(column)
    fk = connection.foreign_keys(:crm_tasks).find { |item| item.column == column.to_s }
    return false unless fk

    value = connection.select_value(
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

  self.use_transactional_tests = false

  after do
    ActiveRecord::Migration.suppress_messages { migration.up }
    connection.clear_cache!
    connection.schema_cache.clear_data_source_cache!('crm_tasks')
    Crm::Task.reset_column_information
  end

  it 'rebuilds an invalid concurrent index and validates a NOT VALID foreign key on retry' do
    ActiveRecord::Migration.suppress_messages { migration.down }
    ActiveRecord::Migration.suppress_messages { migration.up }

    connection.execute("UPDATE pg_index SET indisvalid = FALSE WHERE indexrelid = 'index_crm_tasks_on_account_contact'::regclass")
    contact_fk = connection.foreign_keys(:crm_tasks).find { |fk| fk.column == 'contact_id' }
    connection.remove_foreign_key :crm_tasks, name: contact_fk.name
    connection.add_foreign_key :crm_tasks, :contacts, column: :contact_id, on_delete: :nullify, validate: false

    expect(index_valid?('index_crm_tasks_on_account_contact')).to be(false)
    expect(fk_validated?(:contact_id)).to be(false)

    ActiveRecord::Migration.suppress_messages { migration.up }

    described_class::INDEX_DEFINITIONS.each do |_c1, _c2, name, _cond|
      expect(index_valid?(name)).to be(true)
    end
    expect(fk_validated?(:contact_id)).to be(true)
    expect(fk_validated?(:appointment_id)).to be(true)
  end
end
