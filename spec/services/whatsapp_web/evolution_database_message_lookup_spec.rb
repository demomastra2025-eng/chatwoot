require 'rails_helper'

RSpec.describe WhatsappWeb::EvolutionDatabaseMessageLookup do
  def pg_base_url_from_active_record
    ar_cfg = ActiveRecord::Base.connection_db_config.configuration_hash
    user = CGI.escape((ar_cfg[:username] || 'postgres').to_s)
    pass = ar_cfg[:password].present? ? ":#{CGI.escape(ar_cfg[:password].to_s)}" : ''
    host = ar_cfg[:host] || '127.0.0.1'
    port = ar_cfg[:port] || 5432
    "postgresql://#{user}#{pass}@#{host}:#{port}/#{ar_cfg[:database]}"
  end

  def seed_schema!(conn, schema)
    conn.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    conn.exec("CREATE SCHEMA #{schema}")
    conn.exec("CREATE TABLE #{schema}.\"Instance\" (\"id\" text PRIMARY KEY, \"name\" text)")
    conn.exec(
      "CREATE TABLE #{schema}.\"Message\" (\"id\" text PRIMARY KEY, \"key\" jsonb, \"message\" jsonb, " \
      '"messageType" text, "messageTimestamp" integer, "instanceId" text)'
    )
    conn.exec_params("INSERT INTO #{schema}.\"Instance\" (\"id\", \"name\") VALUES ($1, $2), ($3, $4)",
                     %w[inst-a onelink-waweb-instance-a inst-b onelink-waweb-instance-b])
    conn.exec_params(
      "INSERT INTO #{schema}.\"Message\" (\"id\", \"key\", \"message\", \"messageType\", \"messageTimestamp\", \"instanceId\") " \
      'VALUES ($1, $2::jsonb, $3::jsonb, $4, $5, $6), ($7, $8::jsonb, $9::jsonb, $10, $11, $12)',
      [
        'row-b', { id: 'SHARED_OR_B_ONLY_ID', fromMe: true }.to_json, { conversation: 'Belongs to B' }.to_json,
        'conversation', 1_750_000_000, 'inst-b',
        'row-orphan', { id: 'ORPHAN_ID', fromMe: true }.to_json, { conversation: 'No instance' }.to_json,
        'conversation', 1_750_000_001, nil
      ]
    )
  end

  describe '#lookup' do
    it 'strictly scopes external database_url lookups to Instance.name and never falls back to another instance' do
      base_url = pg_base_url_from_active_record
      conn = PG.connect(base_url)
      seed_schema!(conn, 'evolution_lookup_spec_ext')

      lookup = described_class.new(database_url: "#{base_url}?schema=evolution_lookup_spec_ext")

      expect(lookup.lookup(source_id: 'SHARED_OR_B_ONLY_ID', instance_name: 'onelink-waweb-instance-a')).to be_nil
      expect(lookup.lookup(source_id: 'ORPHAN_ID', instance_name: 'onelink-waweb-instance-a')).to be_nil

      match = lookup.lookup(source_id: 'SHARED_OR_B_ONLY_ID', instance_name: 'onelink-waweb-instance-b')
      expect(match).to include(
        'messageType' => 'conversation',
        'messageTimestamp' => 1_750_000_000,
        'message' => { 'conversation' => 'Belongs to B' }
      )
    ensure
      conn&.exec('DROP SCHEMA IF EXISTS evolution_lookup_spec_ext CASCADE')
      conn&.close
    end

    it 'strictly scopes same-Postgres lookups to Instance.name and returns nil if Instance table is absent' do
      ar_conn = ActiveRecord::Base.connection
      ar_conn.execute('DROP SCHEMA IF EXISTS evolution_api CASCADE')
      ar_conn.execute('CREATE SCHEMA evolution_api')
      ar_conn.execute('CREATE TABLE evolution_api."Instance" ("id" text PRIMARY KEY, "name" text)')
      ar_conn.execute(
        'CREATE TABLE evolution_api."Message" ("id" text PRIMARY KEY, "key" jsonb, "message" jsonb, ' \
        '"messageType" text, "messageTimestamp" integer, "instanceId" text)'
      )
      ar_conn.exec_query(
        'INSERT INTO evolution_api."Instance" ("id", "name") VALUES ($1, $2)',
        'SeedInstance',
        %w[inst-b onelink-waweb-instance-b]
      )
      ar_conn.exec_query(
        'INSERT INTO evolution_api."Message" ("id", "key", "message", "messageType", "messageTimestamp", "instanceId") ' \
        'VALUES ($1, $2::jsonb, $3::jsonb, $4, $5, $6)',
        'SeedMessage',
        ['row-b', { id: 'SAME_DB_B_ONLY', fromMe: true }.to_json, { conversation: 'Same DB B' }.to_json, 'conversation', 1_750_000_100, 'inst-b']
      )

      lookup = described_class.new(database_url: nil)
      expect(lookup.lookup(source_id: 'SAME_DB_B_ONLY', instance_name: 'onelink-waweb-instance-a')).to be_nil
      expect(lookup.lookup(source_id: 'SAME_DB_B_ONLY', instance_name: 'onelink-waweb-instance-b')).to include(
        'messageTimestamp' => 1_750_000_100
      )

      ar_conn.execute('DROP TABLE evolution_api."Instance"')
      expect(lookup.lookup(source_id: 'SAME_DB_B_ONLY', instance_name: 'onelink-waweb-instance-b')).to be_nil
    ensure
      ar_conn&.execute('DROP SCHEMA IF EXISTS evolution_api CASCADE')
    end
  end
end
