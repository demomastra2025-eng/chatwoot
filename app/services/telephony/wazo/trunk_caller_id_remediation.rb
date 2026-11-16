# frozen_string_literal: true

# Staged only: the caller must persist the plan before applying it.
class Telephony::Wazo::TrunkCallerIdRemediation
  BAD_OPTION = ['callerid', '<unknown>'].freeze

  def initialize(client:, verify_runtime:)
    raise ArgumentError, 'Runtime verifier must be callable' unless verify_runtime.respond_to?(:call)

    @client = client
    @verify_runtime = verify_runtime
  end

  def plan(endpoint_uuid:, expected_name:, trunk_id:, tenant_uuid:)
    endpoint = read_endpoint(endpoint_uuid, expected_name, trunk_id, tenant_uuid)
    before = endpoint.fetch('endpoint_section_options')
    raise 'Invalid endpoint options' unless before.is_a?(Array) && before.all? { |pair| pair.is_a?(Array) && pair.size == 2 }

    {
      'endpoint_uuid' => endpoint_uuid, 'name' => expected_name, 'trunk_id' => trunk_id, 'tenant_uuid' => tenant_uuid,
      'before' => before.map(&:dup), 'after' => before.reject { |pair| pair == BAD_OPTION }
    }
  end

  def apply(plan, dry_run: true)
    transition(plan, 'before', 'after', dry_run: dry_run)
  end

  def rollback(plan, dry_run: true)
    transition(plan, 'after', 'before', dry_run: dry_run)
  end

  private

  def read_endpoint(uuid, name, trunk_id, tenant_uuid)
    raise 'Tenant mismatch' if tenant_uuid.to_s.empty? || @client.tenant_uuid != tenant_uuid
    raise 'Trunk mismatch' unless @client.trunk(trunk_id).dig('endpoint_sip', 'uuid') == uuid

    endpoint = @client.sip_endpoint(uuid)
    raise 'Endpoint mismatch' unless endpoint['name'] == name && endpoint['tenant_uuid'] == tenant_uuid

    endpoint
  end

  def verify!(plan, to, target)
    actual = @client.sip_endpoint(plan.fetch('endpoint_uuid')).fetch('endpoint_section_options')
    raise 'Confd verification failed; retain plan for recovery' unless actual == target
    raise 'PJSIP verification failed; retain plan for recovery' unless @verify_runtime.call(plan, to) == true
  end

  def transition(plan, from, to, dry_run:)
    fresh = self.plan(endpoint_uuid: plan.fetch('endpoint_uuid'), expected_name: plan.fetch('name'),
                      trunk_id: plan.fetch('trunk_id'), tenant_uuid: plan.fetch('tenant_uuid'))
    # Never accept a hand-edited plan that changes other options.
    raise 'Invalid plan delta' unless plan.fetch('after') == plan.fetch('before').reject { |pair| pair == BAD_OPTION }

    current = fresh.fetch('before')
    target = plan.fetch(to)
    raise 'Endpoint changed since staging' unless [plan.fetch(from), target].include?(current)
    return :dry_run if dry_run

    @client.update_sip_endpoint(plan.fetch('endpoint_uuid'), endpoint_section_options: target) unless current == target
    verify!(plan, to, target)

    current == target ? :unchanged : :changed
  end
end
