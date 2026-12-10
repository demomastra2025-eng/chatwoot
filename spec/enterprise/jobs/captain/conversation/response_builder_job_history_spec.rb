require 'rails_helper'

RSpec.describe Captain::Conversation::ResponseBuilderJob, type: :job do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:assistant) { create(:captain_assistant, account: account) }

  def history
    job = described_class.new
    job.instance_variable_set(:@conversation, conversation)
    job.instance_variable_set(:@input_assistant, assistant)
    job.send(:collect_previous_messages)
  end

  it 'keeps the latest incoming message and its quoted message beyond the 40-message and text budgets' do
    quoted = create(:message, account: account, inbox: inbox, conversation: conversation,
                              message_type: :outgoing, content: 'Original quoted answer')
    42.times do |index|
      create(:message, account: account, inbox: inbox, conversation: conversation,
                       message_type: :incoming, content: "Older message #{index} #{'x' * 500}")
    end
    latest = create(:message, account: account, inbox: inbox, conversation: conversation,
                              message_type: :incoming, content: 'Latest customer question')
    latest.update!(content_attributes: { 'in_reply_to' => quoted.id })

    contents = history.map { |entry| entry[:content] }

    expect(contents).to include('Original quoted answer', 'Latest customer question')
    expect(contents.size).to be <= 41
    expect(contents.join.bytesize).to be <= Captain::Conversation::HistoryBudget::MAX_TEXT_BYTES
  end

  # A transcription of a lab page is 2-5 KB. Before the images were described by text only, an image was one line or an image part.
  context 'with images whose descriptions are long' do
    let(:long_text) { ('Гемоглобин 134 г/л, эритроциты 4,98 x10^12/л, лейкоциты 6,2. ' * 58).strip }

    def customer_message(content, description: nil)
      message = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: content)
      message.attachments.create!(
        account_id: account.id, file_type: :image, external_url: 'https://files.example.org/m/1',
        meta: { 'image_recognition_description' => description }
      )
      message
    end

    def texts(entry)
      Array(entry[:content]).map { |part| part.is_a?(Hash) ? part[:text] : part }
    end

    before do
      6.times do |index|
        create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming,
                         content: "Dialogue #{index} #{'d' * 2_000}")
      end
      3.times { |index| customer_message("Photo #{index}", description: "#{index} #{long_text}") }
    end

    it 'keeps all the dialogue and the words of the customer next to the images' do
      all_text = history.flat_map { |entry| texts(entry) }.join(' | ')

      6.times { |index| expect(all_text).to include("Dialogue #{index} ") }
      3.times { |index| expect(all_text).to include("Photo #{index}") }
    end

    it 'gives the newest image its whole text, an older one what is left, and the oldest a note that its text is left out' do
      images = history.last(3).map { |entry| texts(entry).grep(/\AImage attachment/).join }

      expect(images.last).to end_with("2 #{long_text}")
      expect(images[1]).to end_with(Captain::Conversation::HistoryBudget::IMAGE_CUT_MARK)
      expect(images.first).to eq(Captain::ImageReading::Prompt::IMAGE_LEFT_OUT)
    end

    it 'spends no more on the text of images than the budget of the images' do
      label = Captain::ImageReading::Prompt.agent_text('').bytesize
      lines = history.flat_map { |entry| texts(entry) }.grep(/\AImage attachment \(automatic/)
      spent = lines.sum { |line| line.bytesize - label }

      expect(lines.size).to eq(2)
      expect(spent).to be <= Captain::Conversation::HistoryBudget::MAX_IMAGE_BYTES
    end
  end

  context 'with cross-inbox campaign and marketing broadcasts in a shared thread' do
    let(:contact) { create(:contact, account: account) }
    let(:other_inbox) { create(:inbox, account: account) }
    let(:other_conversation) { create(:conversation, account: account, inbox: other_inbox, contact: contact) }

    before do
      conversation.update!(contact: contact)
      thread = create(:communication_thread, account: account, contact: contact)
      create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
      create(:communication_thread_conversation, communication_thread: thread, conversation: other_conversation)
      conversation.association(:communication_thread_conversation).reset
      conversation.association(:communication_thread).reset
    end

    it 'excludes cross-inbox campaign/marketing broadcasts while preserving same-inbox broadcasts and normal cross-inbox replies' do
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Маммолог со скидкой 30%',
                       additional_attributes: { 'campaign_id' => 25, 'campaign_run_id' => 22,
                                                'template_params' => { 'name' => 'mammologist_promo', 'category' => 'MARKETING' } })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Promo lowercase marketing',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_lc', 'category' => 'marketing' } })
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                       content: 'Cross-inbox utility reminder',
                       additional_attributes: { 'template_params' => { 'name' => 'reminder', 'category' => 'UTILITY' } })
      null_msg = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                  message_type: :outgoing, content: 'Cross-inbox human reply with NULL attrs')
      null_msg.update_columns(additional_attributes: nil, content_attributes: nil) # rubocop:disable Rails/SkipsModelValidations
      create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :incoming,
                       content: 'Patient note in other inbox')
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :outgoing,
                       content: 'Same-inbox marketing promo',
                       additional_attributes: { 'campaign_id' => 44, 'template_params' => { 'name' => 'local_promo', 'category' => 'MARKETING' } })
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming,
                       content: 'Запишите к неврологу')

      contents = history.pluck(:content)

      expect(contents).not_to include('Маммолог со скидкой 30%', 'Promo lowercase marketing')
      expect(contents).to include(
        'Cross-inbox utility reminder', 'Cross-inbox human reply with NULL attrs',
        'Patient note in other inbox', 'Same-inbox marketing promo', 'Запишите к неврологу'
      )
    end

    it 'leaves ControlService.messages_scope and human_response_after? unaffected for cross-inbox takeover detection' do
      inbound = create(:message, account: account, inbox: inbox, conversation: conversation,
                                 message_type: :incoming, content: 'Здравствуйте, нужен невролог')
      promo = create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                               content: 'Рассылка про маммолога', additional_attributes: { 'campaign_id' => 25 })
      staff_reply = create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                                     sender: create(:user, account: account), content: 'Оператор ответил в соседнем канале')

      expect(Captain::Conversation::ControlService.messages_scope(conversation).pluck(:id)).to include(inbound.id, promo.id, staff_reply.id)
      expect(Captain::Conversation::ControlService.human_response_after?(conversation, inbound.id)).to be(true)
    end

    it 'filters catalog-only WhatsApp MARKETING templates and preserves UTILITY and 1e131072 JSON replies' do
      wa_channel = create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        validate_provider_config: false,
        sync_templates: false,
        message_templates: [
          { 'name' => 'promo_only_catalog', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' },
          { 'name' => 'utility_only_catalog', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' }
        ]
      )
      wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: contact)
      create(:communication_thread_conversation, communication_thread: conversation.communication_thread, conversation: wa_conv)

      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Catalog marketing promo',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_only_catalog', 'language' => 'ru' } })
      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Catalog utility notice',
                       additional_attributes: { 'template_params' => { 'name' => 'utility_only_catalog', 'language' => 'ru' } })
      huge_reply = create(:message, account: account, inbox: other_inbox, conversation: other_conversation, message_type: :outgoing,
                                    content: 'Cross-inbox reply with 1e131072')
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"n": 1e131072}'.to_json)}::json WHERE id = #{huge_reply.id}")
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming,
                       content: 'Подскажите цену УЗИ')

      contents = history.pluck(:content)

      expect(contents).not_to include('Catalog marketing promo')
      expect(contents).to include('Catalog utility notice', 'Cross-inbox reply with 1e131072', 'Подскажите цену УЗИ')
    end

    it 'excludes delivered whatsapp_delivery marketing after catalog changes to UTILITY and reads raw PG json objects' do
      wa_channel = create(
        :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                           message_templates: [{ 'name' => 'promo_old', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' }]
      )
      wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: contact)
      create(:communication_thread_conversation, communication_thread: conversation.communication_thread, conversation: wa_conv)

      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Delivered marketing after catalog changed to utility',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_old', 'language' => 'ru' } },
                       content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'marketing' } } })
      create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                       content: 'Delivered utility notice',
                       additional_attributes: { 'template_params' => { 'name' => 'promo_old', 'language' => 'en' } },
                       content_attributes: { 'whatsapp_delivery' => { 'pricing' => { 'category' => 'utility' } } })
      raw_huge = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                  message_type: :outgoing, content: 'Raw JSON object 1e131072')
      raw_int = create(:message, account: account, inbox: other_inbox, conversation: other_conversation,
                                 message_type: :outgoing, content: 'Raw JSON object 42')
      conn = ActiveRecord::Base.connection
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}')}::json WHERE id = #{raw_huge.id}")
      conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 42}')}::json WHERE id = #{raw_int.id}")
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: 'Сколько стоит?')

      contents = history.pluck(:content)

      expect(contents).not_to include('Delivered marketing after catalog changed to utility')
      expect(contents).to include('Delivered utility notice', 'Raw JSON object 1e131072', 'Raw JSON object 42', 'Сколько стоит?')
    end
  end

  it 'preloads conversation on history messages before syncing customer profile (R5 M4)' do
    create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming,
                     content: 'Предпочитаю филиал на Абая')
    observed_loaded = nil
    allow(Captain::Memory::CustomerProfileStore).to receive(:sync_from_messages!) do |_contact, messages:, **_kw|
      observed_loaded = messages.all? { |msg| msg.association(:conversation).loaded? }
      {}
    end

    history
    expect(observed_loaded).to be(true)
  end
end
