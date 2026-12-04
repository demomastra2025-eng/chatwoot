# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::PatientLanguageDetector do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:detector) { described_class.new(conversation: conversation, assistant: assistant) }
  let(:model) { 'openai/gpt-6-luna-decisions' }
  let(:decision) { Struct.new(:choice, :confidence) }
  let(:message_id_key) { described_class::MESSAGE_ID_ATTRIBUTE }
  let(:signature_key) { described_class::SIGNATURE_ATTRIBUTE }

  before do
    allow(Llm::Config).to receive(:model_for).with(feature: :language_detection, account: account, fallback: nil).and_return(model)
  end

  def patient_says(text)
    create(:message, account: account, conversation: conversation, inbox: conversation.inbox, content: text)
  end

  def choose(value, confidence: 0.9)
    allow(Llm::Runtime).to receive(:decide).and_return(decision.new(value, confidence))
  end

  def saved(key = described_class::ATTRIBUTE)
    conversation.reload.additional_attributes[key]
  end

  def save_language(language, message_id: nil)
    attributes = conversation.additional_attributes.to_h.merge(described_class::ATTRIBUTE => language)
    attributes[message_id_key] = message_id if message_id
    conversation.update!(additional_attributes: attributes)
  end

  describe 'the decision request' do
    it 'sends one decision with the last 5 patient messages, oldest first, and nothing else from the conversation' do
      21.times { |i| patient_says("Fake patient words #{i}") }
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, message_type: :outgoing,
                       content: 'Fake staff words')
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, private: true, content: 'Fake private note')
      choose('kk')

      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).once.with(
        hash_including(
          feature: :language_detection, model: model,
          input: { messages: ['Fake patient words 16', 'Fake patient words 17', 'Fake patient words 18', 'Fake patient words 19',
                              'Fake patient words 20'] },
          options: { decision_criteria: described_class::CRITERIA, decision_instructions: described_class::INSTRUCTIONS }
        )
      )
      expect(saved).to eq('kk')
    end

    it 'sends fewer messages when there are fewer, and previous_language when the conversation has one' do
      save_language('ru')
      patient_says('Это ИИН моего сына')
      choose('ru')

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).with(
        hash_including(input: { messages: ['Это ИИН моего сына'], previous_language: 'ru' })
      )
    end

    it 'uses a voice transcription and skips an attachment without text' do
      skipped = patient_says('')
      skipped.attachments.create!(account: account, file_type: :image)
      voice = patient_says('')
      voice.attachments.create!(account: account, file_type: :audio, meta: { transcribed_text: 'Fake voice words' })
      choose('en')

      expect(detector.call).to eq('en')
      expect(Llm::Runtime).to have_received(:decide).with(hash_including(input: { messages: ['Fake voice words'] }))
    end

    it 'waits at most 2 seconds for the decision' do
      expect(described_class::TIMEOUT_SECONDS).to eq(2)
    end
  end

  describe 'the rule of the classifier' do
    let(:instructions) { described_class::INSTRUCTIONS }

    it 'is a majority of meaningful words, not the presence of one Kazakh word' do
      expect(instructions).to include('MORE THAN 50%', 'meaningful words', 'at most 5')
      expect(instructions).to include('One Kazakh word or letter in a mostly Russian text does NOT make it Kazakh')
      expect(instructions).not_to match(/any Kazakh word/i)
      expect(described_class::CRITERIA['kk']).to include('More than 50%', 'A single Kazakh word or letter in a mostly Russian text is not enough')
    end

    it 'leaves names, IIN, numbers and medical abbreviations out of the count' do
      expect(instructions).to include('person and place names', 'IIN and document numbers', 'digits', 'УЗИ', 'МРТ', 'ЭКГ')
    end

    it 'keeps the saved language when no language has a majority, and decides unknown otherwise' do
      expect(instructions).to include('choose "unknown": the conversation keeps its previous language')
      expect(described_class::CRITERIA.keys).to eq(%w[ru kk en other unknown])
    end

    it 'keeps within the limits of the decision request' do
      expect(instructions.length).to be <= 8000
      expect(described_class::CRITERIA.values.map(&:length).max).to be <= 2000
    end
  end

  describe 'the language of the conversation' do
    it 'saves the decided language together with the id of the last patient message' do
      patient_says('Fake first')
      last = patient_says('Fake last')
      choose('ru')

      expect(detector.call).to eq('ru')
      expect(saved).to eq('ru')
      expect(saved(message_id_key)).to eq(last.id)
    end

    it 'keeps the saved language for unknown, remembers the message and clears the language for other' do
      patient_says('Fake short reply')
      choose('ru')
      expect(detector.call).to eq('ru')

      last = patient_says('Fake second reply')
      choose('unknown')
      expect(detector.call).to eq('ru')
      expect(saved).to eq('ru')
      expect(saved(message_id_key)).to eq(last.id)

      patient_says('Fake third reply')
      choose('other')
      expect(detector.call).to be_nil
      expect(saved).to be_nil

      patient_says('Fake fourth reply')
      choose('unknown')
      expect(detector.call).to be_nil
    end
  end

  # Suggestion eval 26.10: the decision model answered Russian, six times in six for the same input, for Kazakh turns that had a Russian
  # word in them or came after older Russian messages, and the draft was written in Russian.
  describe 'a turn that reads as Kazakh by its letters and words' do
    def clinic_says(text)
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, message_type: :outgoing, content: text)
    end

    before { allow(Llm::Runtime).to receive(:decide) }

    it 'is Kazakh with no call of the model, also after older Russian messages, and is saved with the id of the last message' do
      patient_says('Здравствуйте, подскажите стоимость приёма')
      clinic_says('Добрый день! Приём стоит 12 000 ₸.')
      patient_says('Жақсы 21-не жазып қойыңыз')
      last = patient_says('Бағасы қанша болады узи?')

      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).not_to have_received(:decide)
      expect(saved).to eq('kk')
      expect(saved(message_id_key)).to eq(last.id)
      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')
    end

    it 'is Kazakh for a sentence with a Russian word in it, with no model configured at all' do
      allow(Llm::Config).to receive(:model_for).with(feature: :language_detection, account: account, fallback: nil).and_return(nil)
      patient_says('Маған врач керек, қанша тұрады')

      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).not_to have_received(:decide)
    end

    it 'follows the turn after the last clinic message: Kazakh words before a clinic reply do not make a Russian turn Kazakh' do
      patient_says('Маған врач керек, қанша тұрады')
      clinic_says('Сәлеметсіз бе! Приём стоит 12 000 ₸.')
      patient_says('Спасибо большое, запишите на пятницу')
      choose('ru')

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).once
      expect(saved).to eq('ru')
    end

    it 'leaves a Russian text with a Kazakh name or one Kazakh word to the model' do
      patient_says('Запишите Әлия на 10:00, рахмет')
      choose('ru')

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).once
    end

    it 'takes the one message of a conversation that has no clinic message yet as the turn' do
      patient_says('Кешке 7-8 ге бола ма')
      last = patient_says('Аборт жасатқым келген')

      expect(detector.call).to eq('kk')
      expect(saved(message_id_key)).to eq(last.id)
    end

    it 'resolves #977 turn ("Кеш жарық" + "Лор врачтын приемы кашан") as kk without calling the model' do
      clinic_says('Диалог автоматически закрыт / Сұхбат автоматты түрде жабылды.')
      patient_says('Кеш жарық')
      last = patient_says('Лор врачтын приемы кашан')

      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).not_to have_received(:decide)
      expect(saved).to eq('kk')
      expect(saved(message_id_key)).to eq(last.id)
    end

    it 'returns ru when the patient explicitly switches to Russian after a Kazakh greeting' do
      patient_says('Кеш жарық')
      patient_says('Здравствуйте, давайте на русском, когда принимает лор врач?')
      choose('ru', confidence: 0.94)

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).once
      expect(saved).to eq('ru')
    end

    it 'delegates to Llm::Runtime.decide instead of forcing kk when a Kazakh greeting is followed by a Russian clinical question' do
      [
        'У ребёнка с утра высокая температура и болит ухо, есть свободное окно к педиатру?',
        'Какая цена на общий анализ крови и биохимию для взрослого?',
        'Когда прием у терапевта?',
        'Мне делали операцию на прошлой неделе, пришли результаты гистологии?',
        'Я не понимаю казахский, расскажите про подготовку к колоноскопии'
      ].each do |russian_question|
        conv = create(:conversation, account: account)
        create(:message, account: account, conversation: conv, inbox: conv.inbox, content: 'Кеш жарық')
        create(:message, account: account, conversation: conv, inbox: conv.inbox, content: russian_question)
        expect(Llm::Runtime).to receive(:decide).and_return(decision.new('ru', 0.91)).ordered

        expect(described_class.new(conversation: conv, assistant: assistant).call).to eq('ru'), russian_question
        expect(conv.reload.additional_attributes[described_class::ATTRIBUTE]).to eq('ru'), russian_question
      end
    end
  end

  describe 'the saved decision' do
    it 'is reused with no call while no new patient message has arrived' do
      patient_says('Fake first')
      choose('kk')
      expect(detector.call).to eq('kk')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')
      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')

      expect(Llm::Runtime).to have_received(:decide).once
    end

    it 'is not reused after a new patient message' do
      patient_says('Fake first')
      choose('kk')
      detector.call
      patient_says('Fake second')
      choose('ru')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).twice
    end

    it 'is not asked again for a message with no text (an image) or a staff message' do
      patient_says('Fake first')
      choose('kk')
      detector.call
      patient_says('').attachments.create!(account: account, file_type: :image)
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, message_type: :outgoing, content: 'Fake staff')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).once
    end

    it 'counts a voice message whose transcript arrived later as a new message' do
      patient_says('Fake first')
      voice = patient_says('')
      attachment = voice.attachments.create!(account: account, file_type: :audio, meta: {})
      choose('ru')
      expect(detector.call).to eq('ru')
      expect(saved(message_id_key)).not_to eq(voice.id)

      attachment.update!(meta: { transcribed_text: 'Fake kazakh voice words' })
      choose('kk')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).twice
      expect(Llm::Runtime).to have_received(:decide).with(
        hash_including(input: { messages: ['Fake first', 'Fake kazakh voice words'], previous_language: 'ru' })
      )
      expect(saved(message_id_key)).to eq(voice.id)
    end

    it 'does not use a decision saved before the id of the message was kept: it decides once and keeps the id from then on' do
      save_language('ru')
      last = patient_says('Fake first')
      choose('ru')

      detector.call
      described_class.new(conversation: conversation, assistant: assistant).call

      expect(Llm::Runtime).to have_received(:decide).once
      expect(saved(message_id_key)).to eq(last.id)
    end
  end

  describe 'when the decision cannot be made' do
    before { patient_says('Fake private patient text') }

    it 'gives the saved language on a timeout, logs only the error class and decides again next time' do
      save_language('kk')
      stub_const("#{described_class}::TIMEOUT_SECONDS", 0.01)
      allow(Llm::Runtime).to receive(:decide) { sleep(1) }
      allow(Rails.logger).to receive(:warn)

      expect(detector.call).to eq('kk')
      expect(Rails.logger).to have_received(:warn).with('[CAPTAIN][PatientLanguage] unavailable error_class=Timeout::Error')
      expect(saved(message_id_key)).to be_nil
    end

    it 'gives the saved language when the decision raises, and nil when the conversation has none' do
      allow(Llm::Runtime).to receive(:decide).and_raise(Llm::OpenRouterDecisionClient::Error, 'down')
      allow(Rails.logger).to receive(:warn)
      expect(detector.call).to be_nil

      save_language('ru')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('ru')
      expect(Rails.logger).to have_received(:warn)
        .with('[CAPTAIN][PatientLanguage] unavailable error_class=Llm::OpenRouterDecisionClient::Error').twice
    end

    it 'gives the saved language when no decision model is configured' do
      save_language('en')
      allow(Llm::Config).to receive(:model_for).with(feature: :language_detection, account: account, fallback: nil).and_return(nil)
      allow(Llm::Runtime).to receive(:decide)

      expect(detector.call).to eq('en')
      expect(Llm::Runtime).not_to have_received(:decide)
    end

    it 'gives the saved language for a conversation with no patient text at all' do
      Message.where(conversation_id: conversation.id).delete_all
      save_language('ru')
      allow(Llm::Runtime).to receive(:decide)

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).not_to have_received(:decide)
    end
  end

  describe 'syncing detected language to contact' do
    it 'automatically updates client_language and percentage breakdown on conversation.contact' do
      patient_says('Сәлеметсіз бе, ертеңге дәрігерге жазылғым келеді')

      expect(detector.call).to eq('kk')
      contact = conversation.contact.reload
      expect(contact.client_language).to eq('kk')
      expect(contact.client_language_source).to eq('ai')
      expect(contact.client_language_confidence).to eq(100)
      expect(contact.client_language_breakdown).to eq([{ 'code' => 'kk', 'percentage' => 100 }])

      patient_says('Здравствуйте, запишите меня пожалуйста на завтра к терапевту на утро')
      contact.reload
      expect(contact.client_language_breakdown.map { |item| item['code'] }).to contain_exactly('ru', 'kk')
      expect(contact.client_language_breakdown.sum { |item| item['percentage'] }).to eq(100)
    end

    it 'detects patient language from call transcript items on incoming call messages' do
      conversation.messages.create!(
        account: account,
        inbox: conversation.inbox,
        sender: conversation.contact,
        message_type: :incoming,
        content: nil,
        content_attributes: {
          'data' => {
            'transcript_items' => [
              { 'speaker' => 'caller', 'text' => 'Сәлеметсіз бе, ертеңге дәрігерге жазылғым келеді' }
            ]
          }
        }
      )

      expect(described_class.new(conversation: conversation).call).to eq('kk')
      expect(conversation.contact.reload.client_language).to eq('kk')
    end
  end

  describe 'confidence threshold and contact client_language integration' do
    def set_contact_language(code, source: 'ai', target_conversation: conversation)
      target_conversation.contact.update!(
        additional_attributes: target_conversation.contact.additional_attributes.to_h.merge(
          'client_language' => code,
          'client_language_source' => source,
          'client_language_confidence' => 100
        )
      )
    end

    it 'treats low (< 0.55), nil, string "0.35", and non-numeric confidence as unknown and persists kept language' do
      [0.35, '0.35', nil, 'invalid', Float::NAN, Float::INFINITY, true, {}].each do |raw_conf|
        conv = create(:conversation, account: account)
        create(:message, account: account, conversation: conv, inbox: conv.inbox, content: 'Прием лора?')
        set_contact_language('kk', source: 'ai', target_conversation: conv)
        allow(Llm::Runtime).to receive(:decide).and_return(decision.new('ru', raw_conf))

        first = described_class.new(conversation: conv, assistant: assistant).call
        second = described_class.new(conversation: conv, assistant: assistant).call

        expect(first).to eq('kk'), "raw_conf=#{raw_conf.inspect}"
        expect(second).to eq('kk'), "raw_conf=#{raw_conf.inspect}"
        expect(conv.reload.additional_attributes[described_class::ATTRIBUTE]).to eq('kk')
        expect(conv.additional_attributes[signature_key]).to match(/\A[0-9a-f]{12}\z/)
        expect(conv.contact.reload.client_language).to eq('kk')
      end
    end

    it 'passes current_turn separately when older messages precede the clinic reply' do
      patient_says('Сәлеметсіз бе, ертеңге дәрігерге жазылғым келеді')
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, message_type: :outgoing, content: 'Ответ')
      patient_says('Прием лора?')
      choose('ru', confidence: 0.88)

      expect(detector.call).to eq('ru')
      expect(Llm::Runtime).to have_received(:decide).with(
        hash_including(
          input: {
            messages: ['Сәлеметсіз бе, ертеңге дәрігерге жазылғым келеді', 'Прием лора?'],
            current_turn: ['Прием лора?'],
            previous_language: 'kk'
          }
        )
      )
    end

    it 'returns identical kk on call #1 and call #2 without flip-flop for manual contact language on unknown' do
      msg = patient_says('15:00')
      save_language('ru', message_id: msg.id)
      set_contact_language('kk', source: 'manual')
      choose('ru', confidence: 0.35)

      first = described_class.new(conversation: conversation).call
      second = described_class.new(conversation: conversation).call

      expect(first).to eq('kk')
      expect(second).to eq('kk')
      expect(saved).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).once
      expect(conversation.contact.reload.client_language_source).to eq('manual')
    end

    it 'allows switching away from manual contact language at normal confidence (0.68) or explicit switch without confidence' do
      patient_says('Кеш жарық')
      patient_says('Давайте лучше на русском, когда принимает лор врач?')
      set_contact_language('kk', source: 'manual')
      choose('ru', confidence: 0.68)

      expect(detector.call).to eq('ru')
      expect(described_class.new(conversation: conversation).call).to eq('ru')
      expect(saved).to eq('ru')
      expect(conversation.contact.reload.client_language).to eq('kk')
      expect(conversation.contact.client_language_source).to eq('manual')

      conv2 = create(:conversation, account: account)
      create(:message, account: account, conversation: conv2, inbox: conv2.inbox, content: 'По-русски пожалуйста')
      set_contact_language('kk', source: 'ai', target_conversation: conv2)
      allow(Llm::Runtime).to receive(:decide).and_return(decision.new('ru', nil))

      expect(described_class.new(conversation: conv2).call).to eq('ru')
    end

    it 'heals pre-fix unsigned poisoned ru conversations to contact client_language kk on short low-confidence turns' do
      last = patient_says('Врач кашан?')
      save_language('ru', message_id: last.id)
      set_contact_language('kk', source: 'ai')
      choose('ru', confidence: 0.35)

      expect(saved(signature_key)).to be_nil
      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).once.with(
        hash_including(input: { messages: ['Врач кашан?'], previous_language: 'kk' })
      )
      expect(saved).to eq('kk')
      expect(saved(signature_key)).to match(/\A[0-9a-f]{12}\z/)
      expect(described_class.new(conversation: conversation).call).to eq('kk')
      expect(Llm::Runtime).to have_received(:decide).once
    end

    it 'auto-heals case #977 unsigned poisoned ru conversation to kk even after an outgoing reply' do
      patient_says('Кеш жарық')
      last = patient_says('Лор врачтын приемы кашан')
      create(:message, account: account, conversation: conversation, inbox: conversation.inbox, message_type: :outgoing, content: 'Ответ')
      save_language('ru', message_id: last.id)
      set_contact_language('kk', source: 'ai')
      allow(Llm::Runtime).to receive(:decide)

      expect(detector.call).to eq('kk')
      expect(Llm::Runtime).not_to have_received(:decide)
      expect(saved).to eq('kk')
      expect(saved(signature_key)).to match(/\A[0-9a-f]{12}\z/)
    end

    it 'accepts nil confidence when no prior language is being flipped and does not lock initial unknown as other' do
      conv_new = create(:conversation, account: account)
      create(:message, account: account, conversation: conv_new, inbox: conv_new.inbox, content: 'Здравствуйте, подскажите цену')
      conv_new.contact.update!(additional_attributes: {})
      allow(Llm::Runtime).to receive(:decide).and_return(decision.new('ru', nil))
      expect(described_class.new(conversation: conv_new).call).to eq('ru')

      conv_unknown = create(:conversation, account: account)
      create(:message, account: account, conversation: conv_unknown, inbox: conv_unknown.inbox, content: '15:00')
      conv_unknown.contact.update!(additional_attributes: {})
      allow(Llm::Runtime).to receive(:decide).and_return(decision.new('unknown', 0.9))
      expect(described_class.new(conversation: conv_unknown).call).to be_nil
      expect(conv_unknown.reload.additional_attributes).not_to have_key(described_class::ATTRIBUTE)

      set_contact_language('kk', source: 'ai', target_conversation: conv_unknown)
      create(:message, account: account, conversation: conv_unknown, inbox: conv_unknown.inbox, content: '16:00')
      expect(described_class.new(conversation: conv_unknown).call).to eq('kk')
    end

    it 'overrides a hallucinated kk choice or timeout fallback to ru on a clear Cyrillic Russian turn' do
      save_language('kk')
      patient_says('Здравствуйте хотели записаться')
      probs_decision = Struct.new(:choice, :confidence, :probabilities).new('kk', nil, { 'kk' => 0.91, 'ru' => 0.05 })
      allow(Llm::Runtime).to receive(:decide).and_return(probs_decision)

      expect(detector.call).to eq('ru')
      expect(saved).to eq('ru')

      patient_says('А сегодня вечером можно подойти без записи?')
      allow(Llm::Runtime).to receive(:decide).and_raise(Llm::OpenRouterDecisionClient::Error, 'timeout')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('ru')
    end

    it 'preserves kk on Russian-keyboard Kazakh and mixed turns for both model decisions and timeout fallbacks' do
      [
        'Тексеруге келгенде ашкарын келу шарт',
        'Озим тексерилип коргим келип отыр',
        'Здравствуйте, озим тексерилип коргим келип отыр'
      ].each do |text|
        conv = create(:conversation, account: account)
        set_contact_language('kk', source: 'ai', target_conversation: conv)
        create(:message, account: account, conversation: conv, inbox: conv.inbox, content: text)
        allow(Llm::Runtime).to receive(:decide).and_return(decision.new('kk', 0.99))

        expect(described_class.new(conversation: conv, assistant: assistant).call).to eq('kk'), text

        create(:message, account: account, conversation: conv, inbox: conv.inbox, content: text)
        allow(Llm::Runtime).to receive(:decide).and_raise(Llm::OpenRouterDecisionClient::Error, 'timeout')

        expect(described_class.new(conversation: conv, assistant: assistant).call).to eq('kk'), text
      end
    end

    it 'recomputes cached language when call transcript arrives on the same incoming call message' do
      call_msg = conversation.messages.create!(
        account: account, inbox: conversation.inbox, sender: conversation.contact,
        message_type: :incoming, content: 'Входящий звонок', content_attributes: { 'data' => {} }
      )
      choose('ru', confidence: 0.9)
      expect(detector.call).to eq('ru')

      call_msg.update!(
        content_attributes: {
          'data' => { 'transcript_items' => [{ 'speaker' => 'caller', 'text' => 'Сәлеметсіз бе, ертеңге дәрігерге жазылғым келеді' }] }
        }
      )

      expect(described_class.new(conversation: conversation).call).to eq('kk')
    end

    it 'does not split the current patient turn on a cross-inbox marketing broadcast while real outgoing replies still bound the turn' do
      wa_channel = create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        validate_provider_config: false,
        sync_templates: false,
        message_templates: [
          { 'name' => 'promo_checkup', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }
        ]
      )
      other_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
      thread = create(:communication_thread, account: account, contact: conversation.contact)
      create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
      create(:communication_thread_conversation, communication_thread: thread, conversation: other_conv)
      conversation.association(:communication_thread_conversation).reset
      conversation.association(:communication_thread).reset

      patient_says('Здравствуйте, нужен приём к неврологу')
      create(:message, account: account, inbox: wa_channel.inbox, conversation: other_conv, message_type: :outgoing,
                       content: 'Рассылка с campaign_id', additional_attributes: { 'campaign_id' => 25 })
      create(:message, account: account, inbox: wa_channel.inbox, conversation: other_conv, message_type: :outgoing,
                       content: 'Рассылка из каталога MARKETING',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_checkup', 'language' => 'ru' } })
      patient_says('Завтра?')

      captured_input = nil
      allow(Llm::Runtime).to receive(:decide) do |**kwargs|
        captured_input = kwargs[:input]
        decision.new('ru', 0.95)
      end

      expect(detector.call).to eq('ru')
      expect(captured_input[:messages]).to eq(['Здравствуйте, нужен приём к неврологу', 'Завтра?'])
      expect(captured_input[:current_turn]).to be_nil

      # A real outgoing reply in the linked inbox DOES bound the current turn
      create(:message, account: account, inbox: wa_channel.inbox, conversation: other_conv, message_type: :outgoing,
                       content: 'Да, завтра есть время в 14:00')
      patient_says('Хорошо, запишите')

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('ru')
      expect(captured_input[:current_turn]).to eq(['Хорошо, запишите'])
    end

    it 'invalidates stale pre-filter ru cache and recomputes kk across a cross-inbox MARKETING broadcast' do
      wa_channel = create(
        :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                           message_templates: [{ 'name' => 'promo_kk', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
      )
      other_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
      thread = create(:communication_thread, account: account, contact: conversation.contact)
      create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
      create(:communication_thread_conversation, communication_thread: thread, conversation: other_conv)
      conversation.association(:communication_thread_conversation).reset
      conversation.association(:communication_thread).reset

      first_kk = patient_says('Сәлеметсіз бе, дәрігерге жазылғым келеді')
      promo = create(:message, account: account, inbox: wa_channel.inbox, conversation: other_conv, message_type: :outgoing,
                               content: 'Скидка на чек-ап',
                               additional_attributes: { 'template_params' => { 'name' => 'promo_kk', 'language' => 'ru' } })
      last_short = patient_says('УЗИ?')
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}')}::json WHERE id = #{promo.id}")

      legacy_sig = Digest::SHA256.hexdigest(JSON.generate([[first_kk.id, first_kk.content], [last_short.id, last_short.content]]))[0, 12]
      conversation.update!(
        additional_attributes: {
          described_class::ATTRIBUTE => 'ru',
          described_class::MESSAGE_ID_ATTRIBUTE => last_short.id,
          described_class::SIGNATURE_ATTRIBUTE => legacy_sig
        }
      )

      expect(Llm::Runtime).not_to receive(:decide)
      expect(detector.call).to eq('kk')
      expect(conversation.reload.additional_attributes[described_class::ATTRIBUTE]).to eq('kk')

      # Reverse catalog sync: cached v2 ru computed while catalog was empty invalidates once catalog marks promo MARKETING
      wa_channel.update_column(:message_templates, []) # rubocop:disable Rails/SkipsModelValidations
      empty_turn_sig = Digest::SHA256.hexdigest(
        JSON.generate([described_class::SIGNATURE_VERSION, [[first_kk.id, first_kk.content], [last_short.id, last_short.content]], [last_short.id]])
      )[0, 12]
      conversation.update!(
        additional_attributes: {
          described_class::ATTRIBUTE => 'ru',
          described_class::MESSAGE_ID_ATTRIBUTE => last_short.id,
          described_class::SIGNATURE_ATTRIBUTE => empty_turn_sig
        }
      )
      wa_channel.update_column( # rubocop:disable Rails/SkipsModelValidations
        :message_templates,
        [{ 'name' => 'promo_kk', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
      )

      expect(described_class.new(conversation: conversation, assistant: assistant).call).to eq('kk')
    end
  end
end
