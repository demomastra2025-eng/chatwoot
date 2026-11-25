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
    let!(:surgeon_faq) do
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

    let!(:uzi_price_faq) do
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

    let!(:uzi_prep_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Как подготовиться к УЗИ брюшной полости?',
        answer: 'RU: УЗИ органов брюшной полости проводится строго натощак — 6–8 часов без еды и воды перед исследованием.',
        status: :approved
      )
    end

    let!(:eeg_faq) do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Есть ли у вас ЭЭГ (электроэнцефалография)?',
        answer: 'RU: ЭЭГ (электроэнцефалография) в клинике не проводится.',
        status: :approved
      )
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

      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        question: 'Сколько стоит ФГДС?',
        answer: 'RU: Да, стоимость ФГДС составляет 15 000 ₸.',
        status: :approved
      )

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
      create(
        :captain_assistant_response,
        account: account, assistant: assistant, status: :approved,
        question: 'Есть ли кардиолог?', answer: 'RU: У нас ведёт приём опытный кардиолог, первичный приём — 14 000 ₸.'
      )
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
  end
end
