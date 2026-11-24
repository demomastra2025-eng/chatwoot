require 'rails_helper'

RSpec.describe 'Conversation & CommunicationThread list last_reaction serialization', type: :request do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account, role: :administrator) }
  let(:channel) do
    create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud',
                              validate_provider_config: false, sync_templates: false)
  end
  let(:headers) { { api_access_token: user.access_token.token } }

  before do
    create(:inbox_member, inbox: channel.inbox, user: user)
  end

  it 'serializes last_reaction on GET /conversations without altering last_non_activity_message' do
    conv1_ci = create(:contact_inbox, inbox: channel.inbox, source_id: '15551110001')
    conv1 = create(:conversation, account: account, inbox: channel.inbox, contact: conv1_ci.contact, contact_inbox: conv1_ci)
    msg1 = create(:message, account: account, inbox: channel.inbox, conversation: conv1,
                            message_type: :outgoing, source_id: 'wamid.list.1', content: 'Счёт выставлен',
                            created_at: Time.zone.at(1_700_000_000))
    Whatsapp::IncomingMessageMutationService.new(
      inbox: channel.inbox,
      message: {
        id: 'wamid.list.react.1', from: '15551110001', timestamp: '1700000050',
        type: 'reaction', reaction: { message_id: msg1.source_id, emoji: '❤️' }
      },
      outgoing_echo: false
    ).perform

    get "/api/v1/accounts/#{account.id}/conversations", headers: headers, as: :json
    expect(response).to have_http_status(:success)

    item = response.parsed_body.dig('data', 'payload').find { |c| c['id'] == conv1.display_id }
    expect(item['last_non_activity_message']['content']).to eq('Счёт выставлен')
    expect(item['last_reaction']).to include(
      'emoji' => '❤️',
      'is_outgoing' => false,
      'target_preview' => 'Счёт выставлен'
    )
  end

  it 'adds zero extra SQL queries on GET /conversations when conversations have active reactions' do
    pairs = Array.new(4) do |idx|
      ci = create(:contact_inbox, inbox: channel.inbox, source_id: "1555111009#{idx}")
      conv = create(:conversation, account: account, inbox: channel.inbox, contact: ci.contact, contact_inbox: ci)
      msg = create(:message, account: account, inbox: channel.inbox, conversation: conv,
                             message_type: :outgoing, source_id: "wamid.extra.#{idx}", content: "Msg #{idx}",
                             created_at: Time.zone.at(1_700_000_000))
      [ci, msg]
    end
    get "/api/v1/accounts/#{account.id}/conversations", headers: headers, as: :json # warm up caches

    queries_without_reactions = []
    sub1 = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, data|
      queries_without_reactions << data[:sql] unless data[:name] == 'SCHEMA' || data[:sql].include?('SAVEPOINT')
    end
    get "/api/v1/accounts/#{account.id}/conversations", headers: headers, as: :json
    ActiveSupport::Notifications.unsubscribe(sub1)

    pairs.each_with_index do |(ci, msg), idx|
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: "wamid.extra.react.#{idx}", from: ci.source_id, timestamp: '1700000060',
          type: 'reaction', reaction: { message_id: msg.source_id, emoji: '👍' }
        },
        outgoing_echo: false
      ).perform
    end

    queries_with_reactions = []
    sub2 = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, data|
      queries_with_reactions << data[:sql] unless data[:name] == 'SCHEMA' || data[:sql].include?('SAVEPOINT')
    end
    get "/api/v1/accounts/#{account.id}/conversations", headers: headers, as: :json
    ActiveSupport::Notifications.unsubscribe(sub2)

    expect(queries_with_reactions.size).to eq(queries_without_reactions.size)
  end

  it 'adds zero extra SQL queries on GET /communication_threads when threads have active reactions' do
    account.enable_features!('communication_threads')
    pairs = Array.new(4) do |idx|
      contact = create(:contact, account: account)
      ci = create(:contact_inbox, inbox: channel.inbox, contact: contact, source_id: "1555333009#{idx}")
      conv = create(:conversation, account: account, inbox: channel.inbox, contact: contact, contact_inbox: ci)
      msg = create(:message, account: account, inbox: channel.inbox, conversation: conv,
                             message_type: :outgoing, source_id: "wamid.th.sql.#{idx}", content: "Thread msg #{idx}",
                             created_at: Time.zone.at(1_700_000_000))
      [ci, msg]
    end
    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json # warm up caches

    queries_without_reactions = []
    sub1 = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, data|
      queries_without_reactions << data[:sql] unless data[:name] == 'SCHEMA' || data[:sql].include?('SAVEPOINT')
    end
    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    ActiveSupport::Notifications.unsubscribe(sub1)

    pairs.each_with_index do |(ci, msg), idx|
      Whatsapp::IncomingMessageMutationService.new(
        inbox: channel.inbox,
        message: {
          id: "wamid.th.sql.react.#{idx}", from: ci.source_id, timestamp: '1700000060',
          type: 'reaction', reaction: { message_id: msg.source_id, emoji: '👍' }
        },
        outgoing_echo: false
      ).perform
    end

    queries_with_reactions = []
    sub2 = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, data|
      queries_with_reactions << data[:sql] unless data[:name] == 'SCHEMA' || data[:sql].include?('SAVEPOINT')
    end
    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    ActiveSupport::Notifications.unsubscribe(sub2)

    payload = response.parsed_body.dig('data', 'payload')
    expect(payload.count { |item| item.dig('last_reaction', 'emoji') == '👍' }).to eq(4)
    expect(queries_with_reactions.size).to eq(queries_without_reactions.size)
  end

  it 'handles cross-channel reactions both after an older sibling message and before a newer sibling message (including same-second)' do
    account.enable_features!('communication_threads')
    tg_channel = create(:channel_telegram, account: account)
    create(:inbox_member, inbox: tg_channel.inbox, user: user)

    contact = create(:contact, account: account)
    wa_ci = create(:contact_inbox, inbox: channel.inbox, contact: contact, source_id: '15552223333')
    tg_ci = create(:contact_inbox, inbox: tg_channel.inbox, contact: contact, source_id: '887766')
    wa_conv = create(:conversation, account: account, inbox: channel.inbox, contact: contact, contact_inbox: wa_ci)
    tg_conv = create(:conversation, account: account, inbox: tg_channel.inbox, contact: contact, contact_inbox: tg_ci)

    wa_msg = create(:message, account: account, inbox: channel.inbox, conversation: wa_conv,
                              message_type: :outgoing, source_id: 'wamid.th.1', content: 'WA offer',
                              created_at: Time.zone.at(1_700_000_100))
    create(:message, account: account, inbox: tg_channel.inbox, conversation: tg_conv,
                     message_type: :incoming, source_id: '899', content: 'Earlier TG msg with higher ID',
                     created_at: Time.zone.at(1_700_000_150))

    Whatsapp::IncomingMessageMutationService.new(
      inbox: channel.inbox,
      message: {
        id: 'wamid.th.react.1', from: '15552223333', timestamp: '1700000200',
        type: 'reaction', reaction: { message_id: wa_msg.source_id, emoji: '🔥' }
      },
      outgoing_echo: false
    ).perform

    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    thread_item = response.parsed_body.dig('data', 'payload').find { |t| t['contact_id'] == contact.id }
    expect(thread_item['last_reaction']).to include('emoji' => '🔥', 'target_preview' => 'WA offer')

    # Same-second message BEFORE reaction on sibling channel -> reaction stamped with thread watermark wins
    create(:message, account: account, inbox: tg_channel.inbox, conversation: tg_conv,
                     message_type: :incoming, source_id: '900', content: 'Same-sec TG before react',
                     created_at: Time.zone.at(1_700_000_250))
    Whatsapp::IncomingMessageMutationService.new(
      inbox: channel.inbox,
      message: {
        id: 'wamid.th.react.2', from: '15552223333', timestamp: '1700000250',
        type: 'reaction', reaction: { message_id: wa_msg.source_id, emoji: '❤️' }
      },
      outgoing_echo: false
    ).perform

    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    expect(response.parsed_body.dig('data', 'payload').find { |t| t['contact_id'] == contact.id }['last_reaction']).to include('emoji' => '❤️')

    # Same-second message AFTER reaction on sibling channel -> message supersedes reaction
    create(:message, account: account, inbox: tg_channel.inbox, conversation: tg_conv,
                     message_type: :incoming, source_id: '901', content: 'Same-sec TG after react',
                     created_at: Time.zone.at(1_700_000_250))

    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    thread_item_after = response.parsed_body.dig('data', 'payload').find { |t| t['contact_id'] == contact.id }
    expect(thread_item_after['last_non_activity_message']['content']).to eq('Same-sec TG after react')
    expect(thread_item_after['last_reaction']).to be_nil
  end
end
