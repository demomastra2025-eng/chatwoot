# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Reports::EndToEndQuery do
  let(:account) do
    create(:account, reporting_timezone: 'UTC', workspace_timezone: 'UTC')
  end
  let(:inbox) { create(:inbox, account: account, name: 'WhatsApp Main') }
  let(:agent) { create(:user, account: account, role: :agent, name: 'Dr. Manager') }
  let(:now) { Time.utc(2026, 10, 15, 12, 0, 0) }
  let(:day_at) { Time.utc(2026, 10, 12, 10, 0, 0) } # Monday 10:00 UTC (business hours)
  let(:night_at) { Time.utc(2026, 10, 11, 22, 0, 0) } # Sunday 22:00 UTC (night & weekend)
  let(:params) { { from_date: '2026-10-10', to_date: '2026-10-15' } }

  around { |example| travel_to(now) { example.run } }

  def build_kaspi(attrs = {})
    Integrations::KaspiPay::Payment.create!(
      {
        account: account, payment_type: 'qr', status: 'paid',
        qr_operation_id: SecureRandom.hex(8), amount: 20_000, refunded_amount: 0,
        paid_at: day_at + 2.hours
      }.merge(attrs)
    )
  end

  def run_query(extra_params = {})
    described_class.new(account: account, params: params.merge(extra_params), now: now).perform
  end

  describe 'source_attribution and RevenueLedger deduplication' do
    it 'attributes Meta ads, lead forms, and inboxes without double-counting linked appt, deal, and Kaspi payments' do
      ad_contact = create(:contact, account: account)
      ad_conv = create(:conversation, account: account, inbox: inbox, contact: ad_contact)
      ad_msg = create(:message, account: account, inbox: inbox, conversation: ad_conv, sender: ad_contact, created_at: day_at)
      create(:meta_ad_referral, account: account, inbox: inbox, conversation: ad_conv, contact: ad_contact,
                                message: ad_msg, ad_id: 'ad_777', headline: 'Имплантация -20%', received_at: day_at)

      service = create(:scheduling_service, account: account, name: 'Имплантация', base_price: 20_000)
      doctor = create(:scheduling_resource, account: account, name: 'Д-р Ахметов', specialty: 'Хирург')
      pipeline = create(:crm_pipeline, account: account, name: 'Клиника')
      won_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'Успешно', code: 'won', outcome: 'won', position: 2)

      appt = create(:scheduling_appointment, account: account, contact: ad_contact, conversation: ad_conv,
                                             service: service, resource: doctor, owner: agent, status: 'completed',
                                             service_amount: 20_000, starts_at: day_at + 3.hours, created_at: day_at + 10.minutes)
      deal = create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage, owner: agent,
                               originating_conversation: ad_conv, selected_appointment_id: appt.id,
                               amount_minor: 2_000_000, currency: 'KZT', created_at: day_at + 15.minutes, closed_at: day_at + 4.hours)
      appt.update!(crm_deal_id: deal.id)
      create(:crm_deal_contact, account: account, deal: deal, contact: ad_contact, primary: true)
      build_kaspi(contact: ad_contact, conversation: ad_conv, appointment: appt, crm_deal: deal, amount: 25_000, refunded_amount: 5_000)

      form_contact = create(:contact, account: account)
      lead_form = create(:lead_form, account: account, name: 'Сайт квиз')
      create(:lead_submission, account: account, lead_form: lead_form, contact: form_contact, inbox: inbox,
                               source_kind: 'api', utm: { 'utm_source' => 'google', 'utm_campaign' => 'veneers' }, created_at: day_at)
      create(:scheduling_appointment, account: account, contact: form_contact, service: service, resource: doctor,
                                      status: 'no_show', service_amount: 15_000, starts_at: day_at + 5.hours, created_at: day_at + 30.minutes)

      src = run_query[:source_attribution]

      expect(src[:summary]).to include(
        leads_count: 2, bookings_count: 2, visits_count: 1, won_deals_count: 1,
        revenue_kzt: 20_000, kaspi_paid_kzt: 20_000, lost_revenue_kzt: 15_000
      )
      expect(src[:meta_ads]).to contain_exactly(
        include(ad_id: 'ad_777', headline: 'Имплантация -20%', leads_count: 1, visits_count: 1, revenue_kzt: 20_000)
      )
      expect(src[:lead_submissions]).to contain_exactly(
        include(lead_form_name: 'Сайт квиз', utm_source: 'google', leads_count: 1, no_show_count: 1, lost_revenue_kzt: 15_000)
      )
    end
  end

  describe 'clinic_breakdown and crm_diagnostics' do
    it 'computes doctors, services, rescheduled vs early-cancel vs no-show attendance, and 1d/2h/review reminders' do
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      doctor = create(:scheduling_resource, account: account, name: 'Д-р Смирнова', specialty: 'Терапевт')
      service = create(:scheduling_service, account: account, name: 'Чистка', category: 'Гигиена', base_price: 12_000)

      completed_appt = create(:scheduling_appointment, account: account, contact: contact, conversation: conv,
                                                       resource: doctor, service: service, status: 'completed',
                                                       starts_at: day_at + 1.day, created_at: day_at)
      resched_appt = create(:scheduling_appointment, account: account, contact: contact, resource: doctor, service: service,
                                                     status: 'cancelled', starts_at: day_at + 2.hours, created_at: day_at)
      early_contact = create(:contact, account: account)
      create(:scheduling_appointment, account: account, contact: early_contact, resource: doctor, service: service,
                                      status: 'cancelled', starts_at: day_at + 6.hours, created_at: day_at,
                                      custom_attributes: { 'medelement_removed_at' => (day_at + 1.hour).iso8601 })
      noshow_contact = create(:contact, account: account)
      create(:scheduling_appointment, account: account, contact: noshow_contact, resource: doctor, service: service,
                                      status: 'no_show', starts_at: day_at + 4.hours, created_at: day_at)

      r1d = create(:reminder, account: account, remindable: completed_appt, touch_conversation: conv, status: 'completed',
                              scheduled_at: day_at, completed_at: day_at,
                              metadata: { 'preset_key' => 'appointment_day_before' })
      create(:confirmation_request, account: account, reminder: r1d, subject: completed_appt, inbox: inbox,
                                    status: 'confirmed', created_at: day_at)
      create(:reminder, account: account, remindable: resched_appt, touch_conversation: conv, status: 'completed',
                        scheduled_at: day_at + 1.hour, completed_at: day_at + 1.hour,
                        metadata: { 'preset_key' => 'appointment_two_hours_before' })

      clinic = run_query[:clinic_breakdown]

      expect(clinic[:attendance]).to include(
        total_appointments: 4, completed_count: 1, rescheduled_count: 1,
        early_cancelled_count: 1, true_no_show_count: 1,
        attendance_rate_percent: 25.0, net_attendance_rate_percent: 50.0,
        revenue_kzt: 12_000, lost_revenue_kzt: 12_000, rescheduled_saved_kzt: 12_000
      )
      expect(clinic[:doctors]).to contain_exactly(include(resource_name: 'Д-р Смирнова', completed_count: 1, revenue_kzt: 12_000))
      expect(clinic[:services]).to contain_exactly(include(service_name: 'Чистка', completed_count: 1, revenue_kzt: 12_000))
      expect(clinic[:reminders]).to include(
        sent_count: 2, reminder_1d_sent_count: 1, reminder_1d_confirmed_count: 1,
        reminder_1d_confirmation_rate_percent: 100.0, reminder_2h_sent_count: 1
      )
    end

    it 'computes CRM closing reasons, avg check, cycle days, and stage conversion & durations' do
      pipeline = create(:crm_pipeline, account: account, name: 'Продажи')
      st_new = create(:crm_stage, account: account, pipeline: pipeline, name: 'Новый', code: 'new', outcome: 'open', position: 1)
      st_won = create(:crm_stage, account: account, pipeline: pipeline, name: 'Успех', code: 'won', outcome: 'won', position: 2)
      st_lost = create(:crm_stage, account: account, pipeline: pipeline, name: 'Отказ', code: 'lost', outcome: 'lost', position: 3)

      won_deal = create(:crm_deal, account: account, pipeline: pipeline, stage: st_won, amount_minor: 3_000_000,
                                   currency: 'KZT', created_at: day_at, closed_at: day_at + 2.days)
      lost_deal = create(:crm_deal, account: account, pipeline: pipeline, stage: st_lost, amount_minor: 1_000_000,
                                    currency: 'KZT', closing_reasons: ['Дорого'], created_at: day_at, closed_at: day_at + 1.day)

      create(:crm_stage_visit, account: account, deal: won_deal, pipeline: pipeline, stage: st_new,
                               pipeline_name: pipeline.name, stage_name: st_new.name, stage_outcome: 'open',
                               entered_at: day_at, exited_at: day_at + 1.day, reliable_since: day_at)
      create(:crm_stage_visit, account: account, deal: won_deal, pipeline: pipeline, stage: st_won,
                               pipeline_name: pipeline.name, stage_name: st_won.name, stage_outcome: 'won',
                               entered_at: day_at + 1.day, exited_at: nil, reliable_since: day_at)
      create(:crm_stage_visit, account: account, deal: lost_deal, pipeline: pipeline, stage: st_new,
                               pipeline_name: pipeline.name, stage_name: st_new.name, stage_outcome: 'open',
                               entered_at: day_at, exited_at: day_at + 12.hours, reliable_since: day_at)
      create(:crm_stage_visit, account: account, deal: lost_deal, pipeline: pipeline, stage: st_lost,
                               pipeline_name: pipeline.name, stage_name: st_lost.name, stage_outcome: 'lost',
                               entered_at: day_at + 12.hours, exited_at: nil, reliable_since: day_at)

      crm = run_query(pipeline_id: pipeline.id)[:crm_diagnostics]
      new_stage_row = crm[:stage_conversion_and_time].find { |r| r[:stage_id] == st_new.id }

      expect(crm[:summary]).to include(
        created_deals_count: 2, won_deals_count: 1, lost_deals_count: 1,
        win_rate_percent: 50.0, average_check_kzt: 30_000, average_cycle_days: 1.5,
        won_revenue_kzt: 30_000, lost_revenue_kzt: 10_000
      )
      expect(crm[:closing_reasons]).to contain_exactly(include(reason: 'Дорого', deals_count: 1, share_percent: 100.0, lost_revenue_kzt: 10_000))
      expect(new_stage_row).to include(
        entered_deals_count: 2, progressed_deals_count: 1, won_deals_count: 1, lost_deals_count: 1,
        conversion_to_next_percent: 50.0, win_conversion_percent: 50.0, avg_duration_seconds: 64_800.0
      )
    end
  end

  describe 'team_end_to_end, calls_diagnostics, ai_benefit, and tenant isolation' do
    it 'computes >25s calls with unavailable response metrics, missed business vs after-hours calls, 24h callbacks, and 0..23h profile' do
      contact = create(:contact, account: account, phone_number: '+77015554433')
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, assignee: agent)
      binding = create(:telephony_agent_binding, account: account, user: agent)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding, contact: contact, conversation: conv,
                                      agent_binding: binding, direction: 'inbound', status: 'completed',
                                      from_number: '+77015554433', to_number: '+77270001122',
                                      started_at: day_at, answered_at: day_at + 2.seconds,
                                      ended_at: day_at + 42.seconds, duration_seconds: 40)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding, contact: contact, direction: 'inbound',
                                      status: 'no_answer', from_number: '+77015554433', to_number: '+77270001122',
                                      started_at: day_at + 1.hour)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding, direction: 'inbound',
                                      status: 'no_answer', from_number: '+77019998877', to_number: '+77270001122',
                                      started_at: night_at)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding, contact: contact, agent_binding: binding,
                                      direction: 'outbound', status: 'completed',
                                      from_number: '+77270001122', to_number: '+77015554433',
                                      started_at: day_at + 2.hours, answered_at: day_at + 2.hours, duration_seconds: 30)

      report = run_query
      agent_row = report.dig(:team_end_to_end, :agents).find { |r| r[:user_id] == agent.id }

      expect(report.dig(:team_end_to_end, :summary)).to include(sla_compliance_percent: nil, calls_over_threshold_count: 2)
      expect(agent_row).to include(sla_compliance_percent: nil, calls_over_threshold_count: 2)
      expect(report.dig(:calls_diagnostics, :summary)).to include(
        missed_calls_count: 2, business_hours_missed_count: 1, after_hours_missed_count: 1,
        callback_within_24h_count: 1, callback_within_24h_percent: 50.0, business_hours_callback_percent: 100.0
      )
      expect(report.dig(:calls_diagnostics, :hourly_profile).size).to eq(24)
    end

    it 'computes AI benefit metrics (AI closed %, night/weekend, ~4m saved hours, revenue, escalation reasons)' do
      assistant = create(:captain_assistant, account: account, name: 'Айгерим ИИ')
      conv_resolved = create(:conversation, account: account, inbox: inbox)
      conv_handoff = create(:conversation, account: account, inbox: inbox)

      create(:message, account: account, inbox: inbox, conversation: conv_resolved, sender: assistant,
                       message_type: :outgoing, created_at: night_at, skip_runtime_events: true, skip_send_reply: true)
      ConversationStatusTransition.create!(
        account: account, conversation: conv_resolved, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: night_at + 2.minutes
      )
      create(:message, account: account, inbox: inbox, conversation: conv_handoff, sender: assistant,
                       message_type: :outgoing, created_at: day_at, skip_runtime_events: true, skip_send_reply: true)
      ConversationStatusTransition.create!(
        account: account, conversation: conv_handoff, actor: assistant,
        from_status: 'pending', to_status: 'open', source: 'captain', reason: 'Запрос врача', created_at: day_at + 1.minute
      )
      service = create(:scheduling_service, account: account, base_price: 18_000)
      create(:scheduling_appointment, account: account, conversation: conv_resolved, service: service,
                                      source: 'captain', status: 'completed', starts_at: day_at + 1.day, created_at: night_at + 1.minute)

      ai = run_query[:ai_benefit]

      expect(ai[:summary]).to include(
        ai_conversations_count: 2, ai_resolved_count: 1, ai_resolved_conversations_count: 1, ai_handoff_count: 1,
        ai_closed_percent: 50.0, ai_bookings_count: 1, ai_revenue_kzt: 18_000,
        minutes_per_conversation: 4, saved_minutes: 4, saved_hours: 0.1
      )
      expect(ai[:night_weekend]).to include(
        after_hours_conversations_count: 1, weekend_conversations_count: 1,
        after_hours_bookings_count: 1, after_hours_share_percent: 50.0
      )
      expect(ai[:escalation_reasons]).to contain_exactly(include(label: 'Запрос врача', count: 1, share_percent: 100.0))
    end

    it 'never leaks data from another account even when foreign filters or records exist' do
      other_account = create(:account, reporting_timezone: 'UTC')
      other_inbox = create(:inbox, account: other_account)
      other_contact = create(:contact, account: other_account)
      other_conv = create(:conversation, account: other_account, inbox: other_inbox, contact: other_contact)
      create(:message, account: other_account, inbox: other_inbox, conversation: other_conv,
                       sender: other_contact, created_at: day_at)
      other_service = create(:scheduling_service, account: other_account, base_price: 99_000)
      create(:scheduling_appointment, account: other_account, contact: other_contact, conversation: other_conv,
                                      service: other_service, status: 'completed', starts_at: day_at + 2.hours, created_at: day_at)
      Integrations::KaspiPay::Payment.create!(
        account: other_account, payment_type: 'qr', status: 'paid',
        qr_operation_id: SecureRandom.hex(8), amount: 99_000, paid_at: day_at
      )

      unfiltered = run_query
      foreign_filtered = run_query(inbox_id: other_inbox.id)

      expect(unfiltered[:summary]).to include(leads_count: 0, bookings_count: 0, revenue_kzt: 0, kaspi_paid_kzt: 0)
      expect(foreign_filtered[:summary]).to include(leads_count: 0, bookings_count: 0, revenue_kzt: 0)
    end
  end

  describe 'P1/P2 regressions: RevenueLedger clusters, cross-day AI daily_series, saved_minutes, and call diagnostics' do
    it 'deduplicates deal-only, appointment-only, and both-linked Kaspi payments on connected appointment + won deal to 20_000 KZT' do
      service = create(:scheduling_service, account: account, name: 'Консультация', base_price: 20_000)
      pipeline = create(:crm_pipeline, account: account, name: 'Основная')
      won_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'Успешно', code: 'won_reg', outcome: 'won', position: 1)

      %i[deal_only appointment_only both_linked].each_with_index do |link_mode, idx|
        sub_account = create(:account, reporting_timezone: 'UTC', workspace_timezone: 'UTC')
        sub_inbox = create(:inbox, account: sub_account, name: "Inbox #{idx}")
        sub_contact = create(:contact, account: sub_account)
        sub_conv = create(:conversation, account: sub_account, inbox: sub_inbox, contact: sub_contact)
        create(:message, account: sub_account, inbox: sub_inbox, conversation: sub_conv, sender: sub_contact, created_at: day_at)
        sub_service = create(:scheduling_service, account: sub_account, name: 'Визит', base_price: 20_000)
        sub_pipe = create(:crm_pipeline, account: sub_account, name: 'Воронка')
        sub_won = create(:crm_stage, account: sub_account, pipeline: sub_pipe, name: 'Успех', code: "w_#{idx}", outcome: 'won', position: 1)

        appt = create(:scheduling_appointment, account: sub_account, contact: sub_contact, conversation: sub_conv,
                                               service: sub_service, status: 'completed', service_amount: 20_000,
                                               starts_at: day_at + 1.hour, created_at: day_at)
        deal = create(:crm_deal, account: sub_account, pipeline: sub_pipe, stage: sub_won,
                                 originating_conversation: sub_conv, selected_appointment_id: appt.id,
                                 amount_minor: 2_000_000, currency: 'KZT', created_at: day_at, closed_at: day_at + 2.hours)
        appt.update!(crm_deal_id: deal.id)

        kaspi_attrs = {
          account: sub_account, contact: sub_contact, conversation: sub_conv,
          payment_type: 'qr', status: 'paid', qr_operation_id: SecureRandom.hex(8),
          amount: 20_000, refunded_amount: 0, paid_at: day_at + 3.hours
        }
        kaspi_attrs[:crm_deal] = deal if %i[deal_only both_linked].include?(link_mode)
        kaspi_attrs[:appointment] = appt if %i[appointment_only both_linked].include?(link_mode)
        Integrations::KaspiPay::Payment.create!(kaspi_attrs)

        report = described_class.new(account: sub_account, params: params, now: now).perform
        expect(report[:summary]).to include(revenue_kzt: 20_000, kaspi_paid_kzt: 20_000), "failed for #{link_mode}"
        expect(report.dig(:source_attribution, :summary)).to include(revenue_kzt: 20_000, kaspi_paid_kzt: 20_000), "failed src for #{link_mode}"
      end

      # Also verify excess deal-only Kaspi (25_000) over 20_000 appointment + 20_000 deal yields exact 25_000 (not 45_000)
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      appt = create(:scheduling_appointment, account: account, contact: contact, conversation: conv,
                                             service: service, status: 'completed', service_amount: 20_000,
                                             starts_at: day_at + 1.hour, created_at: day_at)
      deal = create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                               originating_conversation: conv, selected_appointment_id: appt.id,
                               amount_minor: 2_000_000, currency: 'KZT', created_at: day_at, closed_at: day_at + 2.hours)
      appt.update!(crm_deal_id: deal.id)
      build_kaspi(contact: contact, conversation: conv, appointment: nil, crm_deal: deal, amount: 25_000)

      expect(run_query[:summary]).to include(revenue_kzt: 25_000, kaspi_paid_kzt: 25_000)
    end

    it 'keeps ai_benefit daily_series revenue_kzt sum equal to summary.ai_revenue_kzt across cross-day appointments and Kaspi payments' do
      assistant = create(:captain_assistant, account: account, name: 'AI Ресепшн')
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      nov1 = Time.utc(2026, 11, 1, 10, 0, 0)
      nov2 = Time.utc(2026, 11, 2, 14, 0, 0)

      create(:message, account: account, inbox: inbox, conversation: conv, sender: assistant,
                       message_type: :outgoing, created_at: nov1, skip_runtime_events: true, skip_send_reply: true)
      ConversationStatusTransition.create!(
        account: account, conversation: conv, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: nov1 + 5.minutes
      )

      service = create(:scheduling_service, account: account, base_price: 20_000)
      pipeline = create(:crm_pipeline, account: account, name: 'AI Воронка')
      won_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'Успех', code: 'ai_won', outcome: 'won', position: 1)

      appt = create(:scheduling_appointment, account: account, contact: contact, conversation: conv, service: service,
                                             source: 'captain', status: 'completed', service_amount: 20_000,
                                             starts_at: nov1 + 2.hours, created_at: nov1 + 10.minutes)
      deal = create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                               originating_conversation: conv, selected_appointment_id: appt.id,
                               amount_minor: 2_000_000, currency: 'KZT', created_at: nov1 + 15.minutes, closed_at: nov2)
      appt.update!(crm_deal_id: deal.id)
      build_kaspi(contact: contact, conversation: conv, appointment: nil, crm_deal: deal, amount: 20_000, paid_at: nov2)

      report = described_class.new(
        account: account,
        params: { from_date: '2026-11-01', to_date: '2026-11-03' },
        now: Time.utc(2026, 11, 3, 18, 0, 0)
      ).perform
      ai = report[:ai_benefit]
      nov1_row = ai[:daily_series].find { |d| d[:date] == '2026-11-01' }
      nov2_row = ai[:daily_series].find { |d| d[:date] == '2026-11-02' }

      expect(ai.dig(:summary, :ai_revenue_kzt)).to eq(20_000)
      expect(ai[:daily_series].sum { |d| d[:revenue_kzt] }).to eq(ai.dig(:summary, :ai_revenue_kzt))
      expect(nov1_row[:revenue_kzt]).to eq(20_000)
      expect(nov2_row[:revenue_kzt]).to eq(0)
    end

    it 'counts saved_minutes = 0 on unresolved/handoff/human-assisted chats and deduplicates multi-day AI resolutions to 4m each' do
      assistant = create(:captain_assistant, account: account, name: 'AI Помощник')
      conv_unresolved = create(:conversation, account: account, inbox: inbox)
      conv_human_assisted = create(:conversation, account: account, inbox: inbox)
      conv_reopened_ai = create(:conversation, account: account, inbox: inbox)

      # 1) Unresolved AI reply only -> 0 saved minutes
      create(:message, account: account, inbox: inbox, conversation: conv_unresolved, sender: assistant,
                       message_type: :outgoing, created_at: day_at, skip_runtime_events: true, skip_send_reply: true)

      # 2) AI resolved, but human agent also sent a public outgoing reply -> not autonomous -> 0 saved minutes
      create(:message, account: account, inbox: inbox, conversation: conv_human_assisted, sender: assistant,
                       message_type: :outgoing, created_at: day_at, skip_runtime_events: true, skip_send_reply: true)
      create(:message, account: account, inbox: inbox, conversation: conv_human_assisted, sender: agent,
                       message_type: :outgoing, private: false, created_at: day_at + 1.minute,
                       skip_runtime_events: true, skip_send_reply: true)
      ConversationStatusTransition.create!(
        account: account, conversation: conv_human_assisted, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + 5.minutes
      )

      expect(run_query.dig(:ai_benefit, :summary)).to include(
        ai_conversations_count: 2, ai_resolved_conversations_count: 0, saved_minutes: 0, minutes_per_conversation: 4
      )

      # 3) Single autonomous AI conversation resolved on two separate days in period -> counted once (4 min total, daily sum == 4)
      ConversationStatusTransition.create!(
        account: account, conversation: conv_reopened_ai, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + 10.minutes
      )
      ConversationStatusTransition.create!(
        account: account, conversation: conv_reopened_ai, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + 1.day + 10.minutes
      )

      ai = run_query[:ai_benefit]
      expect(ai[:summary]).to include(
        ai_resolved_conversations_count: 1, minutes_per_conversation: 4, saved_minutes: 4
      )
      expect(ai[:daily_series].sum { |d| d[:saved_minutes] }).to eq(ai.dig(:summary, :saved_minutes))
    end

    it 'matches callbacks via normalized phone index, exposes conversation_display_id, and flags truncated call diagnostics' do
      conv = create(:conversation, account: account, inbox: inbox)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)

      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      direction: 'inbound', status: 'no_answer',
                                      from_number: '+77010000001', to_number: '+77270001122',
                                      started_at: day_at - 1.hour, created_at: day_at - 1.hour)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding, conversation: conv,
                                      direction: 'inbound', status: 'no_answer',
                                      from_number: '8 (701) 777-66-55', to_number: '+77270001122',
                                      started_at: day_at, created_at: day_at)
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      direction: 'outbound', status: 'completed',
                                      from_number: '+77270001122', to_number: '+7 701 777 66 55',
                                      started_at: day_at + 15.minutes, created_at: day_at + 15.minutes,
                                      answered_at: day_at + 15.minutes, duration_seconds: 25)

      stub_const('Reports::EndToEnd::CallsDiagnosticsQuery::MAX_LOGICAL_CALLS', 2)
      diag = run_query[:calls_diagnostics]

      expect(diag[:truncated]).to be(true)
      expect(diag.dig(:summary, :truncated)).to be(true)
      expect(diag.dig(:summary, :callback_within_24h_count)).to eq(1)
      log_with_conv = diag[:call_log].find { |row| row[:conversation_id] == conv.id }
      expect(log_with_conv[:conversation_display_id]).to eq(conv.display_id)
    end
  end

  describe 'daily recognition of connected revenue' do
    let(:now) { Time.utc(2026, 11, 6, 12) }
    let(:params) { { from_date: '2026-11-01', to_date: '2026-11-05' } }
    let(:contact) { create(:contact, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
    let(:service) { create(:scheduling_service, account: account, base_price: 10_000) }
    let(:pipeline) { create(:crm_pipeline, account: account) }
    let(:won_stage) { create(:crm_stage, account: account, pipeline: pipeline, outcome: 'won') }

    def recognition_time(day)
      Time.utc(2026, 11, day, 10)
    end

    def create_recognition_cluster(visits, wins, payments)
      appointments = visits.map do |day, amount|
        create(:scheduling_appointment, account: account, contact: contact, conversation: conversation,
                                        service: service, source: 'captain', status: 'completed', service_amount: amount,
                                        starts_at: recognition_time(day), created_at: recognition_time(1))
      end
      deals = create_recognition_deals(appointments, wins)
      appointments.each { |appt| appt.update!(crm_deal_id: deals.first.id) } if deals.any?
      payments.each do |day, amount, appointment_index|
        build_kaspi(contact: contact, conversation: conversation, crm_deal: deals.first,
                    appointment: appointment_index.nil? ? nil : appointments.fetch(appointment_index),
                    amount: amount, paid_at: recognition_time(day))
      end
    end

    def create_recognition_deals(appointments, wins)
      wins.map do |day, amount|
        create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                          originating_conversation: conversation, selected_appointment_id: appointments.first&.id,
                          amount_minor: amount * 100, currency: 'KZT', closed_at: recognition_time(day), created_at: recognition_time(1))
      end
    end

    cases = [
      ['two visits on separate days', [[1, 10_000], [2, 10_000]], [[2, 20_000]], [], [10_000, 10_000, 0, 0, 0]],
      ['deal remainder after visit', [[1, 20_000]], [[2, 25_000]], [], [20_000, 5_000, 0, 0, 0]],
      ['deal remainder before visits', [[2, 10_000], [3, 10_000]], [[1, 25_000]], [], [5_000, 10_000, 10_000, 0, 0]],
      ['deal between visits', [[1, 10_000], [3, 10_000]], [[2, 25_000]], [], [10_000, 5_000, 10_000, 0, 0]],
      ['payment above visit and deal', [[1, 20_000]], [[2, 25_000]], [[3, 30_000, nil]], [20_000, 0, 10_000, 0, 0]],
      ['partial prepayment and later visit', [[2, 20_000]], [[3, 25_000]], [[1, 5_000, 0]], [5_000, 15_000, 5_000, 0, 0]],
      ['full prepayment and later visit', [[3, 20_000]], [[2, 25_000]], [[1, 20_000, 0]], [20_000, 5_000, 0, 0, 0]],
      ['payments after early win', [[2, 10_000], [3, 10_000]], [[1, 25_000]],
       [[4, 15_000, nil], [5, 15_000, nil]], [0, 10_000, 10_000, 0, 10_000]],
      ['per-visit overpayment', [[1, 10_000], [3, 10_000]], [[2, 20_000]], [[4, 15_000, 0]], [10_000, 0, 10_000, 5_000, 0]],
      ['partial payments for multiple visits', [[2, 10_000], [4, 10_000]], [[3, 25_000]],
       [[1, 5_000, 0], [5, 15_000, 1]], [5_000, 5_000, 0, 10_000, 5_000]],
      ['multiple won deals', [[2, 10_000]], [[1, 15_000], [3, 10_000]], [], [5_000, 10_000, 10_000, 0, 0]],
      ['standalone payment', [], [], [[2, 12_000, nil]], [0, 12_000, 0, 0, 0]]
    ]
    cases.each do |name, visits, wins, payments, expected|
      it "recognizes #{name} on actual dates without double counting" do
        create_recognition_cluster(visits, wins, payments)
        assistant = create(:captain_assistant, account: account)
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: assistant,
                         message_type: :outgoing, created_at: recognition_time(1), skip_runtime_events: true, skip_send_reply: true)

        ai = run_query[:ai_benefit]
        expect(ai[:daily_series].pluck(:revenue_kzt)).to eq(expected)
        expect(ai.dig(:summary, :ai_revenue_kzt)).to eq(expected.sum)
      end
    end

    it 'uses Almaty dates on both sides of local midnight for visits, deal remainder, and payment excess' do
      account.update!(reporting_timezone: 'Asia/Almaty', workspace_timezone: 'Asia/Almaty')
      create_recognition_cluster([[1, 10_000]], [[2, 25_000]], [[3, 20_000, 0]])
      account.scheduling_appointments.sole.update!(starts_at: Time.utc(2026, 11, 1, 18, 59, 59), ends_at: Time.utc(2026, 11, 1, 19, 30))
      account.crm_deals.sole.update!(closed_at: Time.utc(2026, 11, 1, 19, 0, 0))
      Integrations::KaspiPay::Payment.where(account: account).sole.update!(paid_at: Time.utc(2026, 11, 2, 19, 0, 0))

      ai = run_query[:ai_benefit]
      expect(ai[:daily_series].pluck(:revenue_kzt)).to eq([10_000, 5_000, 10_000, 0, 0])
      expect(ai.dig(:summary, :ai_revenue_kzt)).to eq(25_000)
    end
  end

  describe 'monotonic cohort funnel counts and clamped conversions' do
    let(:service) { create(:scheduling_service, account: account, name: 'Консультация', base_price: 10_000) }
    let(:pipeline) { create(:crm_pipeline, account: account, name: 'Основная') }
    let(:won_stage) { create(:crm_stage, account: account, pipeline: pipeline, name: 'Успешно', code: 'won', outcome: 'won', position: 2) }

    def seed_lead_appointments(lead, conv)
      3.times do |i|
        create(:scheduling_appointment, account: account, contact: lead, conversation: conv, service: service,
                                        status: i < 2 ? 'completed' : 'cancelled', service_amount: 10_000,
                                        starts_at: day_at + (i + 1).hours, created_at: day_at + 10.minutes)
      end
    end

    def seed_lead_deals(lead, conv)
      2.times do |i|
        deal = create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage, originating_conversation: conv,
                                 amount_minor: 1_000_000, currency: 'KZT', created_at: day_at + (i + 1).minutes, closed_at: day_at + 4.hours)
        create(:crm_deal_contact, account: account, deal: deal, contact: lead, primary: true)
      end
    end

    def seed_walkin_appointments
      5.times do |i|
        create(:scheduling_appointment, account: account, contact: create(:contact, account: account), service: service,
                                        status: 'completed', service_amount: 10_000,
                                        starts_at: day_at + (i + 1).hours, created_at: day_at + 20.minutes)
      end
    end

    it 'keeps booked/visited/dealt/won lead counts monotonic even with repeat bookings, multiple deals, and walk-ins' do
      lead = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: lead)
      create(:message, account: account, inbox: inbox, conversation: conv, sender: lead, created_at: day_at)
      seed_lead_appointments(lead, conv)
      seed_lead_deals(lead, conv)
      seed_walkin_appointments

      result = run_query
      summary = result[:summary]
      src = result.dig(:source_attribution, :summary)

      expect(summary).to include(
        leads_count: 1, bookings_count: 8, booked_leads_count: 1,
        visited_leads_count: 1, dealt_leads_count: 1, won_leads_count: 1
      )
      expect([summary[:booked_leads_count], summary[:visited_leads_count], summary[:dealt_leads_count], summary[:won_leads_count]]).to all(be <= 1)
      expect([src[:booking_conversion_percent], src[:visit_conversion_percent], src[:win_conversion_percent]]).to all(be_between(0.0, 100.0))
    end
  end

  describe 'QA R2 logic regressions' do
    let(:service) { create(:scheduling_service, account: account, name: 'Консультация', base_price: 10_000) }
    let(:pipeline) { create(:crm_pipeline, account: account, name: 'Основная') }
    let(:open_stage) { create(:crm_stage, account: account, pipeline: pipeline, name: 'Новый', code: 'new', outcome: 'open', position: 1) }
    let(:won_stage) { create(:crm_stage, account: account, pipeline: pipeline, name: 'Успешно', code: 'won', outcome: 'won', position: 2) }

    it 'computes lead_to_win_rate_percent from the same created cohort instead of clamping cross-period wins to 100%' do
      # 2 deals created before period and won in period + 2 deals created in period (1 won, 1 open) => 50.0%
      2.times do |i|
        create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                          amount_minor: 100_000, currency: 'KZT',
                          created_at: day_at - (10 + i).days, closed_at: day_at + (i + 1).hours)
      end
      create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage,
                        amount_minor: 100_000, currency: 'KZT',
                        created_at: day_at + 1.hour, closed_at: day_at + 3.hours)
      create(:crm_deal, account: account, pipeline: pipeline, stage: open_stage,
                        amount_minor: 100_000, currency: 'KZT',
                        created_at: day_at + 2.hours)

      crm_sum = run_query.dig(:crm_diagnostics, :summary)

      expect(crm_sum[:created_deals_count]).to eq(2)
      expect(crm_sum[:won_deals_count]).to eq(3)
      expect(crm_sum[:lead_to_win_rate_percent]).to eq(50.0)
    end

    it 'includes clinic_breakdown daily_series with daily appointment and completion counts' do
      create(:scheduling_appointment, account: account, contact: create(:contact, account: account),
                                      service: service, status: 'completed', service_amount: 10_000,
                                      starts_at: day_at + 2.hours, created_at: day_at + 1.hour)
      create(:scheduling_appointment, account: account, contact: create(:contact, account: account),
                                      service: service, status: 'scheduled', service_amount: 10_000,
                                      starts_at: day_at + 4.hours, created_at: day_at + 1.hour)

      daily = run_query.dig(:clinic_breakdown, :daily_series)
      day_row = daily.find { |r| r[:date] == day_at.to_date.iso8601 }

      expect(daily).to be_an(Array)
      expect(day_row).to eq(date: day_at.to_date.iso8601, appointments_count: 2, completed_count: 1)
    end

    it 'exposes unique-dialog ai_autonomous_percent and ai_classified_conversations_count in ai_benefit summary' do
      assistant = create(:captain_assistant, account: account, name: 'AI Тест')
      conv_a = create(:conversation, account: account, inbox: inbox)
      conv_b = create(:conversation, account: account, inbox: inbox)
      [conv_a, conv_b].each do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, sender: assistant,
                         message_type: :outgoing, created_at: day_at + 5.minutes,
                         skip_runtime_events: true, skip_send_reply: true)
      end
      # Multiple resolution events on conv_a, handoff on conv_b => 2 unique dialogs, 1 autonomous (50%)
      3.times do |i|
        ConversationStatusTransition.create!(
          account: account, conversation: conv_a, actor: assistant,
          from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + (10 + i).minutes
        )
      end
      ConversationStatusTransition.create!(
        account: account, conversation: conv_b, actor: assistant,
        from_status: 'pending', to_status: 'open', source: 'captain', reason: 'Запрос врача', created_at: day_at + 20.minutes
      )

      ai_sum = run_query.dig(:ai_benefit, :summary)

      expect(ai_sum[:ai_conversations_count]).to eq(2)
      expect(ai_sum[:ai_resolved_conversations_count]).to eq(1)
      expect(ai_sum[:ai_handoff_conversations_count]).to eq(1)
      expect(ai_sum[:ai_classified_conversations_count]).to eq(2)
      expect(ai_sum[:ai_autonomous_percent]).to eq(50.0)
    end
  end

  describe 'QA R3 regressions (#1, #3, #4, #10, #11)' do
    it 'Finding 1: computes canonical unique pipeline entered and won counts including direct wins and open-only pipelines' do
      pipe_a = create(:crm_pipeline, account: account, name: 'Воронка A')
      st_a1 = create(:crm_stage, account: account, pipeline: pipe_a, name: 'Этап A1', code: 'a1', outcome: 'open', position: 1)
      st_a_won = create(:crm_stage, account: account, pipeline: pipe_a, name: 'Победа A', code: 'a_won', outcome: 'won', position: 2)

      pipe_b = create(:crm_pipeline, account: account, name: 'Воронка B')
      st_b1 = create(:crm_stage, account: account, pipeline: pipe_b, name: 'Этап B1', code: 'b1', outcome: 'open', position: 1)
      create(:crm_stage, account: account, pipeline: pipe_b, name: 'Этап B2', code: 'b2', outcome: 'open', position: 2)

      # Pipeline A: 2 open at stage 1 + 1 direct won without visiting stage 1 => 3 entered, 1 won
      2.times { create(:crm_deal, account: account, pipeline: pipe_a, stage: st_a1, created_at: day_at) }
      create(:crm_deal, account: account, pipeline: pipe_a, stage: st_a_won, created_at: day_at, closed_at: day_at + 1.hour)

      # Pipeline B: 3 open at stage 1, no won stage => 3 entered, 0 won
      3.times { create(:crm_deal, account: account, pipeline: pipe_b, stage: st_b1, created_at: day_at) }

      stages = run_query.dig(:crm_diagnostics, :stage_conversion_and_time)
      row_a = stages.find { |r| r[:pipeline_id] == pipe_a.id && r[:stage_id] == st_a1.id }
      row_b = stages.find { |r| r[:pipeline_id] == pipe_b.id && r[:stage_id] == st_b1.id }

      expect(row_a[:pipeline_entered_deals_count]).to eq(3)
      expect(row_a[:pipeline_won_deals_count]).to eq(1)
      expect(row_b[:pipeline_entered_deals_count]).to eq(3)
      expect(row_b[:pipeline_won_deals_count]).to eq(0)
    end

    it 'Finding 3: deduplicates linked appointment + deal across two different agents so Team revenue never doubles' do
      agent_a = agent
      agent_b = create(:user, account: account, role: :agent, name: 'Sales Agent B')
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      service = create(:scheduling_service, account: account, name: 'Консультация', base_price: 10_000)
      doctor = create(:scheduling_resource, account: account, name: 'Врач', specialty: 'Терапевт')
      pipeline = create(:crm_pipeline, account: account, name: 'Клиника')
      won_stage = create(:crm_stage, account: account, pipeline: pipeline, name: 'Успешно', code: 'won', outcome: 'won', position: 2)

      appt = create(:scheduling_appointment, account: account, contact: contact, conversation: conv,
                                             service: service, resource: doctor, owner: agent_a, status: 'completed',
                                             service_amount: 10_000, starts_at: day_at + 2.hours, created_at: day_at)
      deal = create(:crm_deal, account: account, pipeline: pipeline, stage: won_stage, owner: agent_b,
                               originating_conversation: conv, selected_appointment_id: appt.id,
                               amount_minor: 1_000_000, currency: 'KZT', created_at: day_at + 10.minutes, closed_at: day_at + 3.hours)
      appt.update!(crm_deal_id: deal.id)

      team = run_query[:team_end_to_end]
      expect(team.dig(:summary, :revenue_kzt)).to eq(10_000)
      expect(team[:agents].sum { |r| r[:revenue_kzt] }).to eq(10_000)
    end

    it 'Finding 4: separates Meta ad and lead form attribution by inbox before grouping and provides by_inbox summary' do
      inbox_two = create(:inbox, account: account, name: 'Instagram Direct')
      service = create(:scheduling_service, account: account, name: 'Приём', base_price: 10_000)
      doctor = create(:scheduling_resource, account: account, name: 'Д-р', specialty: 'Терапевт')

      c1 = create(:contact, account: account)
      conv1 = create(:conversation, account: account, inbox: inbox, contact: c1)
      msg1 = create(:message, account: account, inbox: inbox, conversation: conv1, sender: c1, created_at: day_at)
      create(:meta_ad_referral, account: account, inbox: inbox, conversation: conv1, contact: c1,
                                message: msg1, ad_id: 'shared_ad_1', headline: 'Акция', received_at: day_at)
      create(:scheduling_appointment, account: account, contact: c1, conversation: conv1,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 10_000, starts_at: day_at + 2.hours, created_at: day_at)

      c2 = create(:contact, account: account)
      conv2 = create(:conversation, account: account, inbox: inbox_two, contact: c2)
      msg2 = create(:message, account: account, inbox: inbox_two, conversation: conv2, sender: c2, created_at: day_at)
      create(:meta_ad_referral, account: account, inbox: inbox_two, conversation: conv2, contact: c2,
                                message: msg2, ad_id: 'shared_ad_1', headline: 'Акция', received_at: day_at)
      create(:scheduling_appointment, account: account, contact: c2, conversation: conv2,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 20_000, starts_at: day_at + 3.hours, created_at: day_at)

      src = run_query[:source_attribution]
      ad_rows = src[:meta_ads].select { |r| r[:ad_id] == 'shared_ad_1' }
      expect(ad_rows.size).to eq(2)
      expect(ad_rows.find { |r| r[:inbox_id] == inbox.id }[:revenue_kzt]).to eq(10_000)
      expect(ad_rows.find { |r| r[:inbox_id] == inbox_two.id }[:revenue_kzt]).to eq(20_000)

      by_inbox = src[:by_inbox]
      expect(by_inbox.find { |r| r[:inbox_id] == inbox.id }[:revenue_kzt]).to eq(10_000)
      expect(by_inbox.find { |r| r[:inbox_id] == inbox_two.id }[:revenue_kzt]).to eq(20_000)
    end

    it 'Finding 10: exposes autonomous_resolved_count on ai_benefit daily_series excluding duplicates and human-replied conversations' do
      assistant = create(:captain_assistant, account: account, name: 'AI Helper')
      conv_auto = create(:conversation, account: account, inbox: inbox)
      conv_human = create(:conversation, account: account, inbox: inbox)

      [conv_auto, conv_human].each do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, sender: assistant,
                         message_type: :outgoing, created_at: day_at + 1.minute,
                         skip_runtime_events: true, skip_send_reply: true)
      end
      create(:message, account: account, inbox: inbox, conversation: conv_human, sender: agent,
                       message_type: :outgoing, created_at: day_at + 5.minutes,
                       skip_runtime_events: true, skip_send_reply: true)
      2.times do |i|
        ConversationStatusTransition.create!(
          account: account, conversation: conv_auto, actor: assistant,
          from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + (10 + i).minutes
        )
      end
      ConversationStatusTransition.create!(
        account: account, conversation: conv_human, actor: assistant,
        from_status: 'open', to_status: 'resolved', source: 'captain', created_at: day_at + 15.minutes
      )

      day_row = run_query.dig(:ai_benefit, :daily_series).find { |r| r[:date] == '2026-10-12' }
      expect(day_row[:resolved_count]).to eq(3)
      expect(day_row[:autonomous_resolved_count]).to eq(1)
      expect(day_row[:messages_count]).to eq(2)
    end

    it 'Finding 11: excludes 60s unanswered ringing calls from Team target calls_over_threshold_count' do
      binding = create(:telephony_agent_binding, account: account, user: agent)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)
      contact = create(:contact, account: account)

      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, agent_binding: binding,
                                      direction: 'inbound', status: 'no_answer',
                                      started_at: day_at, answered_at: nil, ended_at: day_at + 60.seconds,
                                      duration_seconds: 60)

      team = run_query[:team_end_to_end]
      expect(team.dig(:summary, :calls_over_threshold_count)).to eq(0)
      agent_row = team[:agents].find { |r| r[:user_id] == agent.id }
      expect(agent_row[:calls_over_threshold_count]).to eq(0)
    end

    it 'QA R4 #1: attributes a moved deal win strictly to the destination funnel and stage without double-counting the source funnel' do
      pipe_a = create(:crm_pipeline, account: account, name: 'Воронка A')
      st_a1 = create(:crm_stage, account: account, pipeline: pipe_a, name: 'Этап A1', code: 'a1', outcome: 'open', position: 1)
      create(:crm_stage, account: account, pipeline: pipe_a, name: 'Победа A', code: 'a_won', outcome: 'won', position: 2)

      pipe_b = create(:crm_pipeline, account: account, name: 'Воронка B')
      st_b1 = create(:crm_stage, account: account, pipeline: pipe_b, name: 'Этап B1', code: 'b1', outcome: 'open', position: 1)
      st_b_won = create(:crm_stage, account: account, pipeline: pipe_b, name: 'Победа B', code: 'b_won', outcome: 'won', position: 2)

      moved_deal = create(:crm_deal, account: account, pipeline: pipe_b, stage: st_b_won,
                                     created_at: day_at, closed_at: day_at + 3.hours)
      create(:crm_stage_visit, account: account, deal: moved_deal, pipeline: pipe_a, stage: st_a1,
                               pipeline_name: pipe_a.name, stage_name: st_a1.name, stage_outcome: 'open',
                               entered_at: day_at, exited_at: day_at + 1.hour, reliable_since: day_at)
      create(:crm_stage_visit, account: account, deal: moved_deal, pipeline: pipe_b, stage: st_b1,
                               pipeline_name: pipe_b.name, stage_name: st_b1.name, stage_outcome: 'open',
                               entered_at: day_at + 1.hour, exited_at: day_at + 2.hours, reliable_since: day_at)
      create(:crm_stage_visit, account: account, deal: moved_deal, pipeline: pipe_b, stage: st_b_won,
                               pipeline_name: pipe_b.name, stage_name: st_b_won.name, stage_outcome: 'won',
                               entered_at: day_at + 2.hours, exited_at: nil, reliable_since: day_at)

      crm = run_query[:crm_diagnostics]
      stages = crm[:stage_conversion_and_time]
      row_a1 = stages.find { |r| r[:stage_id] == st_a1.id }
      row_b1 = stages.find { |r| r[:stage_id] == st_b1.id }
      row_b_won = stages.find { |r| r[:stage_id] == st_b_won.id }

      expect(crm.dig(:summary, :won_deals_count)).to eq(1)
      expect(row_a1[:pipeline_entered_deals_count]).to eq(1)
      expect(row_a1[:pipeline_won_deals_count]).to eq(0)
      expect(row_a1[:won_deals_count]).to eq(0)
      expect(row_b1[:pipeline_entered_deals_count]).to eq(1)
      expect(row_b1[:pipeline_won_deals_count]).to eq(1)
      expect(row_b_won[:won_deals_count]).to eq(1)
    end

    it 'QA R4 #4: groups multi-channel ad clicks of one contact under each event channel without double-counting revenue' do
      inbox_two = create(:inbox, account: account, name: 'Instagram Direct', channel_type: 'Channel::Instagram')
      service = create(:scheduling_service, account: account, name: 'Услуга', base_price: 10_000)
      doctor = create(:scheduling_resource, account: account, name: 'Врач', specialty: 'Терапевт')
      form = create(:lead_form, account: account, name: 'Общая форма')

      c1 = create(:contact, account: account)
      conv1 = create(:conversation, account: account, inbox: inbox, contact: c1)
      msg1 = create(:message, account: account, inbox: inbox, conversation: conv1, sender: c1, created_at: day_at)
      create(:meta_ad_referral, account: account, inbox: inbox, conversation: conv1, contact: c1,
                                message: msg1, ad_id: 'multi_ad_1', headline: 'Общая кампания', received_at: day_at)
      conv1_b = create(:conversation, account: account, inbox: inbox_two, contact: c1)
      msg1_b = create(:message, account: account, inbox: inbox_two, conversation: conv1_b, sender: c1, created_at: day_at + 10.minutes)
      create(:meta_ad_referral, account: account, inbox: inbox_two, conversation: conv1_b, contact: c1,
                                message: msg1_b, ad_id: 'multi_ad_1', headline: 'Общая кампания', received_at: day_at + 10.minutes)
      create(:scheduling_appointment, account: account, contact: c1, conversation: conv1,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 10_000, starts_at: day_at + 2.hours, created_at: day_at + 1.hour)

      c2 = create(:contact, account: account)
      conv2 = create(:conversation, account: account, inbox: inbox_two, contact: c2)
      msg2 = create(:message, account: account, inbox: inbox_two, conversation: conv2, sender: c2, created_at: day_at)
      create(:meta_ad_referral, account: account, inbox: inbox_two, conversation: conv2, contact: c2,
                                message: msg2, ad_id: 'multi_ad_1', headline: 'Общая кампания', received_at: day_at)
      create(:scheduling_appointment, account: account, contact: c2, conversation: conv2,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 20_000, starts_at: day_at + 3.hours, created_at: day_at + 1.hour)

      c3 = create(:contact, account: account)
      create(:lead_submission, account: account, lead_form: form, contact: c3, inbox: inbox,
                               source_kind: 'api', utm: { 'utm_source' => 'meta' }, created_at: day_at)
      create(:scheduling_appointment, account: account, contact: c3,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 3_000, starts_at: day_at + 4.hours, created_at: day_at + 1.hour)

      c4 = create(:contact, account: account)
      create(:lead_submission, account: account, lead_form: form, contact: c4, inbox: inbox_two,
                               source_kind: 'api', utm: { 'utm_source' => 'meta' }, created_at: day_at)
      create(:scheduling_appointment, account: account, contact: c4,
                                      service: service, resource: doctor, status: 'completed',
                                      service_amount: 6_000, starts_at: day_at + 5.hours, created_at: day_at + 1.hour)

      src = run_query[:source_attribution]
      ad_rows = src[:meta_ads].select { |r| r[:ad_id] == 'multi_ad_1' }
      row_inb1 = ad_rows.find { |r| r[:inbox_id] == inbox.id }
      row_inb2 = ad_rows.find { |r| r[:inbox_id] == inbox_two.id }

      expect(row_inb1).to include(referrals_count: 1, leads_count: 1, revenue_kzt: 10_000)
      expect(row_inb2).to include(referrals_count: 2, leads_count: 1, revenue_kzt: 20_000)
      expect(src[:by_inbox].find { |r| r[:inbox_id] == inbox.id }[:revenue_kzt]).to eq(13_000)
      expect(src[:by_inbox].find { |r| r[:inbox_id] == inbox_two.id }[:revenue_kzt]).to eq(26_000)
      expect(src.dig(:summary, :revenue_kzt)).to eq(39_000)
    end

    it 'QA R4 #11: deduplicates two provider records of one answered call in TeamQuery to match CallsQuery' do
      binding = create(:telephony_agent_binding, account: account, user: agent)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, assignee: agent)

      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: binding,
                                      provider: 'asterisk', external_call_ref: 'dup-call-root',
                                      direction: 'inbound', status: 'completed',
                                      started_at: day_at, answered_at: day_at + 2.seconds, ended_at: day_at + 42.seconds,
                                      duration_seconds: 40,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:dup-1' } })
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: binding,
                                      provider: 'asterisk', external_call_ref: 'dup-call-branch',
                                      direction: 'inbound', status: 'completed',
                                      started_at: day_at + 1.second, answered_at: day_at + 2.seconds, ended_at: day_at + 42.seconds,
                                      duration_seconds: 40,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:dup-1',
                                                                  'logical_call_group_ref' => 'dup-call-root' } })

      calls_result = Reports::CallsQuery.new(
        account: account, params: { from_date: '2026-10-10', to_date: '2026-10-15' }
      ).perform
      team = run_query[:team_end_to_end]
      agent_row = team[:agents].find { |r| r[:user_id] == agent.id }

      expect(calls_result.dig(:summary, :logical_call_count)).to eq(1)
      expect(team.dig(:summary, :calls_total_count)).to eq(1)
      expect(team.dig(:summary, :calls_over_threshold_count)).to eq(1)
      expect(agent_row[:calls_total_count]).to eq(1)
      expect(agent_row[:calls_over_threshold_count]).to eq(1)
    end

    it 'QA R5 #4: preserves operator attribution from secondary row of a merged logical call when canonical row has nil agent' do
      binding = create(:telephony_agent_binding, account: account, user: agent)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, assignee: nil)

      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: nil,
                                      provider: 'asterisk', external_call_ref: 'merge-attr-root',
                                      direction: 'inbound', status: 'completed',
                                      started_at: day_at, answered_at: day_at + 2.seconds, ended_at: day_at + 32.seconds,
                                      duration_seconds: 30,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:merge-attr-1',
                                                                  'logical_call_group_ref' => 'merge-attr-root' } })
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: binding,
                                      provider: 'asterisk', external_call_ref: 'merge-attr-child',
                                      direction: 'inbound', status: 'completed',
                                      started_at: day_at + 1.second, answered_at: day_at + 2.seconds, ended_at: day_at + 32.seconds,
                                      duration_seconds: 30,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:merge-attr-1',
                                                                  'logical_call_group_ref' => 'merge-attr-root' } })

      result = run_query
      team = result[:team_end_to_end]
      agent_row = team[:agents].find { |r| r[:user_id] == agent.id }

      expect(result.dig(:calls_diagnostics, :summary, :logical_call_count)).to eq(1)
      expect(result.dig(:calls_diagnostics, :call_log, 0, :agent_user_id)).to eq(agent.id)
      expect(team.dig(:summary, :calls_total_count)).to eq(1)
      expect(team.dig(:summary, :calls_over_threshold_count)).to eq(1)
      expect(agent_row[:calls_total_count]).to eq(1)
      expect(agent_row[:calls_over_threshold_count]).to eq(1)
      expect(agent_row[:talk_time_seconds]).to eq(30)
    end

    it 'QA R5 #5: includes late-ingested calls whose created_at is days after started_at in Team and Calls reports' do
      utc_account = create(:account, reporting_timezone: 'UTC')
      utc_agent = create(:user, account: utc_account, role: :agent, name: 'Late Ingest Operator')
      utc_inbox = create(:inbox, account: utc_account, name: 'SIP UTC')
      binding = create(:telephony_agent_binding, account: utc_account, user: utc_agent)
      num_binding = create(:telephony_number_binding, account: utc_account, inbox: utc_inbox)

      call_start = Time.iso8601('2026-03-29T10:00:00Z')
      ingested_at = Time.iso8601('2026-03-31T10:00:00Z')
      create(:telephony_call_session, account: utc_account, inbox: utc_inbox, number_binding: num_binding,
                                      agent_binding: binding, provider: 'asterisk', external_call_ref: 'late-ingest-1',
                                      direction: 'inbound', status: 'completed',
                                      started_at: call_start, answered_at: call_start + 2.seconds,
                                      ended_at: call_start + 32.seconds, duration_seconds: 30,
                                      created_at: ingested_at, updated_at: ingested_at)

      e2e = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      calls = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      operator_row = e2e.dig(:team_end_to_end, :agents).find { |r| r[:user_id] == utc_agent.id }

      expect(e2e.dig(:team_end_to_end, :summary, :calls_over_threshold_count)).to eq(1)
      expect(operator_row[:calls_over_threshold_count]).to eq(1)
      expect(e2e.dig(:calls_diagnostics, :summary, :calls_over_threshold_count)).to eq(1)
      expect(calls.dig(:summary, :logical_call_count)).to eq(1)
    end

    it 'QA R6 #2: attributes answered call to conversation assignee instead of canceled parallel-ringing leg agent' do
      other_agent = create(:user, account: account, role: :agent, name: 'Canceled Leg Agent')
      canceled_binding = create(:telephony_agent_binding, account: account, user: other_agent)
      num_binding = create(:telephony_number_binding, account: account, inbox: inbox)
      contact = create(:contact, account: account)
      conv = create(:conversation, account: account, inbox: inbox, contact: contact, assignee: agent)

      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: nil,
                                      provider: 'asterisk', external_call_ref: 'parallel-answered-root',
                                      direction: 'inbound', status: 'completed',
                                      started_at: day_at, answered_at: day_at + 2.seconds, ended_at: day_at + 32.seconds,
                                      duration_seconds: 30,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:parallel-1' } })
      create(:telephony_call_session, account: account, inbox: inbox, number_binding: num_binding,
                                      contact: contact, conversation: conv, agent_binding: canceled_binding,
                                      provider: 'asterisk', external_call_ref: 'parallel-canceled-branch',
                                      direction: 'inbound', status: 'canceled',
                                      started_at: day_at, answered_at: nil, ended_at: day_at + 2.seconds,
                                      duration_seconds: 0,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'logical:parallel-1',
                                                                  'logical_call_group_ref' => 'parallel-answered-root' } })

      result = run_query
      team = result[:team_end_to_end]
      owner_row = team[:agents].find { |r| r[:user_id] == agent.id }
      canceled_row = team[:agents].find { |r| r[:user_id] == other_agent.id }

      expect(result.dig(:calls_diagnostics, :call_log, 0, :agent_user_id)).to eq(agent.id)
      expect(owner_row[:calls_over_threshold_count]).to eq(1)
      expect(owner_row[:talk_time_seconds]).to eq(30)
      expect(canceled_row[:calls_total_count]).to eq(0)
      expect(canceled_row[:calls_over_threshold_count]).to eq(0)
      expect(canceled_row[:talk_time_seconds]).to eq(0)
    end

    it 'QA R6 #3: assigns cross-day call with late-ingested first leg to 29.03 across Team, Calls, and Diagnostics' do
      utc_account = create(:account, reporting_timezone: 'UTC')
      utc_agent = create(:user, account: utc_account, role: :agent, name: 'Midnight Operator')
      utc_inbox = create(:inbox, account: utc_account, name: 'SIP UTC Midnight')
      binding = create(:telephony_agent_binding, account: utc_account, user: utc_agent)
      num_binding = create(:telephony_number_binding, account: utc_account, inbox: utc_inbox)

      first_start = Time.iso8601('2026-03-29T23:55:00Z')
      late_ingest = Time.iso8601('2026-04-03T10:00:00Z')
      second_start = Time.iso8601('2026-03-30T00:05:00Z')

      create(:telephony_call_session, account: utc_account, inbox: utc_inbox, number_binding: num_binding,
                                      provider: 'asterisk', external_call_ref: 'cross-day-leg-1',
                                      direction: 'inbound', status: 'missed',
                                      started_at: first_start, answered_at: nil, ended_at: first_start + 10.seconds,
                                      duration_seconds: 0, created_at: late_ingest, updated_at: late_ingest,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'cross-day-key-1' } })
      create(:telephony_call_session, account: utc_account, inbox: utc_inbox, number_binding: num_binding,
                                      agent_binding: binding, provider: 'asterisk', external_call_ref: 'cross-day-leg-2',
                                      direction: 'inbound', status: 'completed',
                                      started_at: second_start, answered_at: second_start + 2.seconds,
                                      ended_at: second_start + 32.seconds, duration_seconds: 30,
                                      created_at: second_start, updated_at: second_start + 32.seconds,
                                      metadata: { 'metadata' => { 'logical_call_key' => 'cross-day-key-1' } })

      e2e29 = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      e2e30 = described_class.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform
      calls29 = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      calls30 = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform

      expect(calls29.dig(:summary, :logical_call_count)).to eq(1)
      expect(e2e29.dig(:team_end_to_end, :summary, :calls_over_threshold_count)).to eq(1)
      expect(e2e29.dig(:calls_diagnostics, :summary, :calls_over_threshold_count)).to eq(1)
      expect(calls30.dig(:summary, :logical_call_count)).to eq(0)
      expect(e2e30.dig(:team_end_to_end, :summary, :calls_over_threshold_count)).to eq(0)
      expect(e2e30.dig(:calls_diagnostics, :summary, :calls_over_threshold_count)).to eq(0)
    end

    it 'QA R7 #2: counts parent-child call without shared provider key on 29.03 across Calls, Team, and Diagnostics' do
      utc_account = create(:account, reporting_timezone: 'UTC')
      utc_agent = create(:user, account: utc_account, role: :agent, name: 'Parent Child Operator')
      utc_inbox = create(:inbox, account: utc_account, name: 'SIP UTC Parent Child')
      binding = create(:telephony_agent_binding, account: utc_account, user: utc_agent)
      num_binding = create(:telephony_number_binding, account: utc_account, inbox: utc_inbox)

      parent_start = Time.iso8601('2026-03-29T23:55:00Z')
      late_ingest = Time.iso8601('2026-04-03T10:00:00Z')
      child_start = Time.iso8601('2026-03-30T00:05:00Z')

      create(:telephony_call_session, account: utc_account, inbox: utc_inbox, number_binding: num_binding,
                                      provider: 'asterisk', external_call_ref: 'e2e-pc-parent',
                                      direction: 'inbound', status: 'missed',
                                      started_at: parent_start, answered_at: nil, ended_at: parent_start + 10.seconds,
                                      duration_seconds: 0, created_at: late_ingest, updated_at: late_ingest,
                                      metadata: {})
      create(:telephony_call_session, account: utc_account, inbox: utc_inbox, number_binding: num_binding,
                                      agent_binding: binding, provider: 'asterisk', external_call_ref: 'e2e-pc-child',
                                      direction: 'inbound', status: 'completed',
                                      started_at: child_start, answered_at: child_start + 2.seconds,
                                      ended_at: child_start + 32.seconds, duration_seconds: 30,
                                      created_at: child_start, updated_at: child_start + 32.seconds,
                                      metadata: { 'metadata' => { 'logical_call_group_ref' => 'e2e-pc-parent' } })

      e2e29 = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      e2e30 = described_class.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform
      e2e_both = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-30' }).perform
      calls29 = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
      calls30 = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform
      calls_both = Reports::CallsQuery.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-30' }).perform

      expect([
               calls29.dig(:summary, :logical_call_count),
               e2e29.dig(:team_end_to_end, :summary, :calls_over_threshold_count),
               e2e29.dig(:calls_diagnostics, :summary, :calls_over_threshold_count),
               e2e29.dig(:calls_diagnostics, :call_log, 0, :answered)
             ]).to eq([1, 1, 1, true])
      expect([
               calls30.dig(:summary, :logical_call_count),
               e2e30.dig(:team_end_to_end, :summary, :calls_over_threshold_count),
               e2e30.dig(:calls_diagnostics, :summary, :calls_over_threshold_count)
             ]).to eq([0, 0, 0])
      expect([
               calls_both.dig(:summary, :logical_call_count),
               e2e_both.dig(:team_end_to_end, :summary, :calls_over_threshold_count),
               e2e_both.dig(:calls_diagnostics, :summary, :calls_over_threshold_count)
             ]).to eq([1, 1, 1])
    end
  end
end
