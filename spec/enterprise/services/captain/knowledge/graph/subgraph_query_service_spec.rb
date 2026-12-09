# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Knowledge::Graph::SubgraphQueryService do
  let(:account) { create(:account) }
  let(:user) { create(:user, :administrator, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:tool) { Captain::Tools::FaqLookupTool.new(assistant) }
  let(:service) { Captain::Tools::Account::FaqLookupService.new(assistant, user: user) }

  before do
    allow(Captain::Llm::UpdateEmbeddingJob).to receive(:perform_later)
    translation = instance_double(Captain::Llm::TranslateQueryService)
    allow(Captain::Llm::TranslateQueryService).to receive(:new).with(account: account).and_return(translation)
    allow(translation).to receive(:translate) { |query, **| query }
  end

  describe 'Layer 1 & 2: FaqExtractorService + SubgraphQueryService + FaqLookupTool/FaqLookupService' do
    let(:surgeon_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Кто принимает хирургом и проктологом, сколько стоит приём и как записаться?',
        answer: 'RU: Приём взрослых пациентов (от 18 лет) в каб. №217 ведёт хирург и проктолог ' \
                'Кудлай Сергей Павлович (стаж более 11 лет, ежедневно с 09:00 до 15:00). ' \
                'Первичный приём — 10 000 ₸, повторный — 8 000 ₸.',
        status: :approved
      )
    end

    let(:uzi_price_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Кто проводит УЗИ и сколько стоит УЗИ брюшной полости?',
        answer: 'RU: Приём в кабинете УЗИ (каб. №105) ведут врачи Ежбанов Бахыт и Таипова Мехрибан Янаровна. ' \
                'Комплексное УЗИ брюшной полости — 7 000 ₸.',
        status: :approved
      )
    end

    let(:uzi_prep_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Как подготовиться к УЗИ брюшной полости?',
        answer: 'RU: УЗИ органов брюшной полости проводится строго натощак — 6–8 часов без еды и воды перед исследованием.',
        status: :approved
      )
    end

    let(:eeg_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Есть ли у вас ЭЭГ (электроэнцефалография)?',
        answer: 'RU: ЭЭГ (электроэнцефалография) в клинике не проводится.',
        status: :approved
      )
    end

    before do
      [surgeon_faq, uzi_price_faq, uzi_prep_faq, eeg_faq].each do |faq|
        Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)
      end
    end

    it 'extracts specialist, specialty, location, age policy, and prices into graph nodes and edges' do
      specialist = account.captain_knowledge_nodes.find_by(node_type: 'specialist', canonical_name: 'Кудлай Сергей Павлович')
      expect(specialist).to be_present
      expect(specialist.attributes_data).to include(
        'available' => true,
        'primary_price_kzt' => 10_000,
        'repeat_price_kzt' => 8_000,
        'cabinet' => 'каб. №217',
        'experience_years' => 11,
        'age_policy' => hash_including('min_age_years' => 18, 'accepts_children' => false)
      )

      related_names = specialist.outgoing_edges.includes(:target_node).map { |e| [e.relation_type, e.target_node.canonical_name] }
      expect(related_names).to include(
        %w[has_specialty хирург],
        %w[has_specialty проктолог],
        ['located_in', 'каб. №217']
      )

      eeg_node = account.captain_knowledge_nodes.find_by(node_type: 'service', canonical_name: 'ЭЭГ (электроэнцефалография)')
      expect(eeg_node).to be_present
      expect(eeg_node.attributes_data['available']).to be(false)
    end

    it 'rescues a query by doctor surname in the answer when vector score is moderate (< 0.70)' do
      scored = Captain::AssistantResponse.select('captain_assistant_responses.*, 0.48 AS neighbor_distance').where(id: surgeon_faq.id)
      allow(Captain::AssistantResponse).to receive(:search).and_return(scored)

      # The full lookup payload with the knowledge graph; the model reads only the compact answer of #perform (question, answer, score).
      payload = tool.send(:lookup_payload, query: 'Сколько стоит приём у Кудлая и принимает ли он детей?')

      expect(payload).to include(
        'result' => 'found',
        'lookup_strategy' => 'graph_faq',
        'total_count' => 1
      )
      expect(payload['matches'].first).to include(
        'id' => surgeon_faq.id,
        'graph_corroboration_passed' => true,
        'relevance_selection' => 'knowledge_graph'
      )
      fact = payload.dig('knowledge_graph', 'verified_facts').find { |f| f['canonical_name'] == 'Кудлай Сергей Павлович' }
      expect(fact['attributes']).to include(
        'primary_price_kzt' => 10_000,
        'repeat_price_kzt' => 8_000,
        'age_policy' => hash_including('accepts_children' => false, 'min_age_years' => 18)
      )
    end

    it 'unifies multi-hop facts (price + preparation) across separate FAQs onto a single Service node' do
      scored = Captain::AssistantResponse.select('captain_assistant_responses.*, 0.15 AS neighbor_distance').where(id: uzi_price_faq.id)
      allow(Captain::AssistantResponse).to receive(:search).and_return(scored)

      payload = JSON.parse(service.execute(query: 'Сколько стоит УЗИ брюшной полости и какая нужна подготовка?'))

      expect(payload['result']).to eq('found')
      expect(payload['matches'].pluck('id')).to include(uzi_price_faq.id, uzi_prep_faq.id)

      uzi_fact = payload.dig('knowledge_graph', 'verified_facts').find { |f| f['canonical_name'] == 'УЗИ брюшной полости' }
      expect(uzi_fact['attributes']).to include(
        'primary_price_kzt' => 7_000,
        'preparation' => include('строго натощак — 6–8 часов без еды и воды')
      )
    end

    it 'cleans up graph evidence when an FAQ is deleted' do
      expect do
        eeg_faq.destroy!
      end.to change {
        account.captain_knowledge_nodes.where(canonical_name: 'ЭЭГ (электроэнцефалография)').count
      }.from(1).to(0)
    end
  end

  describe 'Layer 2 & 3: CatalogSyncService + ConflictDetectorService' do
    let!(:crm_service) do
      create(:scheduling_service, account: account, name: 'ФГДС (гастроскопия)', base_price: 18_000, duration_min: 30, active: true)
    end
    let!(:crm_resource) do
      create(:scheduling_resource, account: account, name: 'Рәтбай Айдын', specialty: 'эндоскопист', active: true)
    end

    before do
      create(:scheduling_service_price, account: account, service: crm_service, resource: crm_resource, price: 18_000)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
    end

    it 'syncs live CRM services and specialists and detects price conflicts when an FAQ contradicts the catalog' do
      fgds_node = account.captain_knowledge_nodes.find_by(node_type: 'service', canonical_name: 'ФГДС (гастроскопия)')
      expect(fgds_node).to be_present
      expect(fgds_node.attributes_data['primary_price_kzt']).to eq(18_000)
      expect(fgds_node.conflicts).to be_empty

      faq = create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Сколько стоит ФГДС?',
        answer: 'RU: Да, стоимость ФГДС составляет 15 000 ₸.',
        status: :approved
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      fgds_node.reload
      expect(fgds_node.conflicts).not_to be_empty
      price_conflict = fgds_node.conflicts.find { |c| c['fact'] == 'primary_price_kzt' }
      expect(price_conflict['values']).to contain_exactly(18_000, 15_000)

      report = Captain::Knowledge::Graph::ConflictDetectorService.scan_account(account)
      expect(report).to include(
        hash_including(
          node_id: fgds_node.id,
          canonical_name: 'ФГДС (гастроскопия)'
        )
      )
    end

    it 'ignores stale zero catalog prices on reads and removes them from nodes and edges on sync' do
      node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Service', source_id: crm_service.id)
      edge = Captain::KnowledgeEdge.find_by!(target_node: node, relation_type: 'performs_service')
      node.update!(attributes_data: node.attributes_data.merge('primary_price_kzt' => '0'),
                   metadata: node.metadata.merge('conflicts' => [{ 'fact' => 'primary_price_kzt', 'values' => [0, 2500] }]))
      edge.update!(properties: edge.properties.merge('price_kzt' => 0))
      payload = described_class.new(account: account, assistant: assistant).call(query: 'ФГДС гастроскопия')
      fact = payload[:verified_facts].find { |row| row[:entity_type] == 'service' }

      expect(fact[:attributes]).not_to have_key('primary_price_kzt')
      expect(fact[:relations]).not_to include(hash_including(properties: hash_including('price_kzt' => 0)))
      expect(payload[:conflicts]).to be_empty

      crm_service.update!(base_price: 0)
      crm_service.prices.update!(price: 0)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      expect(node.reload.attributes_data).not_to have_key('primary_price_kzt')
      expect(edge.reload.public_properties).not_to have_key('price_kzt')
    end

    it 'updates specialist node in place when public_display_name is set without leaving old stems' do
      resource = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      initial_node = account.captain_knowledge_nodes.find_by(source_type: 'Scheduling::Resource', source_id: resource.id)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Валиева Айдана')[:matched]).to be(true)

      resource.update!(custom_attributes: resource.custom_attributes.to_h.merge('public_display_name' => 'Эльмира'))
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      expect(account.captain_knowledge_nodes.where(source_type: 'Scheduling::Resource', source_id: resource.id).count).to eq(1)
      expect(initial_node.reload).to have_attributes(canonical_name: 'Эльмира', aliases: ['Эльмира'])
      expect(initial_node.search_stems.join(' ')).not_to include('валиев', 'айдан')
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Валиева Айдана')[:matched]).to be(false)
      elmira_hit = described_class.new(account: account, assistant: assistant).call(query: 'Эльмира')
      expect(elmira_hit[:matched_nodes].pluck(:canonical_name)).to include('Эльмира')
    end

    it 'keeps distinct specialist nodes when two resources share the same public_display_name' do
      first = create(:scheduling_resource, account: account, name: 'Валиева Айдана', custom_attributes: { 'public_display_name' => 'Эльмира' })
      second = create(:scheduling_resource, account: account, name: 'Сейтказина Гульнара', custom_attributes: { 'public_display_name' => 'Эльмира' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      first_node = account.captain_knowledge_nodes.find_by(source_type: 'Scheduling::Resource', source_id: first.id)
      second_node = account.captain_knowledge_nodes.find_by(source_type: 'Scheduling::Resource', source_id: second.id)
      expect(first_node).to have_attributes(canonical_name: 'Эльмира')
      expect(second_node).to have_attributes(canonical_name: 'Эльмира')
      expect(second_node.id).not_to eq(first_node.id)
    end

    it 'removes old internal specialist name from canonical_name, aliases, search_stems, and queries even when FAQ observations exist' do
      resource = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто проводит профгигиену?',
        answer: 'RU: Профгигиену проводит Валиева Айдана — стаж 7 лет, первичный приём — 12 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: resource.id)
      expect(node.evidence_response_ids).to include(faq.id)

      resource.update!(custom_attributes: resource.custom_attributes.to_h.merge('public_display_name' => 'Эльмира'))
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      node.reload
      expect(node).to have_attributes(canonical_name: 'Эльмира', aliases: ['Эльмира'])
      expect(node.search_stems.join(' ')).not_to include('валиев', 'айдан')
      expect(node.evidence_response_ids).to include(faq.id)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Валиева Айдана')[:matched]).to be(false)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Эльмира')[:matched]).to be(true)
    end

    it 'recovers cleanly from ActiveRecord::RecordNotUnique on concurrent upserts of identical public_display_name' do
      first = create(:scheduling_resource, account: account, name: 'Валиева Айдана', custom_attributes: { 'public_display_name' => 'Эльмира' })
      second = create(:scheduling_resource, account: account, name: 'Сейтказина Гульнара', custom_attributes: { 'public_display_name' => 'Эльмира' })
      winner_upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)
      contender_upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)

      injected_race = false
      allow(contender_upserter).to receive(:catalog_normalized_key).and_wrap_original do |method, *args, **kwargs|
        chosen_key = method.call(*args, **kwargs)
        unless injected_race
          injected_race = true
          winner_upserter.upsert_node(
            node_type: :specialist, canonical_name: 'Эльмира', aliases: ['Эльмира'], replace_identity: true,
            attributes: { available: true, scheduling_resource_id: first.id },
            source_key: "scheduling_resource:#{first.id}", source_type: 'Scheduling::Resource', source_id: first.id
          )
        end
        chosen_key
      end

      second_node = contender_upserter.upsert_node(
        node_type: :specialist, canonical_name: 'Эльмира', aliases: ['Эльмира'], replace_identity: true,
        attributes: { available: true, scheduling_resource_id: second.id },
        source_key: "scheduling_resource:#{second.id}", source_type: 'Scheduling::Resource', source_id: second.id
      )

      first_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: first.id)
      expect(first_node.normalized_key).to eq('эльмира')
      expect(second_node.reload.normalized_key).to eq("эльмира#scheduling_resource:#{second.id}")
    end

    it 'prunes or marks specialty unavailable when the last specialist of that specialty is deactivated' do
      neuro = create(:scheduling_resource, account: account, name: 'Оспанов Марат', specialty: 'невролог', active: true)
      cardio = create(:scheduling_resource, account: account, name: 'Ахметова Динара', specialty: 'кардиолог', active: true)
      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Есть ли кардиолог?', answer: 'RU: У нас ведёт приём опытный кардиолог, первичный приём — 14 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      neuro_initial = account.captain_knowledge_nodes.find_by(node_type: 'specialty', canonical_name: 'невролог')
      cardio_initial = account.captain_knowledge_nodes.find_by(node_type: 'specialty', canonical_name: 'кардиолог')
      expect(neuro_initial&.attributes_data).to include('available' => true)
      expect(cardio_initial&.attributes_data).to include('available' => true)

      neuro.update!(active: false)
      cardio.update!(active: false)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      expect(account.captain_knowledge_nodes.find_by(node_type: 'specialty', canonical_name: 'невролог')).to be_nil
      cardio_node = account.captain_knowledge_nodes.find_by!(node_type: 'specialty', canonical_name: 'кардиолог')
      expect(cardio_node.attributes_data['available']).to be(false)
    end

    it 'P1-3: attaches subsequent FAQ extraction mentioning internal name to public_display_name catalog node without leaking stems' do
      resource = create(
        :scheduling_resource,
        account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true,
        custom_attributes: { 'public_display_name' => 'Эльмира' }
      )
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто делает чистку зубов?',
        answer: 'RU: Чистку зубов проводит гигиенист Валиева Айдана — стаж 8 лет, стоимость 15 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist').where.not(source_id: crm_resource.id)
      expect(specialists.count).to eq(1)
      node = specialists.sole
      expect(node).to have_attributes(canonical_name: 'Эльмира', aliases: ['Эльмира'], source_type: 'Scheduling::Resource', source_id: resource.id)
      expect(node.search_stems.join(' ')).not_to include('валиев', 'айдан')
      expect(node.evidence_response_ids).to include(faq.id)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Валиева Айдана')[:matched]).to be(false)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Эльмира')[:matched]).to be(true)
    end

    it 'P2-5: locks an existing unowned FAQ node before claiming so a concurrent resource gets a disambiguated key' do
      faq_upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)
      faq_upserter.upsert_node(
        node_type: :specialist, canonical_name: 'Эльмира', aliases: ['Эльмира'],
        source_key: 'faq:999', response_id: 999
      )
      first = create(:scheduling_resource, account: account, name: 'Валиева Айдана', custom_attributes: { 'public_display_name' => 'Эльмира' })
      second = create(:scheduling_resource, account: account, name: 'Сейтказина Гульнара', custom_attributes: { 'public_display_name' => 'Эльмира' })
      winner_upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)
      contender_upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)

      injected = false
      allow(contender_upserter).to receive(:adoptable_unowned_node).and_wrap_original do |method, *args|
        candidate = method.call(*args)
        unless injected
          injected = true
          winner_upserter.upsert_node(
            node_type: :specialist, canonical_name: 'Эльмира', aliases: ['Эльмира'], replace_identity: true,
            attributes: { available: true, scheduling_resource_id: first.id },
            source_key: "scheduling_resource:#{first.id}", source_type: 'Scheduling::Resource', source_id: first.id
          )
        end
        candidate
      end

      second_node = contender_upserter.upsert_node(
        node_type: :specialist, canonical_name: 'Эльмира', aliases: ['Эльмира'], replace_identity: true,
        attributes: { available: true, scheduling_resource_id: second.id },
        source_key: "scheduling_resource:#{second.id}", source_type: 'Scheduling::Resource', source_id: second.id
      )

      first_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: first.id)
      expect(first_node).to have_attributes(normalized_key: 'эльмира', source_id: first.id)
      expect(first_node.attributes_data['scheduling_resource_id']).to eq(first.id)
      expect(second_node.reload).to have_attributes(normalized_key: "эльмира#scheduling_resource:#{second.id}", source_id: second.id)
    end

    it 'P2-8: preserves available=false on deactivated FAQ-backed specialty across subsequent FAQ extractions until reactivated' do
      cardio = create(:scheduling_resource, account: account, name: 'Ахметова Динара', specialty: 'кардиолог', active: true)
      cardio_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Принимает ли кардиолог?', answer: 'RU: Кардиолог ведёт приём по будням, стоимость 14 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(cardio_faq)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      cardio.update!(active: false)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      cardio_node = account.captain_knowledge_nodes.find_by!(node_type: 'specialty', canonical_name: 'кардиолог')
      expect(cardio_node.attributes_data['available']).to be(false)

      unrelated_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Есть ли парковка у клиники?', answer: 'RU: Бесплатная парковка находится со стороны двора.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(unrelated_faq)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(cardio_faq)
      expect(cardio_node.reload.attributes_data['available']).to be(false)

      cardio.update!(active: true)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      expect(cardio_node.reload.attributes_data['available']).to be(true)
    end

    it 'P1-3 Case A (R4): preserves public_display_name without leaking internal name when FAQ is re-indexed after deactivation' do
      resource = create(
        :scheduling_resource,
        account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true,
        custom_attributes: { 'public_display_name' => 'Эльмира' }
      )
      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто проводит профгигиену?',
        answer: 'RU: Профгигиену проводит гигиенист Валиева Айдана, стоимость 15 000 ₸.'
      )
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      resource.update!(active: false)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist')
                           .where('source_id IS NULL OR source_id != ?', crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to eq(['Эльмира'])
      expect(specialists.sole.aliases).to eq(['Эльмира'])
      expect(specialists.sole.search_stems.join(' ')).not_to include('валиев', 'айдан')
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Валиева Айдана')[:matched]).to be(false)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Эльмира')[:matched]).to be(true)
    end

    it 'P1-3 Case B (R4): resolves exact full name with patronymic to public_display_name when two active specialists share surname+first name' do
      petrovich = create(
        :scheduling_resource,
        account: account, name: 'Иванов Иван Петрович', specialty: 'хирург', active: true,
        custom_attributes: { 'public_display_name' => 'Иван П.' }
      )
      sergeevich = create(
        :scheduling_resource,
        account: account, name: 'Иванов Иван Сергеевич', specialty: 'уролог', active: true,
        custom_attributes: { 'public_display_name' => 'Иван С.' }
      )
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто оперирует грыжи?',
        answer: 'RU: Операции проводит хирург Иванов Иван Петрович, первичный приём 18 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist').where.not(source_id: crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Иван П.', 'Иван С.')
      petrovich_node = specialists.find_by!(source_id: petrovich.id)
      sergeevich_node = specialists.find_by!(source_id: sergeevich.id)
      expect(petrovich_node.evidence_response_ids).to include(faq.id)
      expect(sergeevich_node.evidence_response_ids).not_to include(faq.id)
      expect(specialists.flat_map(&:search_stems).join(' ')).not_to include('иванов', 'петрович', 'сергеевич')
    end

    it 'P1 (R5): skips ambiguous partial specialist match without leaking internal name while keeping unknown specialists' do
      create(
        :scheduling_resource,
        account: account, name: 'Иванов Иван Петрович', specialty: 'хирург', active: true,
        custom_attributes: { 'public_display_name' => 'Алексей' }
      )
      create(
        :scheduling_resource,
        account: account, name: 'Иванов Иван Сергеевич', specialty: 'уролог', active: true,
        custom_attributes: { 'public_display_name' => 'Дмитрий' }
      )
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      expect(Captain::Knowledge::Graph::CatalogSyncService.resolve_specialist_identity(account, %w[Иванов Иван])).to eq(:ambiguous)
      expect(Captain::Knowledge::Graph::CatalogSyncService.match_specialist_resource(account.scheduling_resources.to_a, 'Сидоров Пётр'))
        .to eq(:not_found)

      ambiguous_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто ведёт приём по субботам?',
        answer: 'RU: По субботам принимают врач Иванов Иван и невролог Сидоров Пётр в каб. №204.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(ambiguous_faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist')
                           .where('source_id IS NULL OR source_id != ?', crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Алексей', 'Дмитрий', 'Сидоров Пётр')
      expect(specialists.flat_map(&:aliases)).not_to include('Иванов', 'Иванов Иван')
      expect(specialists.flat_map(&:search_stems).join(' ')).not_to include('иванов', 'иван')
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Иванов Иван')[:matched]).to be(false)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Сидоров Пётр')[:matched]).to be(true)
    end

    it 'P2-2 (R5): removes stale catalog price_kzt from dual-backed edge and verified facts when catalog source is removed' do
      echo_service = create(:scheduling_service, account: account, name: 'УЗИ сердца (ЭхоКГ)', base_price: 20_000, duration_min: 30, active: true)
      specialist_res = create(:scheduling_resource, account: account, name: 'Касымова Алия Сериковна', specialty: 'кардиолог', active: true)
      price_row = create(:scheduling_service_price, account: account, resource: specialist_res, service: echo_service, price: 25_000)
      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Кто проводит ЭхоКГ?',
        answer: 'RU: УЗИ сердца (ЭхоКГ) проводит кардиолог Касымова Алия Сериковна по предварительной записи.'
      )

      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      spec_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: specialist_res.id)
      svc_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Service', source_id: echo_service.id)
      edge = account.captain_knowledge_edges.find_by!(source_node_id: spec_node.id, target_node_id: svc_node.id, relation_type: 'performs_service')
      expect(edge.public_properties).to eq('price_kzt' => 25_000)
      expect(edge.evidence_response_ids).to eq([faq.id])

      price_row.destroy!
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      expect(edge.reload).to have_attributes(
        catalog_backed?: false, evidence_response_ids: [faq.id], public_properties: {}, attributes_data: {}
      )
      expect(edge.properties.to_json).not_to include('price_kzt', '25000')

      subgraph = described_class.new(account: account, assistant: assistant).call(query: 'Касымова ЭхоКГ')
      rel = subgraph[:verified_facts].find { |f| f[:canonical_name] == 'Касымова Алия Сериковна' }[:relations]
                                     .find { |r| r[:relation] == 'performs_service' && r[:entity_name] == 'УЗИ сердца (ЭхоКГ)' }
      expect([subgraph[:matched], rel.present?, rel&.key?(:properties)]).to eq([true, true, false])
      expect(subgraph[:verified_facts].to_json).not_to include('25000', '"price_kzt"')
    end

    it 'P2-3 (R5): preserves both FAQ sources on concurrent/interleaved edge upserts and subsequent catalog removal' do
      echo_service = create(:scheduling_service, account: account, name: 'ЭКГ', base_price: 5000, duration_min: 15, active: true)
      specialist_res = create(:scheduling_resource, account: account, name: 'Омаров Тимур Болатович', specialty: 'кардиолог', active: true)
      price_row = create(:scheduling_service_price, account: account, resource: specialist_res, service: echo_service, price: 6000)
      faq_one = create(:captain_assistant_response, account: account, assistant: assistant, status: :pending,
                                                    question: 'ЭКГ 1?', answer: 'RU: ЭКГ делает Омаров Тимур Болатович.')
      faq_two = create(:captain_assistant_response, account: account, assistant: assistant, status: :pending,
                                                    question: 'ЭКГ 2?', answer: 'RU: Запись на ЭКГ к врачу Омаров Тимур Болатович.')
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      spec_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: specialist_res.id)
      svc_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Service', source_id: echo_service.id)
      stale_edge = account.captain_knowledge_edges.find_by!(
        source_node_id: spec_node.id, target_node_id: svc_node.id, relation_type: 'performs_service'
      )

      upserter_one = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)
      upserter_two = Captain::Knowledge::Graph::UpsertService.new(account: account, visibility: :general)

      # Stale pre-loaded edge instance passed to catalog pruning must reload under lock and keep concurrently added FAQ:
      stale_without_faqs = Captain::KnowledgeEdge.instantiate(stale_edge.attributes.merge('properties' => { '_catalog_backed' => true }))
      upserter_one.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: faq_one.id)
      price_row.destroy!
      upserter_two.send(:strip_catalog_backing_from_edge!, stale_without_faqs)
      expect(stale_edge.reload.catalog_backed?).to be(false)
      expect(stale_edge.evidence_response_ids).to eq([faq_one.id])

      # Interleaved read-modify-write via find_or_initialize_by preserves both FAQs on existing edge:
      injected = false
      allow(Captain::KnowledgeEdge).to receive(:find_or_initialize_by).and_wrap_original do |method, *args|
        candidate = method.call(*args)
        unless injected
          injected = true
          upserter_two.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: faq_two.id)
        end
        candidate
      end
      merged_edge = upserter_one.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: faq_one.id)
      expect(merged_edge.reload.evidence_response_ids).to contain_exactly(faq_one.id, faq_two.id)
    end

    it 'P1-1a (R6): detects ambiguous declined Russian case forms (masc + fem) without spawning a 3rd specialist node' do
      create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'хирург', active: true,
                                   custom_attributes: { 'public_display_name' => 'Алексей' })
      create(:scheduling_resource, account: account, name: 'Иванов Иван Сергеевич', specialty: 'уролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Дмитрий' })
      create(:scheduling_resource, account: account, name: 'Смирнова Анна Петровна', specialty: 'терапевт', active: true,
                                   custom_attributes: { 'public_display_name' => 'Марина' })
      create(:scheduling_resource, account: account, name: 'Смирнова Анна Сергеевна', specialty: 'педиатр', active: true,
                                   custom_attributes: { 'public_display_name' => 'Ольга' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      [%w[Иванову Ивану], %w[Иванова Ивана], %w[Ивановым Иваном], %w[Иванове Иване], %w[Ивану Иванову],
       %w[Смирновой Анне], %w[Смирновой Анны], %w[Смирнову Анну], %w[Смирновой Анной]].each do |declined_parts|
        expect(Captain::Knowledge::Graph::CatalogSyncService.resolve_specialist_identity(account, declined_parts)).to eq(:ambiguous)
      end

      declined_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Как записаться к врачу?',
        answer: 'RU: Запись к Иванову Ивану открыта, также у Иванова Ивана и с Ивановым Иваном, к Смирновой Анне и у Сидорова Петра.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(declined_faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist')
                           .where('source_id IS NULL OR source_id != ?', crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Алексей', 'Дмитрий', 'Марина', 'Ольга', 'Сидорова Петра')
      expect(specialists.flat_map(&:aliases).join(' ').downcase).not_to include('иванов', 'ивану', 'смирнов', 'анне')
      expect(specialists.flat_map(&:search_stems).join(' ')).not_to include('иванов', 'иван', 'смирнов', 'анн')
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Иванову Ивану')[:matched]).to be(false)
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Смирновой Анне')[:matched]).to be(false)
    end

    it 'P1-1b (R6): resolves unambiguous declined Russian specialist mentions (2-part and 3-part) to public_display_name' do
      petrovich = create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'хирург', active: true,
                                               custom_attributes: { 'public_display_name' => 'Иван П.' })
      sergeevich = create(:scheduling_resource, account: account, name: 'Иванов Иван Сергеевич', specialty: 'уролог', active: true,
                                                custom_attributes: { 'public_display_name' => 'Иван С.' })
      valieva = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true,
                                             custom_attributes: { 'public_display_name' => 'Эльмира' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      faq_three_part = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Как записаться к хирургу?',
        answer: 'RU: Запись к Иванову Ивану Петровичу открыта в каб. №301, приём 16 000 ₸.'
      )
      faq_two_part = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'К кому запись на гигиену?',
        answer: 'RU: Запись к Валиевой Айдане и консультация у Валиевой Айданы — 12 000 ₸.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq_three_part)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq_two_part)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist').where.not(source_id: crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Иван П.', 'Иван С.', 'Эльмира')
      expect(specialists.find_by!(source_id: petrovich.id).evidence_response_ids).to include(faq_three_part.id)
      expect(specialists.find_by!(source_id: sergeevich.id).evidence_response_ids).not_to include(faq_three_part.id)
      expect(specialists.find_by!(source_id: valieva.id).evidence_response_ids).to include(faq_two_part.id)
      expect(specialists.flat_map(&:search_stems).join(' ')).not_to include('иванов', 'петрович', 'валиев', 'айдан')
    end

    it 'P1-2 (R6): sanitizes internal specialist names in extracted service attributes and guards SubgraphQueryService serialization' do
      create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'уролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Алексей' })
      create(:scheduling_resource, account: account, name: 'Иванов Иван Сергеевич', specialty: 'хирург', active: true,
                                   custom_attributes: { 'public_display_name' => 'Дмитрий' })
      create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'врач УЗИ', active: true,
                                   custom_attributes: { 'public_display_name' => 'Эльмира' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      ambiguous_prep_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Как подготовиться к УЗИ почек и МРТ головы?',
        answer: 'RU: УЗИ почек проводит Иванов Иван натощак. ' \
                'МРТ головного мозга у Иванову Ивану строго натощак; у Иванова противопоказан кардиостимулятор.'
      )
      overridden_prep_faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Подготовка к УЗИ ОБП?',
        answer: 'RU: УЗИ брюшной полости у Валиевой Айданы проводится строго натощак.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(ambiguous_prep_faq)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(overridden_prep_faq)

      kidney_node = account.captain_knowledge_nodes.find_by!(node_type: 'service', canonical_name: 'УЗИ почек')
      abdomen_node = account.captain_knowledge_nodes.find_by!(node_type: 'service', canonical_name: 'УЗИ брюшной полости')
      expect(kidney_node.attributes_data['preparation']).to include('натощак')
      expect(abdomen_node.attributes_data['preparation']).to include('Эльмира', 'натощак')
      all_attrs_json = account.captain_knowledge_nodes.pluck(:attributes_data).to_json.downcase
      expect(all_attrs_json).not_to include('иванов', 'иван', 'валиев', 'айдан')

      extracted_subgraph = described_class.new(account: account, assistant: assistant).call(query: 'УЗИ почек натощак')
      expect(extracted_subgraph[:matched]).to be(true)
      expect(extracted_subgraph.except(:evidence_responses).to_json.downcase).not_to include('иванов', 'иван')

      # Defense-in-depth: pre-existing unsanitized DB attributes must still be redacted by SubgraphQueryService serialization
      kidney_node.update!(attributes_data: { 'available' => true, 'preparation' => 'УЗИ почек проводит Иванов Иван натощак у Иванову Ивану' })
      guarded_subgraph = described_class.new(account: account, assistant: assistant).call(query: 'УЗИ почек натощак')
      guarded_json = guarded_subgraph.slice(:verified_facts, :matched_nodes, :connected_nodes).to_json
      expect(guarded_json).to include('натощак')
      expect(guarded_json.downcase).not_to include('иванов', 'иван')
    end

    it 'P1-1c (R6): handles name permutations, fleeting/adjectival/hyphenated declensions, mixed 2/3-token CRM namesakes, and title prefixes' do
      petrovich = create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'хирург', active: true,
                                               custom_attributes: { 'public_display_name' => 'Алексей' })
      create(:scheduling_resource, account: account, name: 'Иванов Иван', specialty: 'уролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Дмитрий' })
      kim = create(:scheduling_resource, account: account, name: 'Ким Денис Борисович', specialty: 'кардиолог', active: true,
                                         custom_attributes: { 'public_display_name' => 'Денис Б.' })
      create(:scheduling_resource, account: account, name: 'Пак Денис Борисович', specialty: 'невролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Денис П.' })
      create(:scheduling_resource, account: account, name: 'Мамедова-Иванова Алия Сериккызы', specialty: 'терапевт', active: true,
                                   custom_attributes: { 'public_display_name' => 'Асель' })
      create(:scheduling_resource, account: account, name: 'Мамедова-Иванова Алия Болаткызы', specialty: 'педиатр', active: true,
                                   custom_attributes: { 'public_display_name' => 'Динара' })
      create(:scheduling_resource, account: account, name: 'Осадчий Павел Львович', specialty: 'проктолог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Тимур' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      [%w[Иванову Ивану], %w[Мамедовой-Ивановой Алие], %w[Денису Борисовичу]].each do |ambiguous_parts|
        expect(Captain::Knowledge::Graph::CatalogSyncService.resolve_specialist_identity(account, ambiguous_parts)).to eq(:ambiguous)
      end
      expect(Captain::Knowledge::Graph::CatalogSyncService.resolve_specialist_identity(account, %w[Осадчему Павлу]).first).to eq('Тимур')

      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved, question: 'Запись к врачам?',
        answer: 'RU: Запись к Ивану Петровичу Иванову и к Денису Борисовичу Киму открыта. ' \
                'Консультация Иванова, Профессор Иванов и Без Иванова не записываются; к Мамедовой-Ивановой Алие запись по пятницам.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist').where('source_id IS NULL OR source_id != ?', crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Алексей', 'Дмитрий', 'Денис Б.', 'Денис П.', 'Асель', 'Динара', 'Тимур')
      expect(specialists.find_by!(source_id: petrovich.id).evidence_response_ids).to include(faq.id)
      expect(specialists.find_by!(source_id: kim.id).evidence_response_ids).to include(faq.id)
    end

    it 'P1-2b (R6): scrubs sentence-initial single tokens, prefix public names, ALL-CAPS, permutations, and nested/edge/conflict payloads' do
      ivan = create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'уролог', active: true,
                                          custom_attributes: { 'public_display_name' => 'Иван' })
      create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'врач УЗИ', active: true,
                                   custom_attributes: { 'public_display_name' => 'Эльмира' })
      svc = create(:scheduling_service, account: account, name: 'УЗИ малого таза', base_price: 9000, duration_min: 20, active: true)
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      faq = create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Подготовка и боли при ушибе колена у Валиевой?',
        answer: 'RU: Айдана проводит УЗИ малого таза натощак. ' \
                'УЗИ почек проводит Иван Петрович Иванов натощак; у Иванова не пить и ИВАНОВ противопоказан.'
      )
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq)

      pelvis_node = account.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Service', source_id: svc.id)
      kidney_node = account.captain_knowledge_nodes.find_by!(node_type: 'service', canonical_name: 'УЗИ почек')
      expect(pelvis_node.attributes_data['preparation']).to eq('Эльмира проводит УЗИ малого таза натощак.')
      expect(kidney_node.attributes_data['preparation']).to include('Иван натощак')
      expect(account.captain_knowledge_nodes.pluck(:canonical_name, :aliases, :attributes_data).to_json.downcase)
        .not_to include('иванов', 'петрович', 'валиев', 'айдан')

      spec_node = account.captain_knowledge_nodes.find_by!(source_id: ivan.id)
      edge = account.captain_knowledge_edges.find_by!(source_node: spec_node, target_node: pelvis_node, relation_type: 'performs_service')
      edge.update!(properties: edge.properties.merge('note' => 'Проводит Иванов Пётр и Валиева'))
      pelvis_node.update!(
        attributes_data: { 'available' => true, 'age_policy' => { 'summary' => 'с 18 лет у Иванова' } },
        metadata: pelvis_node.metadata.merge('conflicts' => [{ 'fact' => 'note', 'values' => ['у Валиевой'] }])
      )
      payload = described_class.new(account: account, assistant: assistant).call(query: 'УЗИ малого таза')
      serialized = payload.except(:evidence_responses).to_json.downcase
      expect(edge).to be_persisted
      expect(serialized).not_to include('иванов', 'валиев', 'айдан')
    end

    it 'P1-1 (R7): resolves all Kazakh case suffixes on specialist names/surnames without spawning a 3rd specialist node' do
      erlanuly = create(:scheduling_resource, account: account, name: 'Арман Сейітов Ерланұлы', specialty: 'хирург', active: true,
                                              custom_attributes: { 'public_display_name' => 'Алексей' })
      create(:scheduling_resource, account: account, name: 'Арман Сейітов Болатұлы', specialty: 'уролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Дмитрий' })
      valieva = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'гигиенист', active: true,
                                             custom_attributes: { 'public_display_name' => 'Эльмира' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      [%w[Арман Сейітовке], %w[Арман Сейітовтің], %w[Арман Сейітовтен], %w[Арман Сейітовпен],
       %w[Арман Сейітовте], %w[Арман Сейітовті], %w[Арманға Сейітовке], %w[Сейітовқа Арманмен]].each do |declined_parts|
        expect(Captain::Knowledge::Graph::CatalogSyncService.resolve_specialist_identity(account, declined_parts)).to eq(:ambiguous)
      end

      faq_ambiguous = create(:captain_assistant_response, account: account, assistant: assistant, status: :approved,
                                                          question: 'Дәрігерге қалай жазылуға болады?',
                                                          answer: 'Арман Сейітовке жазылуға болады. Сондай-ақ Арман Сейітовтің, ' \
                                                                  'Арман Сейітовтен, Арман Сейітовпен және Арман Сейітовте қабылдау бар.')
      faq_resolved = create(:captain_assistant_response, account: account, assistant: assistant, status: :approved,
                                                         question: 'Қай маман қабылдайды?',
                                                         answer: 'Арман Ерланұлына Сейітовке және Валиеваға Айданаға жазылу ашық.')
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq_ambiguous)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(faq_resolved)

      specialists = account.captain_knowledge_nodes.where(node_type: 'specialist').where('source_id IS NULL OR source_id != ?', crm_resource.id)
      expect(specialists.pluck(:canonical_name)).to contain_exactly('Алексей', 'Дмитрий', 'Эльмира')
      expect(specialists.find_by!(source_id: erlanuly.id).evidence_response_ids).to include(faq_resolved.id)
      expect(specialists.find_by!(source_id: valieva.id).evidence_response_ids).to include(faq_resolved.id)
      expect(specialists.flat_map(&:aliases).join(' ').downcase).not_to include('сейітов', 'арман', 'валиев', 'айдан')
      expect(specialists.flat_map(&:search_stems).join(' ')).not_to include('сейітов', 'арман', 'валиев', 'айдан')
      expect(described_class.new(account: account, assistant: assistant).call(query: 'Арман Сейітовке')[:matched]).to be(false)
    end

    it 'P1-2 (R7): sanitizes lowercase, mixed-case, and Kazakh-declined internal names while preserving public names and service words' do
      create(:scheduling_resource, account: account, name: 'Иванов Иван Петрович', specialty: 'уролог', active: true,
                                   custom_attributes: { 'public_display_name' => 'Алексей' })
      create(:scheduling_resource, account: account, name: 'Иванов Иван Сергеевич', specialty: 'хирург', active: true,
                                   custom_attributes: { 'public_display_name' => 'Дмитрий' })
      create(:scheduling_resource, account: account, name: 'Арман Сейітов Ерланұлы', specialty: 'терапевт', active: true,
                                   custom_attributes: { 'public_display_name' => 'Руслан' })
      create(:scheduling_resource, account: account, name: 'Арман Сейітов Болатұлы', specialty: 'педиатр', active: true,
                                   custom_attributes: { 'public_display_name' => 'Марат' })
      create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'врач УЗИ', active: true,
                                   custom_attributes: { 'public_display_name' => 'Эльмира' })
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(account)

      ambiguous_faq = create(:captain_assistant_response, account: account, assistant: assistant, status: :approved,
                                                          question: 'УЗИ почек натощак?',
                                                          answer: 'RU: УЗИ почек проводит иванов иван натощак. ' \
                                                                  'МРТ головного мозга у иванову Ивану и сейітовке строго натощак.')
      public_faq = create(:captain_assistant_response, account: account, assistant: assistant, status: :approved,
                                                       question: 'Подготовка к УЗИ ОБП?',
                                                       answer: 'RU: УЗИ брюшной полости проводит валиева айдана натощак, ' \
                                                               'консультация терапевта и прием Эльмира ежедневно.')
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(ambiguous_faq)
      Captain::Knowledge::Graph::FaqExtractorService.sync_response!(public_faq)

      kidney_node = account.captain_knowledge_nodes.find_by!(node_type: 'service', canonical_name: 'УЗИ почек')
      abdomen_node = account.captain_knowledge_nodes.find_by!(node_type: 'service', canonical_name: 'УЗИ брюшной полости')
      expect(kidney_node.attributes_data['preparation']).to eq('УЗИ почек проводит специалист натощак.')
      expect(abdomen_node.attributes_data['preparation'])
        .to eq('УЗИ брюшной полости проводит Эльмира натощак, консультация терапевта и прием Эльмира ежедневно.')
      expect(account.captain_knowledge_nodes.pluck(:attributes_data).to_json.downcase)
        .not_to include('иванов', 'иван', 'сейітов', 'арман', 'валиев', 'айдан')

      subgraph = described_class.new(account: account, assistant: assistant).call(query: 'УЗИ почек натощак')
      expect(subgraph[:matched]).to be(true)
      expect(subgraph.except(:evidence_responses).to_json.downcase).not_to include('иванов', 'иван', 'сейітов')

      kidney_node.update!(attributes_data: {
                            'available' => true,
                            'preparation' => 'УЗИ почек проводит иванов иван натощак у иванову Ивану и сейітовке; валиева айдана и терапевт прием'
                          })
      guarded = described_class.new(account: account, assistant: assistant).call(query: 'УЗИ почек натощак').except(:evidence_responses).to_json
      expect(guarded).to include('УЗИ почек проводит специалист натощак', 'Эльмира', 'терапевт прием')
      expect(guarded.downcase).not_to include('иванов', 'иван', 'сейітов', 'валиев', 'айдан')
    end
  end

  describe 'P2-3 (R5) two-session PostgreSQL FOR UPDATE edge serialization', :non_transactional do
    self.use_transactional_tests = false

    def with_two_session_clinic
      clinic = create(:account, name: 'R5 Two-Session KG Clinic')
      bot = create(:captain_assistant, account: clinic)
      svc = create(:scheduling_service, account: clinic, name: 'Холтер', base_price: 12_000, duration_min: 30, active: true)
      doc = create(:scheduling_resource, account: clinic, name: 'Бекова Дана Ерлановна', specialty: 'кардиолог', active: true)
      create(:scheduling_service_price, account: clinic, resource: doc, service: svc, price: 14_000)
      faq_a = create(:captain_assistant_response, account: clinic, assistant: bot, status: :pending,
                                                  question: 'Холтер А?', answer: 'RU: Холтер ставит Бекова Дана Ерлановна.')
      faq_b = create(:captain_assistant_response, account: clinic, assistant: bot, status: :pending,
                                                  question: 'Холтер Б?', answer: 'RU: Запись на Холтер к Бекова Дана Ерлановна.')
      Captain::Knowledge::Graph::CatalogSyncService.sync_account!(clinic)
      spec_node = clinic.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Resource', source_id: doc.id)
      svc_node = clinic.captain_knowledge_nodes.find_by!(source_type: 'Scheduling::Service', source_id: svc.id)
      yield(clinic, spec_node, svc_node, faq_a, faq_b)
    ensure
      purge_two_session_clinic!(clinic&.id)
    end

    def purge_two_session_clinic!(clinic_id)
      return unless clinic_id

      [Captain::KnowledgeEdge, Captain::KnowledgeNode, Captain::AssistantResponse,
       Scheduling::ServicePrice, Scheduling::Resource, Scheduling::Service, Captain::Assistant].each do |klass|
        klass.where(account_id: clinic_id).delete_all
      end
      Account.where(id: clinic_id).delete_all
    end

    it 'serializes two concurrent PostgreSQL sessions adding different FAQs to the same catalog-backed edge' do
      with_two_session_clinic do |clinic, spec_node, svc_node, faq_a, faq_b|
        lock_acquired = Queue.new
        allow_commit = Queue.new
        first_upserter = Captain::Knowledge::Graph::UpsertService.new(account: clinic, visibility: :general)
        second_upserter = Captain::Knowledge::Graph::UpsertService.new(account: clinic, visibility: :general)
        allow(first_upserter).to receive(:merge_edge_source!).and_wrap_original do |method, *args, **kwargs|
          lock_acquired << true
          allow_commit.pop
          method.call(*args, **kwargs)
        end

        t1 = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            first_upserter.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: faq_a.id)
          end
        end
        lock_acquired.pop
        t2 = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            second_upserter.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: faq_b.id)
          end
        end
        sleep 0.05
        allow_commit << true
        [t1, t2].each(&:join)

        edge = clinic.captain_knowledge_edges.find_by!(
          source_node_id: spec_node.id, target_node_id: svc_node.id, relation_type: 'performs_service'
        )
        expect(edge).to have_attributes(catalog_backed?: true, public_properties: { 'price_kzt' => 14_000 })
        expect(edge.evidence_response_ids).to contain_exactly(faq_a.id, faq_b.id)
      end
    end

    it 'retries RecordNotUnique across two concurrent PostgreSQL sessions on initial edge insert and preserves both FAQs' do
      with_two_session_clinic do |clinic, spec_node, svc_node, faq_a, faq_b|
        clinic.captain_knowledge_edges.where(source_node_id: spec_node.id, target_node_id: svc_node.id).delete_all
        both_locked_nil = Queue.new
        proceed_insert = Queue.new
        upserters = Array.new(2) { Captain::Knowledge::Graph::UpsertService.new(account: clinic, visibility: :general) }
        upserters.each do |ups|
          seen = false
          allow(ups).to receive(:lock_edge_for_upsert).and_wrap_original do |m, *a|
            res = m.call(*a)
            unless seen
              seen = true
              both_locked_nil << true
              proceed_insert.pop
            end
            res
          end
        end
        threads = upserters.zip([faq_a.id, faq_b.id]).map do |ups, rid|
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              ups.upsert_edge(source_node: spec_node, target_node: svc_node, relation_type: :performs_service, response_id: rid)
            end
          end
        end
        2.times { both_locked_nil.pop }
        2.times { proceed_insert << true }
        threads.each(&:join)

        recreated = clinic.captain_knowledge_edges.find_by!(
          source_node_id: spec_node.id, target_node_id: svc_node.id, relation_type: 'performs_service'
        )
        expect(recreated.evidence_response_ids).to contain_exactly(faq_a.id, faq_b.id)
      end
    end
  end
end
