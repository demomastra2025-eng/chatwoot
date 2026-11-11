require 'rails_helper'

RSpec.describe Captain::McpServerPolicy do
  let(:account) { create(:account) }
  let(:client) { create(:user, account: account, role: :administrator) }

  it 'requires verified platform context for all management actions' do
    contexts = [
      [{ user: client }, false],
      [{ user: client, super_admin_impersonation: { 'type' => 'super_admin_impersonation' } }, false],
      [{ user: create(:super_admin) }, true],
      [{ user: client, super_admin_impersonation: { 'type' => 'super_admin_impersonation', 'actor_id' => 1 } }, true]
    ]
    actions = %i[index show create update test surface read_resource fetch_resource_template fetch_prompt task_get task_result task_cancel
                 oauth_start oauth_disconnect destroy]
    contexts.each do |context, expected|
      actions.each { |action| expect(described_class.new(context, Captain::McpServer).public_send("#{action}?")).to eq(expected) }
    end
  end
end
