# frozen_string_literal: true

class Telephony::Wazo::RingGroupProvisioningService
  STRATEGIES = %w[all least_recent fewest_calls memorized_round_robin random weight_random linear].freeze

  def initialize(account:, inbox:, client: nil, sip_context: nil)
    @account = account
    @inbox = inbox
    @client = client || Telephony::Wazo::ApiClient.for_connection(connection)
    @sip_context = (sip_context.presence || connection&.metadata.to_h['wazo_internal_context'].presence || ENV.fetch('TELEPHONY_WAZO_SIP_CONTEXT',
                                                                                                                     nil)).to_s.strip
  end

  def sync!(ring_strategy: 'all', timeout: 45, user_timeout: 25, retry_delay: 5, group_extension: nil, bind_incalls: true)
    validate_strategy!(ring_strategy)
    matching_incalls
    matching_incall_context
    group = upsert_group!(ring_strategy: ring_strategy, timeout: timeout, user_timeout: user_timeout, retry_delay: retry_delay)
    group_uuid = group.fetch('uuid')
    group_id = group.fetch('id')

    member_uuids = active_wazo_user_uuids
    users_payload = member_uuids.each_with_index.map { |uuid, idx| { uuid: uuid, priority: idx + 1 } }
    client.update_group_user_members(group_uuid, users_payload)

    ext_id = sync_group_extension!(group_uuid, group_extension) if group_extension.present?
    bound_incall_ids = bind_inbox_incalls_to_group!(group_id, timeout) if bind_incalls

    result = group_result(group, member_uuids, ring_strategy, group_extension).merge(
      group_extension_id: ext_id, bound_incall_ids: bound_incall_ids || []
    ).compact
    persist_group_refs!(result)
    result
  end

  private

  attr_reader :account, :inbox, :client, :sip_context

  def group_result(group, members, strategy, extension)
    {
      group_id: group.fetch('id'), group_uuid: group.fetch('uuid'), group_label: group_label,
      ring_strategy: strategy, member_user_uuids: members, group_extension: extension.presence,
      incall_id: matching_incalls.first&.fetch('id', nil),
      incall_context: matching_incall_context,
      internal_context: sip_context.presence
    }
  end

  def persist_group_refs!(result)
    refs = result.slice(:group_id, :group_uuid, :group_extension, :group_extension_id, :incall_id, :incall_context, :internal_context)
    connection&.merge_metadata!(refs.transform_keys { |key| "wazo_#{key}" })
  end

  def validate_strategy!(strategy)
    return if STRATEGIES.include?(strategy.to_s)

    raise Telephony::Error.new(
      code: 'WAZO_GROUP_STRATEGY_INVALID',
      message: "Unsupported Wazo ring group strategy: #{strategy}",
      status: :unprocessable_content
    )
  end

  def group_label
    "OneLink Inbox #{inbox.id}"
  end

  def upsert_group!(ring_strategy:, timeout:, user_timeout:, retry_delay:)
    payload = {
      label: group_label,
      ring_strategy: ring_strategy.to_s,
      timeout: timeout.to_i,
      user_timeout: user_timeout.to_i,
      retry_delay: retry_delay.to_i,
      ring_in_use: false
    }
    existing = existing_group
    if existing
      verify_group_members!(existing)
      client.update_group(existing.fetch('uuid'), payload)
      existing
    else
      client.create_group(payload)
    end
  end

  def existing_group
    groups = client.groups
    configured_id = connection&.metadata.to_h['wazo_group_id']
    return groups.find { |group| group['label'] == group_label } if configured_id.blank?

    groups.find { |group| group['id'].to_s == configured_id.to_s } || ownership_error!
  end

  def connection
    binding = inbox.telephony_number_binding
    binding&.provider_connection || account.telephony_provider_connections.find_by(
      id: inbox.channel&.provider_config_hash.to_h['provider_connection_id']
    )
  end

  def ownership_error!
    raise Telephony::Error.new(code: 'WAZO_GROUP_OWNERSHIP_INVALID', message: 'Wazo group or route ownership is not proven',
                               status: :unprocessable_content)
  end

  def verify_group_members!(group)
    remote = client.group(group.fetch('uuid'))
    members = remote.dig('members', 'users')
    ownership_error! unless members.is_a?(Array)
    known = active_wazo_user_uuids
    ownership_error! unless members.all? { |member| member.is_a?(Hash) && known.include?(member['uuid']) }
    other_members = remote.fetch('members', {}).except('users').values
    ownership_error! if other_members.any?(&:present?)
  end

  def matching_incalls
    @matching_incalls ||= begin
      meta = connection&.metadata.to_h
      matches = client.incalls.select { |inc| incall_owned?(inc, meta) }
      ownership_error! if matches.size > 1
      ownership_error! if matches.empty? && configured_incall_route?(meta)
      matches
    end
  end

  def configured_incall_route?(meta)
    meta.values_at('wazo_incall_id', 'wazo_incall_context').any?(&:present?)
  end

  def matching_incall_context
    configured = connection&.metadata.to_h['wazo_incall_context'].presence
    return configured if configured

    contexts = matching_incalls.flat_map { |inc| Array(inc['extensions']) }.filter_map do |ext|
      ext['context'].presence if inbox_clean_dids.include?(sanitize_did(ext['exten']))
    end.uniq
    ownership_error! if contexts.many?
    contexts.first
  end

  def incall_owned?(inc, meta)
    return false if meta['wazo_incall_id'].present? && inc['id'].to_s != meta['wazo_incall_id'].to_s

    Array(inc['extensions']).any? do |ext|
      inbox_clean_dids.include?(sanitize_did(ext['exten'])) &&
        (meta['wazo_incall_context'].blank? || ext['context'] == meta['wazo_incall_context'])
    end
  end

  def active_wazo_user_uuids
    inbox.telephony_sip_profiles
         .where(account_id: account.id, provider_connection_id: connection&.id, status: 'active', enabled: true)
         .filter_map { |profile| profile.metadata.to_h['wazo_user_uuid'].presence }
         .uniq
  end

  def sync_group_extension!(group_uuid, group_extension)
    if sip_context.blank?
      raise Telephony::Error.new(
        code: 'WAZO_SIP_CONTEXT_NOT_CONFIGURED',
        message: 'Wazo SIP context is required to bind a ring group extension',
        status: :service_unavailable
      )
    end

    ext = client.extensions.find { |e| e['context'] == sip_context && e['exten'].to_s == group_extension.to_s } ||
          client.create_extension(context: sip_context, exten: group_extension.to_s)
    ext_id = ext.fetch('id')
    client.associate_group_extension(group_uuid, ext_id)
    ext_id
  end

  def bind_inbox_incalls_to_group!(group_id, timeout)
    dids = inbox_clean_dids
    return [] if dids.empty?

    destination = { type: 'group', group_id: group_id, ring_time: timeout.to_i }
    matching_incalls.map do |inc|
      inc_id = inc.fetch('id')
      client.update_incall(inc_id, destination: destination)
      inc_id
    end
  end

  def inbox_clean_dids
    Telephony::NumberBinding.where(account_id: account.id, inbox_id: inbox.id)
                            .flat_map { |b| [sanitize_did(b.phone_number), sanitize_did(b.ingress_number)] }
                            .compact_blank.uniq
  end

  def sanitize_did(value)
    digits = value.to_s.gsub(/\D/, '')
    digits = "7#{digits[1..]}" if digits.length == 11 && digits.start_with?('8')
    digits
  end
end
