require 'rails_helper'

RSpec.describe Scheduling::ResourceSearchService do
  let(:account) { create(:account) }
  let(:other_account) { create(:account) }
  let!(:therapist) { create(:scheduling_resource, account: account, name: 'Aigerim Sarsembayeva', specialty: 'Therapist') }
  let!(:cosmetologist) { create(:scheduling_resource, account: account, name: 'Dana Nur', specialty: 'Cosmetologist') }
  let!(:inactive_resource) { create(:scheduling_resource, account: account, name: 'Old Therapist', specialty: 'Therapist', active: false) }
  let!(:deleted_resource) do
    create(
      :scheduling_resource,
      account: account,
      name: 'Deleted Specialist',
      custom_attributes: { Scheduling::Resource::DELETED_FROM_SCHEDULING_KEY => true }
    )
  end
  let!(:other_account_resource) { create(:scheduling_resource, account: other_account, name: 'Aigerim Other') }

  def perform(**attributes)
    described_class.new(account: account, **attributes).perform
  end

  it 'lists only active non-deleted specialists from the current account by default' do
    payload = perform

    expect(payload[:total_count]).to eq(2)
    expect(payload[:resources].pluck(:id)).to contain_exactly(therapist.id, cosmetologist.id)
    expect(payload[:resources].pluck(:id)).not_to include(inactive_resource.id, deleted_resource.id, other_account_resource.id)
  end

  it 'filters search results to an explicit agent resource scope' do
    payload = perform(resource_ids: [therapist.id])

    expect(payload[:resources].pluck(:id)).to eq([therapist.id])
    expect(payload[:total_count]).to eq(1)
  end

  it 'searches by name, specialty, or both without leaking inactive specialists by default' do
    expect(perform(query: 'aigerim', search_by: 'name')[:resources].pluck(:id)).to eq([therapist.id])
    expect(perform(query: 'cosmet', search_by: 'specialty')[:resources].pluck(:id)).to eq([cosmetologist.id])
    expect(perform(query: 'therapist', search_by: 'all')[:resources].pluck(:id)).to eq([therapist.id])
  end

  # Suggestion eval 27.10 (c43-1201845): the Kazakh spelling of the doctor's name found nobody; the Russian spelling found her.
  describe 'the Kazakh letters' do
    let!(:russian) { create(:scheduling_resource, account: account, name: 'Касымова Алия', specialty: 'Гинеколог') }
    let!(:kazakh) { create(:scheduling_resource, account: account, name: 'Ұлтан Қуаныш', specialty: 'Жүрек') }

    it 'finds a specialist stored in Russian letters by the Kazakh spelling of the name, and by the Russian one' do
      expect(perform(query: 'Қасымова Әлия', search_by: 'name')[:resources].pluck(:id)).to eq([russian.id])
      expect(perform(query: 'Касымова Алия', search_by: 'name')[:resources].pluck(:id)).to eq([russian.id])
      expect(perform(query: 'гинеколог', search_by: 'specialty')[:resources].pluck(:id)).to eq([russian.id])
    end

    it 'finds a specialist stored in Kazakh letters by either spelling, and a different name still finds nobody' do
      expect(perform(query: 'Ұлтан Қуаныш', search_by: 'name')[:resources].pluck(:id)).to eq([kazakh.id])
      expect(perform(query: 'Ултан Куаныш', search_by: 'name')[:resources].pluck(:id)).to eq([kazakh.id])
      expect(perform(query: 'Журек', search_by: 'specialty')[:resources].pluck(:id)).to eq([kazakh.id])
      expect(perform(query: 'Султан Куаныш', search_by: 'name')[:resources]).to be_empty
    end
  end

  it 'finds a specialist regardless of the order of name tokens' do
    expect(perform(query: 'Sarsembayeva Aigerim', search_by: 'name')[:resources].pluck(:id)).to eq([therapist.id])
    expect(perform(query: 'Aigerim Sarsembayeva', search_by: 'all')[:resources].pluck(:id)).to eq([therapist.id])
  end

  it 'does not infer a specialty from the resource cabinet' do
    therapist.update!(specialty: '', custom_attributes: { 'medelement_cabinets' => [{ 'cabinetName' => 'УЗИ' }] })

    expect(perform(query: 'УЗИ', search_by: 'specialty')[:resources]).to be_empty
    expect(perform(query: 'Sarsembayeva', search_by: 'name')[:resources].pluck(:id)).to eq([therapist.id])
  end

  it 'can include inactive specialists when explicitly requested' do
    payload = perform(query: 'old', include_inactive: true)

    expect(payload[:resources].pluck(:id)).to eq([inactive_resource.id])
  end

  it 'filters specialists by active service price and keeps results distinct' do
    service = create(:scheduling_service, account: account, name: 'Consultation')
    create(:scheduling_service_price, account: account, service: service, resource: therapist, active: true)
    create(:scheduling_service_price, account: account, service: service, resource: cosmetologist, active: false)

    payload = perform(service_id: service.id)

    expect(payload[:total_count]).to eq(1)
    expect(payload[:resources].pluck(:id)).to eq([therapist.id])
    expect(payload[:service_filter]).to eq('applied')
  end

  it 'ignores the service filter for a service with no active link instead of returning an empty list' do
    service = create(:scheduling_service, account: account, name: 'Consultation')
    create(:scheduling_service_price, account: account, service: service, resource: cosmetologist, active: false)
    foreign = create(:scheduling_service_price, account: account, service: service, resource: therapist, active: true)
    foreign.update_columns(account_id: other_account.id) # rubocop:disable Rails/SkipsModelValidations

    payload = perform(service_id: service.id)

    expect(payload[:total_count]).to eq(2)
    expect(payload[:resources].pluck(:id)).to contain_exactly(therapist.id, cosmetologist.id)
    expect(payload[:service_filter]).to eq('not_applied')
    expect(perform(service_id: service.id, query: 'cosmet', search_by: 'specialty')[:resources].pluck(:id)).to eq([cosmetologist.id])
  end

  it 'treats non-positive and blank service ids as an omitted filter' do
    [nil, 0, -1, ''].each do |service_id|
      payload = perform(service_id: service_id)

      expect(payload[:total_count]).to eq(2)
      expect(payload[:resources].pluck(:id)).to contain_exactly(therapist.id, cosmetologist.id)
      expect(payload[:service_filter]).to eq('not_requested')
    end
  end

  it 'caps result limits to protect the agent from unbounded payloads' do
    create_list(:scheduling_resource, 55, account: account)

    payload = perform(limit: 500)

    expect(payload[:total_count]).to eq(57)
    expect(payload[:resources].length).to eq(described_class::MAX_LIMIT)
  end

  describe 'KZ/RU patronymic, inflection, and spelling-variant fallback' do
    let!(:ongarbaeva) do
      create(:scheduling_resource, account: account, name: 'Онгарбаева Назгуля', specialty: 'Акушер-гинеколог')
    end
    let!(:sardar) do
      create(:scheduling_resource, account: account, name: 'Сардар Рауан', specialty: 'Врач-стоматолог')
    end
    let!(:alibek) do
      create(:scheduling_resource, account: account, name: 'Ағабек Әлібек', specialty: 'ЛОР-врач')
    end

    it 'finds Last+First doctors when queried with KZ/RU patronymic or case inflections' do
      ['Назгүл Халилуллаевна', 'Назгуль Халилуллаевна', 'Онгарбаевой Назгули', 'Оңғарбаева Назгүл'].each do |q|
        payload = perform(query: q)
        expect(payload[:resources].pluck(:id)).to eq([ongarbaeva.id]), "Expected Онгарбаева Назгуля for #{q.inspect}"
      end

      ['Сардар Рауан Анарбекович', 'Сардара Рауана'].each do |q|
        payload = perform(query: q)
        expect(payload[:resources].pluck(:id)).to eq([sardar.id]), "Expected Сардар Рауан for #{q.inspect}"
      end
    end

    it 'handles minor KZ/RU spelling variants without matching unrelated surnames' do
      expect(perform(query: 'Алибик')[:resources].pluck(:id)).to eq([alibek.id])
      expect(perform(query: 'Абдрахманов')[:total_count]).to eq(0)
      expect(perform(query: 'Неизвестный')[:total_count]).to eq(0)
      expect(Scheduling::NameFuzzyMatcher.matches?('Назгуля', %w[назгул назгуля], %w[назгул назгул])).to be(false)
      expect(perform(query: 'Назгуль Назгүл')[:total_count]).to eq(0)
      expect(perform(query: 'Назгул Азгули')[:total_count]).to eq(0)
    end

    it 'does not double-match a single surname or patronymic across multi-token queries even across batches' do
      stub_const('Scheduling::ResourceSearchService::EXACT_CANDIDATE_LIMIT', 1)
      Scheduling::Resource.create!(account: account, name: 'Иванов Пётр', specialty: 'Терапевт', active: true)
      Scheduling::Resource.create!(account: account, name: 'Иванов Пётр Иванович', specialty: 'Терапевт', active: true)
      expect(perform(query: 'Иван Иванов')[:total_count]).to eq(0)
      expect(perform(query: 'Иванов Иванова')[:total_count]).to eq(0)

      long_title = Scheduling::Resource.create!(
        account: account, name: 'Касымов Асхат',
        specialty: 'Врач высшей категории терапевт кардиолог ревматолог нефролог гастроэнтеролог эндокринолог', active: true
      )
      expect(perform(query: 'Касымов эндокринолог')[:resources].pluck(:id)).to eq([long_title.id])

      mri = Scheduling::Resource.create!(account: account, name: 'Кабинет МРТ 1.5', specialty: 'Диагностика', active: true)
      expect(perform(query: 'Кабинет МРТ 1.5')[:resources].pluck(:id)).to eq([mri.id])
    end
  end
end
