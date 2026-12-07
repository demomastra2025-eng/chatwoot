class Crm::Appointments::DeliveryPolicy
  KEY = 'playground_run_policy'.freeze

  def self.current
    Current.playground_run_policy if Current.respond_to?(:playground_run_policy)
  end

  def self.stamp_in_memory!(deal)
    state = deal.appointment_automation_state.to_h.deep_dup
    current.nil? ? state.delete(KEY) : state[KEY] = current.deep_dup
    deal.appointment_automation_state = state
  end

  def self.stamp!(deal)
    return if current.nil? && !Crm::Deal.where(id: deal.id).exists?(['appointment_automation_state ? :key', { key: KEY }])

    deal.with_lock do
      state = deal.appointment_automation_state.to_h
      next if state.fetch(KEY, :missing) == (current.nil? ? :missing : current)

      stamp_in_memory!(deal)
      deal.save! if deal.changed?
    end
  end

  def self.with(deal, &)
    return yield unless defined?(Outbound::PlaygroundDeliveryPolicy)

    # A causal queued job keeps its original taint. A newly scheduled clock check reads the latest native state.
    cause = current
    state = deal.appointment_automation_state.to_h
    policy = if cause.nil? && state.key?(KEY)
               state[KEY].nil? ? {} : state[KEY]
             else
               cause
             end
    Outbound::PlaygroundDeliveryPolicy.with(policy, &)
  end
end
