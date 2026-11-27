# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OutboundStaticPrefixRedactor do
  let(:account) { create(:account) }
  let(:clinic_system_prompt) do
    <<~PROMPT.strip
      # Clinic instructions
      Клиника МО «Әлия», адрес: проспект Алии Молдагуловой, 12 и ул. Рыскулова, 45.
      Телефоны регистратуры: +7 701 758 55 21, +7 707 758 55 21.
      Случайно вставленный ИИН администратора: 940720300129, ИИН: 900101300123.
    PROMPT
  end
  let(:multi_turn_payload) do
    {
      model: 'openai/gpt-6-luna',
      messages: [
        { role: 'developer', content: clinic_system_prompt },
        { role: 'developer', content: "# Patient\nИванов Иван Иванович, +7 701 222 33 44, ИИН 940720300129" },
        { role: 'user', content: 'Здравствуйте, меня зовут Петров Сергей, мой номер +7 705 111 22 33, ИИН 900101300123' },
        { role: 'assistant', content: 'Записали Петров Сергей на приём.' },
        { role: 'tool', tool_call_id: 'call_1', content: '{"messages":[{"role":"system","content":"Пациент Петров Сергей +7 705 111 22 33"}]}' }
      ]
    }
  end

  def with_conversation_redaction(scope_id:, &)
    Captain::ShadowTraining::DataScope.with_redaction do
      Llm::IinTokenVault.with_scope(account_id: account.id, scope_id: scope_id) do
        Llm::PiiSessionPseudonymizer.with_scope(account_id: account.id, scope_id: scope_id, &)
      end
    end
  end

  def redact_opted_in(scope_id:, payload:)
    with_conversation_redaction(scope_id: scope_id) do
      Llm::OutboundIinRedactor.with_static_system_prefix do
        Llm::OutboundIinRedactor.redact_payload(payload)
      end
    end
  end

  it 'keeps opted-in messages[0] byte-identical across conversations while stripping IINs statically' do
    redacted_conv1 = redact_opted_in(scope_id: 'conv:1', payload: multi_turn_payload)
    redacted_conv2 = redact_opted_in(scope_id: 'conv:2', payload: multi_turn_payload)

    expect(redacted_conv1[:messages][0][:content]).to eq(redacted_conv2[:messages][0][:content])
    expect(redacted_conv1[:messages][0][:content]).to include(
      'проспект Алии Молдагуловой',
      'ул. Рыскулова',
      '+7 701 758 55 21',
      '+7 707 758 55 21',
      '[IIN_REDACTED]'
    )
    expect(redacted_conv1[:messages][0][:content]).not_to include('940720300129', '900101300123', '[PII_', '[IIN_TOKEN_')
  end

  it 'still applies full conversation-scoped redaction to messages[1..], including developer and nested tool payloads' do
    redacted_conv1 = redact_opted_in(scope_id: 'conv:1', payload: multi_turn_payload)
    redacted_conv2 = redact_opted_in(scope_id: 'conv:2', payload: multi_turn_payload)

    expect(redacted_conv1[:messages][1][:content]).not_to include('+7 701 222 33 44', '940720300129')
    expect(redacted_conv1[:messages][1][:content]).to include('[PII_PHONE_', '[IIN_TOKEN_')
    expect(redacted_conv1[:messages][1][:content]).not_to eq(redacted_conv2[:messages][1][:content])

    expect(redacted_conv1[:messages][2][:content]).not_to include('+7 705 111 22 33', '900101300123')
    expect(redacted_conv1[:messages][2][:content]).to include('[PII_PHONE_', '[IIN_TOKEN_')
    expect(redacted_conv1[:messages][2][:content]).not_to eq(redacted_conv2[:messages][2][:content])
    expect(redacted_conv1[:messages][4][:content]).to include('[PII_PHONE_').and(satisfy { |s| s.exclude?('+7 705 111 22 33') })
  end

  it 'keeps full default conversation-scoped redaction on messages[0] when static_system_prefix is NOT opted in' do
    payload = {
      model: 'openai/gpt-6-luna',
      messages: [
        { role: 'system', content: clinic_system_prompt },
        { role: 'user', content: 'Привет' }
      ]
    }

    redacted_conv1 = with_conversation_redaction(scope_id: 'conv:1') do
      Llm::OutboundIinRedactor.redact_payload(payload)
    end
    redacted_conv2 = with_conversation_redaction(scope_id: 'conv:2') do
      Llm::OutboundIinRedactor.redact_payload(payload)
    end

    expect(redacted_conv1[:messages][0][:content]).not_to include('+7 701 758 55 21', '940720300129')
    expect(redacted_conv1[:messages][0][:content]).to include('[PII_PHONE_', '[IIN_TOKEN_')
    expect(redacted_conv1[:messages][0][:content]).not_to eq(redacted_conv2[:messages][0][:content])
  end

  it 'supports array content parts in opted-in static messages[0] and still redacts response_text via redact_text' do
    payload = {
      'messages' => [
        {
          'role' => 'system',
          'content' => [{ 'type' => 'text', 'text' => 'Адрес: ул. Рыскулова, тел +7 701 758 55 21, ИИН 940720300129' }]
        },
        { 'role' => 'user', 'content' => 'Тел +7 705 999 88 77' }
      ]
    }

    redacted, response_redacted = with_conversation_redaction(scope_id: 'conv:9') do
      Llm::OutboundIinRedactor.with_static_system_prefix do
        [
          Llm::OutboundIinRedactor.redact_payload(payload),
          Llm::OutboundIinRedactor.redact_text('Пациент с телефоном +7 705 999 88 77 и ИИН 940720300129')
        ]
      end
    end

    expect(redacted['messages'][0]['content'][0]['text']).to eq('Адрес: ул. Рыскулова, тел +7 701 758 55 21, ИИН [IIN_REDACTED]')
    expect(redacted['messages'][1]['content']).to include('[PII_PHONE_')
    expect(response_redacted).to include('[PII_PHONE_', '[IIN_TOKEN_')
    expect(response_redacted).not_to include('+7 705 999 88 77', '940720300129')
  end

  it 'works seamlessly outside ShadowTraining::DataScope under global DPA redaction' do
    expect(Captain::ShadowTraining::DataScope).not_to be_active
    expect(Llm::OutboundIinRedactor.redaction_enabled?).to be(true)

    redacted = Llm::OutboundIinRedactor.with_static_system_prefix do
      Llm::OutboundIinRedactor.redact_payload(multi_turn_payload)
    end

    expect(redacted[:messages][0][:content]).to include('проспект Алии Молдагуловой', '+7 701 758 55 21', '[IIN_REDACTED]')
    expect(redacted[:messages][0][:content]).not_to include('940720300129', '900101300123')
    expect(redacted[:messages][2][:content]).to include('[ТЕЛЕФОН СКРЫТ]', '[ИИН СКРЫТ]')
    expect(redacted[:messages][2][:content]).not_to include('+7 705 111 22 33', '900101300123')
  end

  it 'preserves exact traversal depth semantics for root vs messages[1..] and skips data+format binary media in static prefix' do
    payload = {
      model: 'openai/gpt-6-luna',
      operator_agent_aor: 'sip:101@pbx.local',
      messages: [
        {
          role: 'system',
          content: [{ type: 'input_audio', data: '940720300129000000', format: 'wav' }]
        },
        {
          role: 'developer',
          operator_agent_aor: 'sip:user+77051112233@pbx.local',
          content: 'Номер +7 705 111 22 33'
        },
        {
          role: 'custom_meta',
          operator_agent_aor: 'sip:user+77051112233@pbx.local'
        }
      ]
    }

    redacted = redact_opted_in(scope_id: 'conv:depth', payload: payload)

    expect(redacted[:operator_agent_aor]).to eq('sip:101@pbx.local')
    expect(redacted[:messages][0][:content][0][:data]).to eq('940720300129000000')
    expect(redacted[:messages][1][:operator_agent_aor]).not_to include('77051112233')
    expect(redacted[:messages][2][:operator_agent_aor]).not_to include('77051112233')
  end
end
