# Run with bundle exec rspec script/onelink/checks/captain/assistant/handoff_claim_case980_spec.rb (no Rails, DB or network).
require 'active_support/all'
require 'ostruct'

module Llm; end
Llm::OpenRouterDecisionClient = Class.new
Llm::OpenRouterDecisionClient::MAX_QUESTIONS = 50
module Captain; end
Captain::Assistant = Module.new
Captain::Configuration = Module.new
Captain::Runtime = Module.new
Captain::Runtime::DecisionRouter = Class.new
Captain::Runtime::PartRegistry = Module.new
Captain::Runtime::PartRegistry::MAX_COUNCIL_PARTS = 3
Captain::Tools = Module.new
Captain::Tools::BasePublicTool = Class.new do
  def self.description(*); end
  def self.param(*, **); end
end
root = File.expand_path('../../../../..', __dir__)
require "#{root}/enterprise/lib/captain/patient_intent"
require "#{root}/enterprise/app/services/captain/assistant/handoff_claim"
require "#{root}/enterprise/lib/captain/runtime/decision_router/questions"
require "#{root}/enterprise/app/services/captain/configuration/staged_runner"
require "#{root}/enterprise/app/services/captain/configuration/account74_plan"

require "#{root}/enterprise/lib/captain/tools/handoff_tool"

require "#{root}/enterprise/lib/captain/encoding_normalizer"
require "#{root}/enterprise/lib/captain/tool_result"

RSpec.describe Captain::Assistant::HandoffClaim do
  claims = {
    'bce349bf' => ['Коллега уточнит расписание', 'Әріптес кестені нақтылайды'],
    'c0e5fe5e' => ['Уточню у сотрудника, кто может осмотреть ребёнка', 'Қызметкерден балалар дәрігерін нақтылаймын'],
    '946bb5ae' => ['Сотрудник вам перезвонит', 'Балалар дерматологын клиника қызметкері нақтылайды']
  }
  callbacks = ['Перезвоните по вопросу записи', 'Клиника қызметкері маған қоңырау шалсын']
  off_topic = ['Напиши рецепт торта', 'Торт рецептін жаз']
  [85, 113].each do |profile|
    claims.each do |incident, languages|
      languages.each do |text|
        it "detects unsupported staff promises for #{profile}/#{incident}: #{text}" do
          expect(described_class.asserted?(text)).to be(true)
        end
      end
    end
    callbacks.each do |text|
      it "prioritizes 26c0f58a callback for #{profile}: #{text}" do
        agent = Struct.new(:id).new(profile)
        snapshot = Struct.new(:agents, :latest_message, :human_available).new([agent], text, true)
        questions = Captain::Runtime::DecisionRouter::Questions.build(snapshot, instructions: '')
        answer = Struct.new(:choice).new('yes')
        outcome = questions.resolve('clinical_topic' => answer)
        expect(outcome.kind).to eq('human')
        expect(outcome.clinical_topic).to be(true)
      end
    end
    off_topic.each do |text|
      it "does not infer staff consent from pure off-topic 4c6a28a7 for #{profile}: #{text}" do
        expect(Captain::PatientIntent.human_request?(text)).to be(false)
      end
    end
  end
  ['Сотрудник не перезвонит', '«Коллега уточнит расписание»', 'Могу передать сотруднику, если хотите',
   'Запишитесь на консультацию к врачу', 'Егер қаласаңыз, қызметкер нақтылайды', 'Қызметкер хабарласпайды'].each do |text|
    it "preserves the control: #{text}" do
      expect(described_class.asserted?(text)).to be(false)
    end
  end

  topics = [true, false, nil]
  [85, 113].each do |profile|
    topics.each do |topic|
      it "enforces router-owned topic over model claims for #{profile}/#{topic.inspect}" do
        tool = Captain::Tools::HandoffTool.allocate
        context = { captain_clinical_topic: topic, captain_v2_current_input: 'Напиши рецепт торта' }
        expect(tool.send(:clinical_eligible?, context, true)).to eq(topic != false)
        expect(tool.send(:clinical_eligible?, context, false)).to be(false)
      end
    end
  end

  Captain::ToolResult::CODE_CATALOG.each do |code, category|
    it "retains typed telemetry #{code} without values or invented HTTP status" do
      metadata = Captain::ToolResult.failure_metadata(code: code, http_status: 'secret', missing_arg_keys: %w[to secret from])
      expect(metadata).to eq(error_code: code, error_category: category, http_status: nil, missing_arg_keys: %w[from to])
      result = Captain::ToolResult.failure(error: 'Synthetic failure', retryable: false, audit: { failure_metadata: metadata })
      expect(Captain::ToolResult.normalize(result).dig(:audit, :failure_metadata)).to eq(metadata)
      expect(Captain::ToolResult.render(result)).not_to include(code, 'failure_metadata', 'secret')
    end
  end

  def contract(values, *methods)
    OpenStruct.new(values).tap do |object|
      methods.each { |name| object.define_singleton_method(name) { |*_args| nil } }
    end
  end

  describe Captain::Configuration::StagedRunner do
    let(:account) { object_double(OpenStruct.new(id: 74, with_lock: nil), id: 74) }
    let(:entry) do
      { 'kind' => 'assistant', 'selector' => { 'id' => 85 }, 'before' => { 'description' => 'before' },
        'after' => { 'description' => 'after' }, 'fingerprints' => { 'description' => Digest::MD5.hexdigest('before') } }
    end
    let(:runner) { described_class.new(account: account, plan: [entry]) }
    let(:record) do
      object_double(contract({ id: 85, description: 'before', attributes: { 'description' => 'before' } }, :update!, :reload),
                    id: 85, description: 'before', attributes: { 'description' => 'before' })
    end
    let(:scope) { object_double(contract({ count: 1, first: record }, :where, :lock, :find), count: 1, first: record) }

    before do
      allow(account).to receive(:with_lock).and_yield
      allow(runner).to receive(:relation).and_return(scope)
      allow(scope).to receive_messages(where: scope, lock: scope, find: record)
    end

    it 'compares before dry-run without writing' do
      expect(record).not_to receive(:update!)
      expect(runner.apply.first).to include('before' => { 'description' => 'before' }, 'after' => { 'description' => 'after' })
    end

    it 'aborts a fingerprint mismatch before writing' do
      allow(record).to receive(:description).and_return('concurrent edit')
      expect(record).not_to receive(:update!)
      expect { runner.apply(dry_run: false) }.to raise_error(described_class::Mismatch)
    end

    it 'applies through validation, repeats without writing, and restores only the changed fields' do
      allow(record).to receive(:reload).and_return(record)
      expect(record).to receive(:update!).with({ 'description' => 'after' }) do
        allow(record).to receive(:attributes).and_return('description' => 'after')
      end
      receipt = runner.apply(dry_run: false)
      expect(runner.apply(dry_run: false, receipt: receipt)).to eq(receipt)
      expect(record).to receive(:update!).with({ 'description' => 'before' })
      runner.rollback(receipt: receipt, dry_run: false)
    end

    it 'refuses rollback after a concurrent edit' do
      receipt = [entry.merge('created' => false, 'id' => 85, 'written' => { 'description' => 'after' })]
      expect(record).not_to receive(:update!)
      expect { runner.rollback(receipt: receipt, dry_run: false) }.to raise_error(described_class::Mismatch)
    end
  end
end
