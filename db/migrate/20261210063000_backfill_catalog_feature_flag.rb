class BackfillCatalogFeatureFlag < ActiveRecord::Migration[7.1]
  def up
    execute <<~SQL.squish
      UPDATE accounts
      SET feature_flags_overflow = COALESCE(feature_flags_overflow, '[]'::jsonb) || '["catalog"]'::jsonb
      WHERE NOT (COALESCE(feature_flags_overflow, '[]'::jsonb) ? 'catalog')
    SQL
  end

  def down
    execute <<~SQL.squish
      UPDATE accounts
      SET feature_flags_overflow = COALESCE(feature_flags_overflow, '[]'::jsonb) - 'catalog'
      WHERE COALESCE(feature_flags_overflow, '[]'::jsonb) ? 'catalog'
    SQL
  end
end
