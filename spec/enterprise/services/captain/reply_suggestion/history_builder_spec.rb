require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::HistoryBuilder do
  subject(:history) { described_class.new(account: account, conversation: conversation).perform }

  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account, inbox: create(:inbox, account: account)) }

  def add_message(type, content, **attributes)
    create(:message, conversation: conversation, account: account, message_type: type, content: content, **attributes)
  end

  def add_image(message, name)
    message.attachments.create!(account_id: account.id, file_type: :image, external_url: "https://example.com/#{name}.jpg")
  end

  it 'gives the messages in order with the role and the send time of each, and the name of the agent that wrote an answer' do
    question = add_message(:incoming, 'Нужен ЛОР')
    answer = add_message(:outgoing, 'Какой день?', additional_attributes: { 'agent_name' => 'Сезім' })
    day = add_message(:incoming, 'Завтра')
    add_message(:incoming, 'Заметка', private: true)

    expect(history).to eq(
      [
        { content: 'Нужен ЛОР', role: 'user', sent_at: question.reload.created_at },
        { content: 'Какой день?', role: 'assistant', agent_name: 'Сезім', sent_at: answer.reload.created_at },
        { content: 'Завтра', role: 'user', sent_at: day.reload.created_at }
      ]
    )
  end

  # The runner writes each message after its send time and tells the model when the message being answered was sent: a suggestion
  # asked on Monday for a patient's Saturday "tomorrow" reads Sunday, not Tuesday.
  it 'keeps the Saturday send time of a message that is answered on Monday' do
    saturday = Time.find_zone('Asia/Almaty').local(2026, 10, 24, 9, 50)
    add_message(:incoming, 'Я записан на 10:10 завтра?', created_at: saturday)

    travel_to(Time.find_zone('Asia/Almaty').local(2026, 10, 26, 9, 0)) do
      expect(history.last).to include(content: 'Я записан на 10:10 завтра?', role: 'user', sent_at: saturday)
    end
  end

  # Suggestion eval 27.10 (c76-1205215, c78-1186457): the operator's voice notes had no transcript, so the agent saw "Message without
  # content", did not know that the time was agreed, and started the booking again when the patient wrote «Принял / Буду».
  describe 'the voice notes' do
    def add_voice_note(type, transcript: nil)
      message = add_message(type, nil)
      attachment = message.attachments.create!(account_id: account.id, file_type: :audio, external_url: 'https://example.com/voice.ogg')
      attachment.update!(meta: { 'transcribed_text' => transcript }) if transcript
      message
    end

    before { account.update!(audio_transcriptions: true) }

    it 'gives the transcript of a voice note of the staff as the text of its message, as it does for a patient' do
      add_voice_note(:outgoing, transcript: 'Записал вас на завтра в 14:00')
      add_voice_note(:incoming, transcript: 'Принял, буду')

      expect(history.pluck(:content, :role)).to eq([['Записал вас на завтра в 14:00', 'assistant'], ['Принял, буду', 'user']])
    end

    it 'says that a voice note without a transcript exists and that its words are not available, for the staff and for the patient' do
      add_voice_note(:outgoing)
      add_voice_note(:incoming)

      expect(history.pluck(:content)).to eq([described_class::STAFF_VOICE_NOTE, described_class::PATIENT_VOICE_NOTE])
      expect(described_class::STAFF_VOICE_NOTE).to include('a staff member', 'its words are not available to you')
      expect(described_class::STAFF_VOICE_NOTE).not_to include('clinic')
    end

    it 'keeps the placeholder for a message with nothing in it' do
      add_message(:incoming, nil)

      expect(history.pluck(:content)).to eq([Captain::OpenAiMessageBuilderService::EMPTY_CONTENT])
    end
  end

  it 'asks for a reply in general when the conversation has no message of the customer' do
    add_message(:outgoing, 'Здравствуйте!')

    expect(history.last).to eq(role: 'user', content: described_class::FALLBACK_USER_PROMPT)
  end

  it 'keeps only the latest messages the AI reads: the limit is the same for every agent' do
    stub_const('Captain::Assistant::HISTORY_MESSAGE_LIMIT', 2)
    %w[первое второе третье].each { |text| add_message(:incoming, text) }

    expect(history.pluck(:content)).to eq(%w[второе третье])
  end

  describe 'the images' do
    let!(:old_message) { add_message(:incoming, 'Первый снимок') }
    let!(:middle_message) { add_message(:incoming, 'Второй снимок') }
    let!(:new_message) { add_message(:incoming, 'Третий снимок') }
    let!(:images) { [add_image(old_message, 'a'), add_image(middle_message, 'b'), add_image(new_message, 'c')] }

    def image_parts(entry)
      entry[:content].select { |part| part[:type] == 'image_url' }
    end

    def description_texts(entry)
      entry[:content].filter_map { |part| part[:text] if part[:type] == 'text' && part[:text].start_with?('Image attachment') }
    end

    def automatic(text)
      "Image attachment (automatic description, it may be inaccurate): #{text}"
    end

    it 'describes every image of the history, in one go, and never inside the builder of a message' do
      expect(Captain::ImageRecognitionService).not_to receive(:new)
      describer = instance_double(Captain::ReplySuggestion::ImageDescriber, perform: images.to_h { |image| [image.id, "Снимок #{image.id}"] })
      allow(Captain::ReplySuggestion::ImageDescriber).to receive(:new).and_return(describer)

      result = history

      expect(Captain::ReplySuggestion::ImageDescriber).to have_received(:new).once
      expect(Captain::ReplySuggestion::ImageDescriber).to have_received(:new).with(
        account: account, targets: images.map { |image| [image, image.external_url] }
      )
      expect(result.flat_map { |entry| description_texts(entry) }).to eq(images.map { |image| automatic("Снимок #{image.id}") })
    end

    it 'sends the description of every image and the pixels or a link of none' do
      describer = instance_double(Captain::ReplySuggestion::ImageDescriber, perform: images.to_h { |image| [image.id, "Снимок #{image.id}"] })
      allow(Captain::ReplySuggestion::ImageDescriber).to receive(:new).and_return(describer)

      first, second, third = history

      expect([first, second, third].map { |entry| image_parts(entry).size }).to eq([0, 0, 0])
      expect([first, second, third].map { |entry| description_texts(entry).size }).to eq([1, 1, 1])
      expect(history.to_json).not_to include('example.com')
    end

    it 'describes the images in parallel through the real describer and reuses the descriptions already cached' do
      images.first.update!(meta: { Captain::ImageRecognitionService::CACHE_KEY => 'Уже описано' })
      calls = Concurrent::Array.new
      allow(Captain::ImageRecognitionService).to receive(:new) do |attachment:, **|
        instance_double(Captain::ImageRecognitionService).tap do |recognition|
          allow(recognition).to receive(:perform) do
            calls << attachment.id
            "Новое #{attachment.id}"
          end
        end
      end

      result = history

      expect(calls).to match_array(images.last(2).map(&:id))
      expect(description_texts(result.first)).to eq([automatic('Уже описано')])
    end

    it 'does not describe images when the workspace setting says the AI does not read images and tells the agent to hand off' do
      Captain::AccountSettings.new(account).update!('understanding' => { 'images' => false })
      expect(Captain::ReplySuggestion::ImageDescriber).not_to receive(:new)

      expect(history.pluck(:content)).to eq([
                                              [{ type: 'text', text: 'Первый снимок' },
                                               { type: 'text', text: Captain::ImageReading::Prompt::IMAGE_READING_DISABLED }],
                                              [{ type: 'text', text: 'Второй снимок' },
                                               { type: 'text', text: Captain::ImageReading::Prompt::IMAGE_READING_DISABLED }],
                                              [{ type: 'text', text: 'Третий снимок' },
                                               { type: 'text', text: Captain::ImageReading::Prompt::IMAGE_READING_DISABLED }]
                                            ])
    end
  end

  describe 'linked conversation authorization and burst quote protection' do
    it 'loads conversations and the linked Instagram channel once for Story replies across the thread' do
      inbox = create(:channel_facebook_page, account: account, instagram_id: 'linked-instagram', skip_auto_subscribe: true).inbox
      thread = create(:communication_thread, account: account)
      conversations = create_list(:conversation, 10, account: account, inbox: inbox, contact: thread.contact,
                                                     additional_attributes: { type: 'instagram_direct_message' })
      conversations.each do |linked_conversation|
        create(:communication_thread_conversation, communication_thread: thread, conversation: linked_conversation)
        create(:message, conversation: linked_conversation, content: nil, content_attributes: { story_url: nil })
      end
      builder = described_class.new(account: account, conversation: conversations.first.reload)

      queries = Message.uncached do
        sql_queries_during do
          reply = 'The user replied to an Instagram Story published by our account.'
          expect(builder.perform.pluck(:content)).to eq(Array.new(10, reply))
        end
      end

      expect(queries.grep(/(?:FROM|JOIN) "conversations"/i).size).to eq(1)
      expect(queries.grep(/(?:FROM|JOIN) "channel_facebook_pages"/i).size).to eq(1)
    end

    it 'excludes messages and quoted targets from linked conversations where ConversationPolicy#show? is false' do
      contact = create(:contact, account: account)
      allowed_inbox = conversation.inbox
      restricted_inbox = create(:inbox, account: account)
      agent = create(:user, account: account, role: :agent)
      account_user = account.account_users.find_by!(user_id: agent.id)
      InboxMember.where(user: agent, inbox: restricted_inbox).delete_all
      InboxMember.find_or_create_by!(inbox: allowed_inbox, user: agent)

      conversation.update!(contact: contact)
      restricted_conv = create(:conversation, account: account, inbox: restricted_inbox, contact: contact)
      thread = create(:communication_thread, account: account, contact: contact)
      create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
      create(:communication_thread_conversation, communication_thread: thread, conversation: restricted_conv)
      conversation.association(:communication_thread_conversation).reset
      conversation.association(:communication_thread).reset

      secret_msg = create(:message, account: account, inbox: restricted_inbox, conversation: restricted_conv,
                                    message_type: :outgoing, content: 'Секретный слот в закрытом канале 16:45')
      add_message(:incoming, 'Подтверждаю запись', content_attributes: { 'in_reply_to' => secret_msg.id })

      policy_context = { user: agent, account: account, account_user: account_user }
      expect(ConversationPolicy.new(policy_context, restricted_conv).show?).to be(false)

      agent_history = described_class.new(
        account: account, conversation: conversation, user: agent, account_user: account_user, require_user_authorization: true
      ).perform
      expect(agent_history.pluck(:content).join(' ')).not_to include('Секретный слот')
      expect(agent_history.pluck(:content)).to include('Подтверждаю запись')

      no_user_history = described_class.new(
        account: account, conversation: conversation, user: nil, require_user_authorization: true
      ).perform
      expect(no_user_history.pluck(:content).join(' ')).not_to include('Секретный слот')

      admin = create(:user, account: account, role: :administrator)
      admin_au = account.account_users.find_by!(user_id: admin.id)
      admin_history = described_class.new(
        account: account, conversation: conversation, user: admin, account_user: admin_au, require_user_authorization: true
      ).perform
      expect(admin_history.pluck(:content).join(' ')).to include('Секретный слот')
    end

    it 'keeps quoted targets protected across an entire incoming patient burst followed by unquoted messages' do
      quoted = add_message(:outgoing, 'Свободный слот на завтра подтверждён на 16:45.')
      8.times do |idx|
        add_message(idx.even? ? :incoming : :outgoing, "Промежуточное сообщение #{idx + 1}")
      end
      add_message(:incoming, 'Вот это время подходит', content_attributes: { 'in_reply_to' => quoted.id })
      add_message(:incoming, 'Подтверждаю')

      built = described_class.new(account: account, conversation: conversation).perform
      quoted_entry = built.find { |entry| entry[:content].to_s.include?('16:45') }
      expect(quoted_entry).to be_present
      expect(quoted_entry[:protected]).to be(true)
    end
  end

  describe 'cross-inbox campaign and marketing broadcast filtering' do
    let(:contact) { create(:contact, account: account) }
    let(:other_inbox) { create(:inbox, account: account) }
    let(:admin) { create(:user, account: account, role: :administrator) }
    let(:admin_account_user) { account.account_users.find_by!(user_id: admin.id) }
    let(:other_conversation) { create(:conversation, account: account, inbox: other_inbox, contact: contact) }

    before do
      conversation.update!(contact: contact)
      thread = create(:communication_thread, account: account, contact: contact)
      create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
      create(:communication_thread_conversation, communication_thread: thread, conversation: other_conversation)
      conversation.association(:communication_thread_conversation).reset
      conversation.association(:communication_thread).reset
    end

    def built_contents
      described_class.new(
        account: account, conversation: conversation, user: admin, account_user: admin_account_user, require_user_authorization: true
      ).perform.pluck(:content)
    end

    it 'excludes cross-inbox outgoing campaign and marketing broadcasts while keeping normal cross-inbox and same-inbox messages' do
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Акция на маммолога (campaign_id)',
                       additional_attributes: { 'campaign_id' => 25, 'campaign_run_id' => 22,
                                                'template_params' => { 'name' => 'promo_mammologist', 'category' => 'MARKETING' } })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Рассылка с campaign_run_id', additional_attributes: { 'campaign_run_id' => 99 })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Маркетинговый шаблон в нижнем регистре',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_lower', 'category' => 'marketing' } })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Контентный campaign_id', content_attributes: { 'campaign_id' => 77 })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Категория кампании', additional_attributes: { 'campaign_category' => 'MARKETING' })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Напоминание о приёме (UTILITY)',
                       additional_attributes: { 'template_params' => { 'name' => 'appt_reminder', 'category' => 'UTILITY' } })
      null_attrs_msg = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                        message_type: :outgoing, content: 'Обычный ответ клиники без атрибутов')
      null_attrs_msg.update_columns(additional_attributes: nil, content_attributes: nil) # rubocop:disable Rails/SkipsModelValidations
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :incoming,
                       content: 'Сообщение пациента из соседнего инбокса')
      add_message(:outgoing, 'Скидка на чекап в этом инбоксе',
                  additional_attributes: { 'campaign_id' => 30, 'template_params' => { 'name' => 'same_promo', 'category' => 'MARKETING' } })
      add_message(:incoming, 'Нужен невролог')

      contents = built_contents

      expect(contents).not_to include(
        'Акция на маммолога (campaign_id)', 'Рассылка с campaign_run_id',
        'Маркетинговый шаблон в нижнем регистре', 'Контентный campaign_id', 'Категория кампании'
      )
      expect(contents).to include(
        'Напоминание о приёме (UTILITY)', 'Обычный ответ клиники без атрибутов',
        'Сообщение пациента из соседнего инбокса', 'Скидка на чекап в этом инбоксе', 'Нужен невролог'
      )
    end

    it 'filters cross-inbox broadcasts in SQL before applying HISTORY_MESSAGE_LIMIT so history slots are not wasted' do
      add_message(:incoming, 'Первое важное сообщение про невролога')
      Captain::Assistant::HISTORY_MESSAGE_LIMIT.times do |idx|
        create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                         content: "Кросс-инбокс рассылка #{idx}", additional_attributes: { 'campaign_id' => 100 + idx })
      end
      add_message(:incoming, 'Подскажите время к неврологу')

      contents = built_contents

      expect(contents).to eq(['Первое важное сообщение про невролога', 'Подскажите время к неврологу'])
    end

    it 'excludes catalog-only WhatsApp MARKETING templates while keeping UTILITY templates and huge-number JSON replies' do
      wa_channel = create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        validate_provider_config: false,
        sync_templates: false,
        message_templates: [
          {
            'name' => 'promo_sale', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED',
            'components' => [{ 'type' => 'BODY', 'text' => 'Скидка 40% на чекап' }]
          },
          {
            'name' => 'visit_reminder', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED',
            'components' => [{ 'type' => 'BODY', 'text' => 'Напоминаем о визите завтра' }]
          }
        ]
      )
      wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: contact)
      create(:communication_thread_conversation, communication_thread: conversation.communication_thread, conversation: wa_conv)

      # Historical row without category key
      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Историческая акция без category',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_sale', 'language' => 'ru' } })
      # Built via standard MessageBuilder without category in params
      Messages::MessageBuilder.new(
        admin, wa_conv,
        { content: 'Новая акция через MessageBuilder', template_params: { name: 'promo_sale', language: 'ru' } },
        skip_send_reply: true, skip_delivery_policy: true
      ).perform
      Messages::MessageBuilder.new(
        admin, wa_conv,
        { content: 'Утилити напоминание через MessageBuilder', template_params: { name: 'visit_reminder', language: 'ru' } },
        skip_send_reply: true, skip_delivery_policy: true
      ).perform
      huge_reply = create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                                    content: 'Обычный ответ с 1e131072')
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"n": 1e131072}'.to_json)}::json WHERE id = #{huge_reply.id}")
      add_message(:incoming, 'Во сколько приём?')

      contents = built_contents

      expect(contents).not_to include('Историческая акция без category', 'Новая акция через MessageBuilder')
      expect(contents).to include('Утилити напоминание через MessageBuilder', 'Обычный ответ с 1e131072', 'Во сколько приём?')
    end

    it 'keeps excluding delivered marketing after catalog updates and reads raw PG json objects safely' do
      wa_channel = create(
        :channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                           validate_provider_config: false, sync_templates: false, message_templates: []
      )
      wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: contact)
      create(:communication_thread_conversation, communication_thread: conversation.communication_thread, conversation: wa_conv)

      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Доставленная рассылка после очистки каталога',
                       additional_attributes: { 'template_params' => { 'name' => 'old_promo', 'language' => 'ru' } },
                       content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'marketing' } } })
      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Доставленный utility EN',
                       additional_attributes: { 'template_params' => { 'name' => 'old_promo', 'language' => 'en' } },
                       content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'utility' } } })
      raw_huge = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                  message_type: :outgoing, content: 'Сырой JSON с 1e131072')
      raw_int = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                 message_type: :outgoing, content: 'Сырой JSON с 42')
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}')}::json WHERE id = #{raw_huge.id}")
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 42}')}::json WHERE id = #{raw_int.id}")
      add_message(:incoming, 'Можно на завтра?')

      contents = built_contents

      expect(contents).not_to include('Доставленная рассылка после очистки каталога')
      expect(contents).to include('Доставленный utility EN', 'Сырой JSON с 1e131072', 'Сырой JSON с 42', 'Можно на завтра?')
    end

    it 'reads messages whose PostgreSQL additional_attributes holds 42, string, huge-number JSON string, or array without error' do
      conn = ActiveRecord::Base.connection
      ['42', '"plain text"', '"{\"metric\": 1e131072}"', '["a"]'].each_with_index do |raw_jsonb, idx|
        msg = add_message(:outgoing, "Ответ с нестандартным jsonb #{idx}")
        conn.execute("UPDATE messages SET additional_attributes = #{conn.quote(raw_jsonb)}::jsonb WHERE id = #{msg.id}")
      end
      add_message(:incoming, 'Спасибо')

      built = described_class.new(account: account, conversation: conversation).perform
      expect(built.pluck(:content)).to include(
        'Ответ с нестандартным jsonb 0', 'Ответ с нестандартным jsonb 1',
        'Ответ с нестандартным jsonb 2', 'Ответ с нестандартным jsonb 3', 'Спасибо'
      )
      expect { Captain::ReplySuggestion::BackgroundDraft.history_stamp(conversation) }.not_to raise_error
      expect { Captain::Conversation::ContextMemory.assemble(history: built, conversation: conversation) }.not_to raise_error
    end
  end
end
