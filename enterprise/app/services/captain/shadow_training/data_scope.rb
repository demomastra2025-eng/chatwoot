# frozen_string_literal: true

module Captain::ShadowTraining::DataScope
  STATE_KEY = :captain_shadow_training_data_scope

  def self.active?
    ActiveSupport::IsolatedExecutionState[STATE_KEY] == true ||
      (defined?(Llm::EventBus) && Llm::EventBus.snapshot_context['project_case_id'] == 'shadow_training')
  end

  def self.with_redaction
    previous = ActiveSupport::IsolatedExecutionState[STATE_KEY]
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = previous
  end

  def self.with(run, &)
    scope_id = Llm::IinTokenVault.conversation_scope_id(run.conversation)
    with_redaction do
      Llm::EgressGuard.with(validation: -> { Captain::ShadowTraining::Eligibility.ensure_run!(run) }) do
        Llm::IinTokenVault.with_scope(account_id: run.account_id, scope_id: scope_id) do
          Llm::EventBus.with_context(project_case_id: 'shadow_training') do
            Llm::PiiSessionPseudonymizer.with_scope(account_id: run.account_id, scope_id: scope_id, conversation: run.conversation, &)
          end
        end
      end
    end
  end
end
