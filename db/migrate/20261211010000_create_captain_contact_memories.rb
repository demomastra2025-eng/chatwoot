# frozen_string_literal: true

class CreateCaptainContactMemories < ActiveRecord::Migration[7.1]
  def up
    execute "SET LOCAL lock_timeout = '4s'"
    execute "SET LOCAL statement_timeout = '5s'"

    create_table :captain_contact_memories do |t|
      t.references :account, null: false, index: false
      t.references :contact, null: false, index: false
      t.jsonb :profile, null: false, default: {}
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end

    add_index :captain_contact_memories,
              [:account_id, :contact_id],
              unique: true,
              name: 'idx_captain_contact_memories_account_contact'
    add_index :captain_contact_memories,
              :contact_id,
              unique: true,
              name: 'idx_captain_contact_memories_contact'

    add_validated_foreign_keys
  end

  def down
    execute "SET LOCAL lock_timeout = '4s'"
    execute "SET LOCAL statement_timeout = '5s'"
    drop_table :captain_contact_memories, if_exists: true
  end

  private

  def add_validated_foreign_keys
    add_foreign_key :captain_contact_memories, :accounts, column: :account_id, on_delete: :cascade, validate: false
    validate_foreign_key :captain_contact_memories, :accounts, column: :account_id
    add_foreign_key :captain_contact_memories, :contacts, column: :contact_id, on_delete: :cascade, validate: false
    validate_foreign_key :captain_contact_memories, :contacts, column: :contact_id
  end
end
