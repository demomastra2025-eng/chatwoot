require 'rails_helper'

RSpec.describe Captain::AssistantResponse, type: :model do
  describe '.search' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    it 'embeds semantic queries as search_query input' do
      embedding = Array.new(Captain::Llm::EmbeddingService::VECTOR_DIMENSIONS, 0.1)
      embedding_service = instance_double(Captain::Llm::EmbeddingService, embedding_model: 'google/gemini-embedding-001')
      expect(Captain::Llm::EmbeddingService).to receive(:new).with(account_id: account.id).and_return(embedding_service)
      expect(embedding_service).to receive(:get_embedding)
        .with('shipping policy', input_type: Captain::Llm::EmbeddingService::SEARCH_QUERY_INPUT_TYPE)
        .and_return(embedding)

      results = described_class.search('shipping policy', account_id: account.id, assistant_id: assistant.id)

      expect(results.to_sql).to include('captain_assistant_responses')
      expect(results.to_sql).to include(%("captain_assistant_responses"."account_id" = #{account.id}))
      expect(results.to_sql).to include(%("captain_assistant_responses"."embedding" IS NOT NULL))
      expect(results.to_sql).to include(%("captain_assistant_responses"."embedding_model" = 'google/gemini-embedding-001'))
      expect(results.to_sql).to include("captain_assistant_responses.assistant_id = #{assistant.id}")
    end

    it 'compares the question only with the vectors that the same model made' do
      query_vector = Array.new(Captain::Llm::EmbeddingService::VECTOR_DIMENSIONS, 0.0).tap { |vector| vector[0] = 1.0 }
      same = create(:captain_assistant_response, account: account, assistant: assistant, question: 'Same model?', answer: 'Yes')
      other = create(:captain_assistant_response, account: account, assistant: assistant, question: 'Other model?', answer: 'Yes')
      unmarked = create(:captain_assistant_response, account: account, assistant: assistant, question: 'No marker?', answer: 'Yes')
      same.update_columns(embedding: query_vector, embedding_model: 'google/gemini-embedding-001') # rubocop:disable Rails/SkipsModelValidations
      other.update_columns(embedding: query_vector, embedding_model: 'text-embedding-3-large') # rubocop:disable Rails/SkipsModelValidations
      unmarked.update_columns(embedding: query_vector, embedding_model: nil) # rubocop:disable Rails/SkipsModelValidations
      embedding_service = instance_double(Captain::Llm::EmbeddingService, embedding_model: 'google/gemini-embedding-001', get_embedding: query_vector)
      allow(Captain::Llm::EmbeddingService).to receive(:new).with(account_id: account.id).and_return(embedding_service)

      results = described_class.search('Same?', account_id: account.id, assistant_id: assistant.id)

      expect(results.map(&:id)).to eq([same.id])
    end
  end

  describe '.lexical_search' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    it 'ranks an exact question ahead of newer partial matches' do
      exact = create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: ' Что такое ADAMANT CLUB?',
        answer: 'Закрытый бизнес-клуб.',
        created_at: 1.day.ago
      )
      create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: 'Кто основатель клуба?',
        answer: 'Основатель ADAMANT CLUB.',
        created_at: Time.current
      )

      results = described_class.lexical_search(
        'Что такое ADAMANT CLUB?',
        account_id: account.id,
        assistant_id: assistant.id
      )

      expect(results.first).to eq(exact)
    end

    it 'ranks more matching terms ahead of freshness' do
      relevant = create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: 'ADAMANT CLUB membership',
        answer: 'All membership details.',
        created_at: 1.day.ago
      )
      create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: 'ADAMANT news',
        answer: 'Latest update.',
        created_at: Time.current
      )

      results = described_class.lexical_search(
        'ADAMANT CLUB membership pricing',
        account_id: account.id,
        assistant_id: assistant.id
      )

      expect(results.first).to eq(relevant)
    end

    it 'prefers a focused FAQ question over a repeated generic brand match' do
      focused = create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: 'слоган',
        answer: 'акуна матата',
        created_at: 1.day.ago
      )
      create(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        question: 'Какие задачи может автоматизировать OneLink для бизнеса?',
        answer: 'OneLink помогает автоматизировать продажи и общение с клиентами.',
        created_at: Time.current
      )

      results = described_class.lexical_search(
        'слоган OneLink',
        account_id: account.id,
        assistant_id: assistant.id
      )

      expect(results.first).to eq(focused)
    end
  end

  describe 'edited tracking' do
    it 'does not mark a new response as edited' do
      response = create(:captain_assistant_response)

      expect(response.edited).to be false
    end

    it 'marks the response as edited when the question changes' do
      response = create(:captain_assistant_response)

      response.update!(question: 'Updated question?')

      expect(response.reload.edited).to be true
    end

    it 'marks the response as edited when the answer changes' do
      response = create(:captain_assistant_response)

      response.update!(answer: 'Updated answer')

      expect(response.reload.edited).to be true
    end
  end

  describe 'knowledge graph callbacks' do
    let(:account) { create(:account) }
    let(:extractor) { Captain::Knowledge::Graph::FaqExtractorService }
    let(:upserter) { Captain::Knowledge::Graph::UpsertService.new(account: account) }
    let(:faq) do
      build(
        :captain_assistant_response,
        account: account,
        assistant: nil,
        status: :approved,
        question: 'Кто проводит ФГДС?',
        answer: 'ФГДС проводит Иванов Иван Иванович. Стоимость 12 000 ₸. Также проводим ЭЭГ.'
      )
    end
    let(:catalog_node) do
      service = create(:scheduling_service, account: account, name: 'ФГДС (гастроскопия)', base_price: 18_000)
      upserter.upsert_node(
        node_type: :service, canonical_name: service.name, source_key: "scheduling_service:#{service.id}",
        source_type: 'Scheduling::Service', source_id: service.id, attributes: { primary_price_kzt: 18_000 }
      )
    end

    [nil, '', 'false', '0', 'off'].each do |flag|
      it "skips extraction on create and update when the flag is #{flag.inspect}" do
        original_nodes = [catalog_node.attributes]
        expect(extractor).not_to receive(:sync_response!)

        with_modified_env('CAPTAIN_FAQ_GRAPH_EXTRACTOR_ENABLED' => flag) do
          faq.save!
          expect(account.captain_knowledge_nodes.map(&:attributes)).to eq(original_nodes)

          faq.update!(answer: 'ФГДС стоит 15 000 ₸. Также проводим ЭЭГ.')
          expect(account.captain_knowledge_nodes.reload.map(&:attributes)).to eq(original_nodes)
        end
      end
    end

    it 'extracts after create and update commits when explicitly enabled' do
      allow(extractor).to receive(:sync_response!)

      with_modified_env('CAPTAIN_FAQ_GRAPH_EXTRACTOR_ENABLED' => 'true') do
        faq.save!
        expect(extractor).to have_received(:sync_response!).with(faq).once

        faq.update!(answer: 'ФГДС стоит 15 000 ₸.')
        expect(extractor).to have_received(:sync_response!).with(faq).twice
      end
    end

    context 'with legacy FAQ evidence and extraction off' do
      let(:graph_query) { Captain::Knowledge::Graph::SubgraphQueryService.new(account: account) }
      let(:manual_node) do
        account.captain_knowledge_nodes.create!(
          node_type: 'location', canonical_name: 'Кабинет регистрации', normalized_key: 'регистрация',
          attributes_data: { notes: 'Ручная запись' }, metadata: { source_observations: [], evidence_response_ids: [] }
        )
      end
      let(:manual_edge) do
        account.captain_knowledge_edges.create!(
          source_node: manual_node, target_node: catalog_node, relation_type: 'located_in', properties: { notes: 'Ручная связь' }
        )
      end

      around do |example|
        with_modified_env('CAPTAIN_FAQ_GRAPH_EXTRACTOR_ENABLED' => 'off') { example.run }
      end

      before do
        catalog_node
        faq.save!
        extractor.sync_response!(faq)
      end

      it 'withdraws the old price from graph queries when the FAQ is updated and preserves manual data' do
        query = 'Сколько стоит ФГДС (гастроскопия)?'
        stale_price = hash_including(attributes: hash_including('primary_price_kzt' => 12_000))
        expect(graph_query.call(query: query)[:verified_facts]).to include(stale_price)
        manual_edge.update!(target_node: account.captain_knowledge_nodes.find_by!(node_type: 'specialist'))

        expect do
          faq.update!(answer: 'ФГДС стоит 15 000 ₸.')
        end.not_to(change { [manual_node.reload.attributes, manual_edge.reload.attributes] })

        result = graph_query.call(query: query)
        expect(result[:verified_facts]).to include(hash_including(attributes: hash_including('primary_price_kzt' => 18_000)))
        expect(result[:verified_facts]).not_to include(stale_price)
        expect(result[:connected_nodes]).not_to include(stale_price)
        expect(result[:evidence_response_ids]).not_to include(faq.id)
      end

      it 'withdraws evidence by source key or by stored response ID when approval is revoked' do
        upserter.upsert_node(node_type: :policy, canonical_name: 'Правило FAQ', source_key: "faq:#{faq.id}")
        account.captain_knowledge_nodes.create!(
          node_type: 'policy', canonical_name: 'Старое правило FAQ', normalized_key: 'старое правило',
          metadata: { evidence_response_ids: [faq.id.to_s] }
        )
        account.captain_knowledge_nodes.create!(
          node_type: 'policy', canonical_name: 'Правило из старого индекса', normalized_key: 'правило из индекса',
          evidence_response_ids: [faq.id]
        )

        faq.update!(status: :pending)

        expect(account.captain_knowledge_nodes).to contain_exactly(catalog_node)
        expect(catalog_node.reload.evidence_response_ids).to be_empty
        expect(catalog_node.metadata['source_observations'].pluck('source_key')).to eq(["scheduling_service:#{catalog_node.source_id}"])
        expect(account.captain_knowledge_edges).to be_empty
      end

      it 'withdraws only the deleted FAQ node and edge evidence' do
        specialist = account.captain_knowledge_nodes.find_by!(node_type: 'specialist')
        edge = specialist.outgoing_edges.find_by!(target_node: catalog_node, relation_type: 'performs_service')

        expect(catalog_node.reload.evidence_response_ids).to eq([faq.id])
        expect(edge.evidence_response_ids).to eq([faq.id])

        expect { faq.destroy! }.not_to(change { [manual_node.reload.attributes, manual_edge.reload.attributes] })

        expect(catalog_node.reload.evidence_response_ids).to be_empty
        expect(catalog_node.attributes_data['primary_price_kzt']).to eq(18_000)
        expect(Captain::KnowledgeNode.exists?(specialist.id)).to be false
        expect(Captain::KnowledgeEdge.exists?(edge.id)).to be false
      end
    end
  end

  describe 'workspace ownership' do
    let(:account) { create(:account) }

    it 'allows general workspace entries without an assistant' do
      response = build(:captain_assistant_response, account: account, assistant: nil, visibility: :general)

      expect(response).to be_valid
    end

    it 'allows workspace-personal entries without an assistant' do
      response = build(:captain_assistant_response, account: account, assistant: nil, visibility: :personal)

      expect(response).to be_valid
    end

    it 'inherits account ownership from the attached document when assistant is blank' do
      document = create(:captain_document, account: account, assistant: nil, visibility: :general)
      response = build(:captain_assistant_response, account: nil, assistant: nil, documentable: document)

      expect(response).to be_valid
      expect(response.account).to eq(account)
    end

    it 'returns general entries plus personal entries for the selected assistant' do
      general_response = create(:captain_assistant_response, account: account, assistant: nil, visibility: :general)
      workspace_personal_response = create(:captain_assistant_response, account: account, assistant: nil, visibility: :personal)
      personal_response = create(
        :captain_assistant_response,
        account: account,
        assistant: create(:captain_assistant, account: account),
        visibility: :personal
      )
      other_personal_response = create(
        :captain_assistant_response,
        account: account,
        assistant: create(:captain_assistant, account: account),
        visibility: :personal
      )

      expect(described_class.visible_to_assistant(personal_response.assistant_id)).to include(
        general_response,
        workspace_personal_response,
        personal_response
      )
      expect(described_class.visible_to_assistant(personal_response.assistant_id)).not_to include(other_personal_response)
    end

    it 'returns workspace-owned entries without an assistant filter' do
      general_response = create(:captain_assistant_response, account: account, assistant: nil, visibility: :general)
      workspace_personal_response = create(:captain_assistant_response, account: account, assistant: nil, visibility: :personal)
      assistant_personal_response = create(
        :captain_assistant_response,
        account: account,
        assistant: create(:captain_assistant, account: account),
        visibility: :personal
      )

      expect(described_class.visible_to_assistant(nil)).to include(general_response, workspace_personal_response)
      expect(described_class.visible_to_assistant(nil)).not_to include(assistant_personal_response)
    end
  end
end
