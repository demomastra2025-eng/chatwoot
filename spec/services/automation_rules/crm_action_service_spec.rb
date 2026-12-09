require 'rails_helper'

RSpec.describe AutomationRules::CrmActionService do
  include ActiveJob::TestHelper

  let(:account) { create(:account) }

  describe 'deal actions' do
    let(:pipeline) { create(:crm_pipeline, account: account) }
    let(:stage) { create(:crm_stage, account: account, pipeline: pipeline) }
    let(:next_stage) do
      create(
        :crm_stage,
        account: account,
        pipeline: pipeline,
        name: 'Won',
        outcome: 'won',
        color: '#16a34a'
      )
    end
    let(:owner) do
      user = create(:user)
      create(:account_user, account: account, user: user)
      user
    end
    let(:deal) { create(:crm_deal, account: account, pipeline: pipeline, stage: stage) }
    let(:rule) do
      create(
        :automation_rule,
        account: account,
        event_name: 'deal_updated',
        conditions: [{ attribute_key: 'stage_id', filter_operator: 'equal_to', values: [stage.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'send_webhook_event', action_params: ['https://example.com/hooks/deals'] }]
      )
    end

    before do
      account.enable_features!('crm_deals')
    end

    it 'enqueues a webhook with deal payload and changed attributes' do
      service = described_class.new(
        rule,
        account,
        deal,
        entity_kind: 'deal',
        options: { changed_attributes: { 'title' => ['Old title', 'New title'] } }
      )

      expect do
        with_modified_env(CRM_AUTOMATION_SIGNED_WEBHOOKS_ENABLED: 'true') { service.perform }
      end.to have_enqueued_job(WebhookJob).with(
        'https://example.com/hooks/deals',
        hash_including(
          event: 'automation_event.deal_updated',
          deal: hash_including(id: deal.id, title: deal.title),
          changed_attributes: [{ 'title' => { previous_value: 'Old title', current_value: 'New title' } }]
        )
      )
    end

    it 'queues the legacy format for a registered target before signing is enabled' do
      url = 'https://example.com/hooks/deals'
      create(:webhook, account: account, url: url, subscriptions: ['message_created'])

      with_modified_env CRM_AUTOMATION_SIGNED_WEBHOOKS_ENABLED: nil do
        expect do
          described_class.new(rule, account, deal, entity_kind: 'deal').perform
        end.to have_enqueued_job(WebhookJob).with(url, hash_including(event: 'automation_event.deal_updated')).on_queue('medium')
      end
    end

    it 'keeps chained stage notifications signed-only when the rollout is disabled' do
      create(:webhook, account: account, url: 'https://example.com/hooks/deals', subscriptions: ['message_created'])
      service = described_class.new(rule, account, deal, entity_kind: 'deal', options: { stage_notifications_only: true })

      with_modified_env CRM_AUTOMATION_SIGNED_WEBHOOKS_ENABLED: nil do
        expect { service.perform }.not_to have_enqueued_job(WebhookJob)
      end
    end

    it 'signs the sales stage webhook using the same account registration and raw body' do
      url = 'https://example.com/webhooks/onelink'
      rule.update!(event_name: 'deal_stage_changed', actions: [{ action_name: 'send_webhook_event', action_params: [url] }])
      webhook = create(:webhook, account: account, url: url, subscriptions: ['message_created'])
      allow(SafeFetch).to receive(:fetch) do |target, **options|
        headers = options[:headers]
        timestamp = headers.fetch('X-OneLink-Timestamp')
        expected_signature = OpenSSL::HMAC.hexdigest('SHA256', webhook.secret, "#{timestamp}.#{options[:body]}")
        expect(target).to eq(url)
        expect(headers).to include('X-OneLink-Signature' => "sha256=#{expected_signature}", 'X-OneLink-Delivery' => be_present)
        expect(JSON.parse(options[:body])).to include(
          'event' => 'automation_event.deal_stage_changed', 'account' => include('id' => account.id)
        )
      end

      with_modified_env CRM_AUTOMATION_SIGNED_WEBHOOKS_ENABLED: 'true' do
        described_class.new(rule, account, deal, entity_kind: 'deal', options: { stage_notifications_only: true }).perform
      end
      expect(enqueued_jobs.find { |job| job[:job] == WebhookJob }.to_json).not_to include(webhook.secret)
      perform_enqueued_jobs(only: WebhookJob)
      expect(SafeFetch).to have_received(:fetch).once
    end

    it 'uses the event-time webhook snapshot after the live deal changes' do
      original_title = deal.title
      source_snapshot = AutomationRules::CrmMatchingSnapshot.build(deal)
      deal.update!(title: 'Changed after the event')

      snapshot_rule = create(
        :automation_rule,
        account: account,
        event_name: 'deal_updated',
        conditions: [{ attribute_key: 'stage_id', filter_operator: 'equal_to', values: [stage.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'send_webhook_event', action_params: ['https://example.com/hooks/deals'] }]
      )

      expect do
        described_class.new(
          snapshot_rule,
          account,
          deal,
          entity_kind: 'deal',
          options: {
            source_snapshot: source_snapshot,
            changed_attributes: { 'title' => [original_title, 'Changed after the event'] }
          }
        ).perform
      end.to have_enqueued_job(WebhookJob).with(
        'https://example.com/hooks/deals',
        hash_including(deal: hash_including(title: original_title))
      )
    end

    it 'updates deal stage through the native transition path' do
      status_rule = create(
        :automation_rule,
        account: account,
        event_name: 'deal_updated',
        conditions: [{ attribute_key: 'stage_id', filter_operator: 'equal_to', values: [stage.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'change_deal_stage', action_params: [next_stage.id] }]
      )

      described_class.new(status_rule, account, deal, entity_kind: 'deal').perform

      expect(deal.reload.stage_id).to eq(next_stage.id)
    end

    it 'assigns deal owner through the native upsert path' do
      owner_rule = create(
        :automation_rule,
        account: account,
        event_name: 'deal_updated',
        conditions: [{ attribute_key: 'stage_id', filter_operator: 'equal_to', values: [stage.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'assign_deal_owner', action_params: [owner.id] }]
      )

      described_class.new(owner_rule, account, deal, entity_kind: 'deal').perform

      expect(deal.reload.owner_id).to eq(owner.id)
    end
  end

  describe 'task actions' do
    let(:open_status) { create(:crm_task_status, account: account, code: 'todo', category: 'open') }
    let(:done_status) do
      create(
        :crm_task_status,
        account: account,
        code: 'done',
        category: 'done',
        color: Crm::TaskStatus::STANDARD_COLORS.second
      )
    end
    let(:assignee) do
      user = create(:user)
      create(:account_user, account: account, user: user)
      user
    end
    let(:task) { create(:crm_task, account: account, status: open_status) }

    before do
      account.enable_features!('crm_tasks')
    end

    it 'updates task status through the native transition path' do
      rule = create(
        :automation_rule,
        account: account,
        event_name: 'task_updated',
        conditions: [{ attribute_key: 'status_id', filter_operator: 'equal_to', values: [open_status.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'change_task_status', action_params: [done_status.id] }]
      )

      described_class.new(rule, account, task, entity_kind: 'task').perform

      expect(task.reload.status_id).to eq(done_status.id)
      expect(task.completed_at).to be_present
    end

    it 'assigns task assignee through the native upsert path' do
      rule = create(
        :automation_rule,
        account: account,
        event_name: 'task_updated',
        conditions: [{ attribute_key: 'status_id', filter_operator: 'equal_to', values: [open_status.id.to_s], query_operator: nil }],
        actions: [{ action_name: 'assign_task_assignee', action_params: [assignee.id] }]
      )

      described_class.new(rule, account, task, entity_kind: 'task').perform

      expect(task.reload.assignee_id).to eq(assignee.id)
    end
  end
end
