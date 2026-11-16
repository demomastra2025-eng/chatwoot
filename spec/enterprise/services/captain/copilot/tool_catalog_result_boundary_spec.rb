require 'rails_helper'

RSpec.describe Captain::Copilot::ToolCatalog do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:user) { create(:user, account: account, role: :administrator) }
  let(:tool) { build_tool('list_my_appointments') }

  before { account.enable_features!('scheduling') }

  def build_tool(id, conversation: nil)
    described_class.build_tool({ id: id }, assistant: assistant, user: user, conversation: conversation)
  end

  def model_content(tool, arguments = {})
    result = tool.call(arguments)
    chat = RubyLLM::Chat.allocate
    captured = nil
    allow(chat).to receive(:add_message) { |**message| captured = message }
    allow(chat).to receive(:run_callbacks)
    chat.send(:add_tool_result_message, Struct.new(:id).new('synthetic-call'), result)
    content = captured.fetch(:content)
    expect(result).to be_a(String)
    expect(content).not_to include('audit', 'failure_metadata', 'error_category', '=>')
    content
  end

  it 'renders missing-contact JSON only after the internal structured audit' do
    audit = hash_including(failure_metadata: hash_including(error_code: 'contact_missing'))
    expect(Captain::ToolExecutionAuditService).to receive(:record)
      .with(hash_including(result: hash_including(audit: audit))).and_call_original
    expect(model_content(tool)).to eq('{"success":false,"reason":"not_found"}')
  end

  it 'renders scheduling failures as clean JSON on the actual RubyLLM message boundary' do
    conversation = create(:conversation, account: account)
    tool = build_tool('list_my_appointments', conversation: conversation)
    expect(JSON.parse(model_content(tool, status: 'invalid'))).to include('success' => false, 'reason' => 'validation_error')
  end

  it 'renders an early policy denial' do
    allow(Captain::ToolPolicy).to receive(:execution_allowed?).and_return(false)
    expect(model_content(tool)).to start_with('ERROR: ArgumentError:')
  end

  it 'renders an early inactive-tool denial' do
    allow(tool).to receive(:active?).and_return(false)
    expect(model_content(tool)).to eq('ERROR: ArgumentError: Tool is not active for the current account or operator')
  end

  %i[check_arguments! check_result!].each do |check|
    it "renders safety failures from #{check}" do
      error = Llm::SafetyPolicy::UnsafeContentError.new(feature: :assistant, stage: 'tool_arguments', reason: 'synthetic')
      allow(Captain::ToolSafety).to receive(check).and_raise(error)
      expect(model_content(tool)).to start_with('ERROR:')
    end
  end

  it 'renders unavailable safety checks' do
    error = Llm::SafetyPolicy::UnavailableError.new(feature: :assistant, stage: 'tool_arguments', reason: 'synthetic')
    allow(Captain::ToolSafety).to receive(:check_arguments!).and_raise(error)
    expect(model_content(tool)).to start_with('ERROR:')
  end

  it 'renders handoff failures after auditing without changing their visible error' do
    conversation = create(:conversation, account: account)
    tool = build_tool('handoff', conversation: conversation)
    allow(tool).to receive(:runtime_confirmation_required?).and_return(false)
    operations = tool.send(:conversation_operations)
    allow(tool).to receive(:conversation_operations).and_return(operations)
    allow(operations).to receive(:handoff).and_raise(StandardError, 'SYNTHETIC_FAILURE')
    expect(model_content(tool)).to eq('ERROR: StandardError: SYNTHETIC_FAILURE')
  end
end
