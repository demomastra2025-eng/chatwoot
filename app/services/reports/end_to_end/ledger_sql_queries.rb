# frozen_string_literal: true

class Reports::EndToEnd::LedgerSqlQueries
  RESCHEDULED_SQL = <<~SQL.squish.freeze
    sa.status = 'cancelled' AND EXISTS (
      SELECT 1 FROM scheduling_appointments rep
      WHERE rep.account_id = sa.account_id AND rep.contact_id = sa.contact_id AND rep.id <> sa.id
        AND rep.status IN ('completed', 'scheduled', 'confirmed')
        AND rep.starts_at BETWEEN (sa.starts_at - INTERVAL '7 days') AND (sa.starts_at + INTERVAL '7 days')
    )
  SQL

  REMOVED_AT_SQL = <<~SQL.squish.freeze
    CASE
      WHEN NULLIF(sa.custom_attributes ->> 'medelement_removed_at', '') IS NOT NULL
           AND (sa.custom_attributes ->> 'medelement_removed_at') ~ '^\\d{4}-\\d{2}-\\d{2}'
      THEN (sa.custom_attributes ->> 'medelement_removed_at')::timestamptz
      ELSE sa.updated_at
    END
  SQL

  EARLY_CANCELLED_SQL = <<~SQL.squish.freeze
    sa.status = 'cancelled' AND NOT (#{RESCHEDULED_SQL})
    AND (#{REMOVED_AT_SQL}) < (sa.starts_at - INTERVAL '1 hour')
  SQL

  TRUE_NO_SHOW_SQL = <<~SQL.squish.freeze
    sa.status = 'no_show' OR (
      sa.status = 'cancelled' AND NOT (#{RESCHEDULED_SQL})
      AND (#{REMOVED_AT_SQL}) >= (sa.starts_at - INTERVAL '1 hour')
    )
  SQL

  PRICE_KZT_SQL = 'CASE WHEN COALESCE(sa.service_amount, 0) > 0 THEN sa.service_amount::bigint ELSE COALESCE(ss.base_price, 0)::bigint END'

  APPOINTMENTS_SQL = <<~SQL.squish.freeze
    SELECT sa.id, COALESCE(sa.contact_id, sa.patient_contact_id) AS contact_id, sa.conversation_id, sa.crm_deal_id,
           sa.owner_id, sa.created_by_id, sa.resource_id, sa.service_id, sa.status, sa.source, sa.starts_at, sa.created_at,
           COALESCE(ss.name, NULLIF(sa.service_name_snapshot, ''), 'Без услуги') AS service_name,
           ss.category AS service_category, COALESCE(ss.base_price, 0)::bigint AS base_price_kzt,
           sr.name AS resource_name, sr.specialty AS resource_specialty, COALESCE(sr.active, false) AS resource_active,
           (#{PRICE_KZT_SQL}) AS price_kzt, (sa.status = 'completed') AS completed,
           (#{RESCHEDULED_SQL}) AS rescheduled, (#{EARLY_CANCELLED_SQL}) AS early_cancelled, (#{TRUE_NO_SHOW_SQL}) AS true_no_show,
           EXISTS (
             SELECT 1 FROM medelement_provider_commands c
             WHERE c.appointment_id = sa.id AND c.account_id = sa.account_id
               AND c.operation = 'create_reception'
               AND c.execution_state #>> '{request_snapshot,actor,type}' = 'Captain::Assistant'
           ) AS ai_command_created
    FROM scheduling_appointments sa
    LEFT JOIN scheduling_services ss ON ss.id = sa.service_id AND ss.account_id = sa.account_id
    LEFT JOIN scheduling_resources sr ON sr.id = sa.resource_id AND sr.account_id = sa.account_id
    WHERE sa.account_id = :account_id AND (:inbox_id IS NULL OR EXISTS (
      SELECT 1 FROM conversations conv
      WHERE conv.id = sa.conversation_id AND conv.account_id = sa.account_id AND conv.inbox_id = :inbox_id
    ))
  SQL

  DEALS_SQL = <<~SQL.squish.freeze
    SELECT d.id, COALESCE(dc.contact_id, conv.contact_id) AS contact_id, d.originating_conversation_id AS conversation_id,
           d.selected_appointment_id, d.owner_id, d.creator_id, d.pipeline_id, d.stage_id, st.outcome,
           d.created_at, d.closed_at, d.updated_at, d.closing_reasons,
           CASE WHEN COALESCE(NULLIF(d.currency, ''), 'KZT') = 'KZT'
                THEN ROUND(COALESCE(d.amount_minor, 0)::numeric / 100.0)::bigint ELSE 0 END AS amount_kzt,
           CASE WHEN COALESCE(NULLIF(d.currency, ''), 'KZT') = 'KZT' THEN COALESCE(d.amount_minor, 0)::bigint ELSE 0 END AS amount_minor,
           (COALESCE(d.custom_attributes ->> 'source', '') = 'captain' OR EXISTS (
             SELECT 1 FROM crm_events ce
             WHERE ce.account_id = d.account_id AND ce.eventable_type = 'Crm::Deal' AND ce.eventable_id = d.id
               AND (ce.performed_by_type = 'Captain::Assistant' OR ce.source = 'captain')
           )) AS ai_attributed
    FROM crm_deals d
    INNER JOIN crm_pipelines p ON p.id = d.pipeline_id AND p.account_id = d.account_id AND p.account_id = :account_id
    INNER JOIN crm_stages st ON st.id = d.stage_id AND st.account_id = d.account_id AND st.account_id = :account_id
    LEFT JOIN LATERAL (
      SELECT cdc.contact_id FROM crm_deal_contacts cdc
      WHERE cdc.deal_id = d.id AND cdc.account_id = d.account_id
      ORDER BY cdc.primary DESC, cdc.id ASC LIMIT 1
    ) dc ON true
    LEFT JOIN conversations conv ON conv.id = d.originating_conversation_id AND conv.account_id = d.account_id
    WHERE d.account_id = :account_id AND d.archived_at IS NULL
      AND (:pipeline_id IS NULL OR d.pipeline_id = :pipeline_id)
      AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
  SQL

  KASPI_SQL = <<~SQL.squish.freeze
    SELECT kp.id, COALESCE(kp.contact_id, conv.contact_id) AS contact_id, kp.conversation_id,
           kp.appointment_id, kp.crm_deal_id, kp.created_by_id,
           COALESCE(kp.paid_at, kp.created_at) AS effective_at,
           GREATEST(kp.amount - COALESCE(kp.refunded_amount, 0), 0)::bigint AS net_amount_kzt
    FROM kaspi_pay_payments kp
    LEFT JOIN conversations conv ON conv.id = kp.conversation_id AND conv.account_id = kp.account_id
    WHERE kp.account_id = :account_id AND kp.status IN ('paid', 'partially_refunded')
      AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
  SQL
end
