require 'json'
require 'digest'

# Compile the approved catalog delta against a fresh, fingerprinted model snapshot.
class Captain::Configuration::Account74Plan
  Mismatch = Captain::Configuration::StagedRunner::Mismatch
  MANIFEST_PATH = 'script/onelink/case980-acc74-manifest.json'.freeze
  DERMATOLOGY_ANCHORS = {
    '85' => '- Габрельян Эдуард — дерматовенеролог; ID 146; строго 18+; шаг 20 мин; первичный 12 000 ₸ / повторный 10 000 ₸.',
    '686_ru' => 'первичный приём — 12 000 ₸, повторный — 10 000 ₸).',
    '686_kk' => 'KK: Дерматовенеролог — Габрельян Эдуард (18+, 12 000 / 10 000 ₸).',
    '701' => 'Дерматовенеролог Габрельян Эдуард (18+, 12 000 / 10 000 ₸);'
  }.freeze

  def initialize(account:, approve_label: false, approve_new_faq: false, existing_faq_baselines: {})
    raise Mismatch, 'Wrong account' unless account.id == 74

    @existing_faq_baselines = existing_faq_baselines
    @account = account
    @approve_label = approve_label
    @approve_new_faq = approve_new_faq
    @manifest = JSON.parse(Rails.root.join(MANIFEST_PATH).read)
  end

  def build
    text_entries + resource_entries + price_entries + faq_entries + label_entries
  end

  private

  def text_entries
    @manifest.fetch('fingerprints').flat_map do |kind, fingerprints|
      fingerprints.map do |id, checksum|
        field = kind == 'assistant' ? 'description' : 'answer'
        record = model(kind).find(id)
        before = record.public_send(field)
        raise Mismatch, 'Baseline fingerprint mismatch' unless Digest::MD5.hexdigest(before.to_s) == checksum

        after = @manifest.fetch('replacements').fetch(kind).fetch(id).reduce(before) { |text, pair| replace_once(text, *pair) }
        after = enrich(after, kind, id)
        entry(kind, { 'id' => record.id }, { field => before }, { field => after }, { field => checksum })
      end
    end
  end

  def enrich(text, kind, id)
    text = append_rules(text) if kind == 'assistant'
    enrich_catalog(text, kind, id)
  end

  def append_rules(text)
    text = "#{text}\n\n#{@manifest.fetch('rules').join("\n")}"
    text += "\nОбещание уточнить у коллег не означает согласие. Без просьбы сотрудника или принятого предложения сначала спроси разрешение."
    text
  end

  def enrich_catalog(text, kind, id)
    if kind == 'assistant' && id == '85'
      text = insert(text, @manifest.fetch('replacements').fetch('assistant').fetch('85').first.last, @manifest.fetch('dentistry_prompt'))
      text = insert(text, DERMATOLOGY_ANCHORS.fetch('85'), "#{@manifest.fetch('dermatology_ru')}\n#{cosmetic_text}")
    elsif kind == 'faq' && id == '686'
      text = insert(text, DERMATOLOGY_ANCHORS.fetch('686_ru'), @manifest.fetch('dermatology_ru'))
      text = insert(text, DERMATOLOGY_ANCHORS.fetch('686_kk'), @manifest.fetch('dermatology_kk'))
    elsif kind == 'faq' && id == '701'
      text = insert(text, DERMATOLOGY_ANCHORS.fetch('701'), @manifest.fetch('dermatology_ru'))
    end
    text
  end

  def cosmetic_text
    "#{@manifest.fetch('cosmetic_answer')}\n" \
      'Дерматокосметолог Тураманова Чинара дүйсенбі–жұма 13:00–17:00 қабылдайды. ' \
      'Кеңес — 12 000 ₸, процедура бағасын дәрігер қабылдауда айтады. ' \
      'Проверь свободные окна 308/447 штатным поиском. Бос уақытты 308/447 бойынша тексеріңіз. ' \
      'Не выдумывай услугу или цену процедуры; handoff не нужен.'
  end

  def resource_entries
    { 307 => 'Офтальмолог, 0+', 308 => 'Дерматолог, дерматокосметолог, 0+' }.map do |id, specialty|
      record = model('resource').find(id)
      published = Integrations::Medelement::WorkingFlag.working?(record.custom_attributes['medelement_schedule_published'])
      unless record.specialty.nil? && record.active? && published
        raise Mismatch,
              'Resource baseline mismatch'
      end

      fingerprint = { 'active' => Digest::MD5.hexdigest(record.active.to_s),
                      'custom_attributes' => Digest::MD5.hexdigest(record.custom_attributes.to_s) }
      entry('resource', { 'id' => id }, { 'specialty' => nil }, { 'specialty' => specialty }, fingerprint)
    end
  end

  def price_entries
    [[307, 640, 4500], [308, 447, 12_000], [308, 487, 10_000]].map do |resource, service, price|
      raise Mismatch, 'Service missing or inactive' unless Scheduling::Service.exists?(account_id: 74, id: service, active: true)

      selector = { 'resource_id' => resource, 'service_id' => service }
      raise Mismatch, 'Price baseline mismatch' if model('price').where(selector).exists?

      entry('price', selector, {}, { 'price' => price, 'active' => true }, { absent: true })
    end
  end

  def faq_entries
    [@manifest.fetch('dentistry').merge('assistant_id' => 85),
     { 'question' => @manifest.fetch('cosmetic_question'), 'answer' => cosmetic_text, 'assistant_id' => nil }].map do |faq|
      # Review a matching existing answer rather than overwriting knowledge by fuzzy matching.
      term = faq.fetch('assistant_id') ? '%стомат%' : '%космет%'
      candidates = model('faq').where('question ILIKE ? OR answer ILIKE ?', term, term)
      next existing_faq_entry(candidates, faq) if candidates.exists?
      raise Mismatch, 'New FAQ approval required' unless @approve_new_faq

      entry('faq', faq.slice('question'), {}, faq.merge('status' => 'approved'), { absent: true })
    end
  end

  def existing_faq_entry(candidates, faq)
    raise Mismatch, 'Ambiguous existing FAQ' unless candidates.count == 1

    record = candidates.first
    checksum = @existing_faq_baselines.fetch(record.id) { raise Mismatch, 'Existing FAQ requires reviewed baseline' }
    raise Mismatch, 'Existing FAQ baseline mismatch' unless Digest::MD5.hexdigest(record.answer) == checksum

    entry('faq', { 'id' => record.id }, { 'answer' => record.answer }, { 'answer' => faq.fetch('answer') }, { 'answer' => checksum })
  end

  def label_entries
    labels = model('label').where('LOWER(title) = ? OR display_title = ?', 'стоматолог', 'Стоматолог')
    if labels.exists?
      raise Mismatch, 'Label baseline requires review' unless labels.count == 1 && labels.first.display_title == 'Стоматолог'

      return []
    end
    raise Mismatch, 'Separate label approval required' unless @approve_label

    [entry('label', { 'title' => 'стоматолог' }, {}, { 'display_title' => 'Стоматолог' }, { absent: true })]
  end

  def model(kind)
    Captain::Configuration::StagedRunner::MODELS.fetch(kind).constantize.where(account_id: @account.id)
  end

  def entry(kind, selector, before, after, metadata = {})
    { 'kind' => kind, 'selector' => selector, 'before' => before, 'after' => after, 'fingerprints' => metadata.except(:absent),
      'absent' => metadata.fetch(:absent, false) }
  end

  def insert(text, anchor, paragraph)
    replace_once(text, anchor, "#{anchor}\n#{paragraph}\n")
  end

  def replace_once(text, before, after)
    raise Mismatch, 'Exact anchor mismatch' unless text.scan(Regexp.new(Regexp.escape(before))).size == 1

    text.sub(before, after)
  end
end
