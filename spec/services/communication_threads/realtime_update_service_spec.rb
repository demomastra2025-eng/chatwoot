require 'rails_helper'

RSpec.describe CommunicationThreads::RealtimeUpdateService do
  describe '#perform' do
    def expect_hidden_recipient_excluded(members, payload, hidden_user:, hidden_conversation:)
      expect(members).not_to include(hidden_user.pubsub_token)
      expect(payload[:conversation_ids]).not_to include(hidden_conversation.display_id)
    end

    it 'broadcasts the same shared unread state to each authorized operator' do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      inbox = create(:inbox, account: account)
      first_user = create(:user, account: account, role: :agent)
      second_user = create(:user, account: account, role: :agent)
      create(:inbox_member, inbox: inbox, user: first_user)
      create(:inbox_member, inbox: inbox, user: second_user)
      conversation = create(:conversation, account: account, inbox: inbox, agent_last_seen_at: 1.hour.ago)
      message = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        message_type: :incoming,
        created_at: 5.minutes.ago
      )
      create(
        :conversation_user_read_state,
        account: account,
        conversation: conversation,
        user: first_user,
        last_seen_at: Time.current
      )
      create(
        :conversation_user_read_state,
        account: account,
        conversation: conversation,
        user: second_user,
        last_seen_at: 1.hour.ago
      )
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }
      expect(Scheduling::AppointmentDialogStatusContextBuilder).to receive(:new).once.and_call_original

      described_class.new(
        communication_thread_id: conversation.reload.communication_thread.id,
        source_conversation_id: conversation.id,
        source_event: 'message.created',
        message_id: message.id
      ).perform

      thread_broadcasts = broadcasts.select { |_members, event, _payload| event == 'communication_thread.updated' }
      expect(thread_broadcasts.size).to eq(1)
      members, _event, payload = thread_broadcasts.first
      expect(members).to contain_exactly(first_user.pubsub_token, second_user.pubsub_token)
      expect(payload).to include(unread_count: 1)
      expect(payload.fetch(:channels).first).to include(unread_count: 1)
    end

    describe 'labels' do
      let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
      let(:contact) { create(:contact, account: account) }
      let(:user) { create(:user, account: account, role: :agent) }
      let(:inbox) { create(:inbox, account: account) }
      let!(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
      let!(:hidden_conversation) { create(:conversation, account: account, contact: contact) }
      let(:broadcasts) { [] }

      before do
        create(:inbox_member, inbox: inbox, user: user)
        InboxMember.where(user: user, inbox: hidden_conversation.inbox).delete_all
        contact.update_labels(%w[card_only shared])
        conversation.update_labels(%w[shared channel])
        hidden_conversation.update_labels(%w[hidden_channel])
        allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }
      end

      def thread_payload
        described_class.new(
          communication_thread_id: conversation.reload.communication_thread.id,
          source_conversation_id: conversation.id,
          source_event: 'conversation.updated'
        ).perform
        agent_broadcast = broadcasts.find do |members, event, _payload|
          event == 'communication_thread.updated' && members.include?(user.pubsub_token)
        end
        agent_broadcast.last
      end

      it 'carries the labels of the contact card as well as those of the channels, so a live update never drops a card label' do
        expect(thread_payload[:labels]).to eq(%w[card_only shared channel])
      end

      it 'leaves out the labels of channels the recipient cannot open' do
        expect(thread_payload[:labels]).not_to include('hidden_channel')
      end
    end

    it 'broadcasts the earliest snooze time among the snoozed channels' do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      contact = create(:contact, account: account)
      first_inbox = create(:inbox, account: account)
      second_inbox = create(:inbox, account: account)
      user = create(:user, account: account, role: :agent)
      [first_inbox, second_inbox].each { |inbox| create(:inbox_member, inbox: inbox, user: user) }
      woken_first = 1.day.from_now.change(usec: 0)
      first = create(:conversation, account: account, contact: contact, inbox: first_inbox)
      second = create(:conversation, account: account, contact: contact, inbox: second_inbox)
      first.update!(status: :snoozed, snoozed_until: 3.days.from_now.change(usec: 0))
      second.update!(status: :snoozed, snoozed_until: woken_first)
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }

      described_class.new(
        communication_thread_id: first.reload.communication_thread.id,
        source_conversation_id: first.id,
        source_event: 'conversation.updated'
      ).perform

      _members, _event, payload = broadcasts.find do |members, event, _payload|
        event == 'communication_thread.updated' && members.include?(user.pubsub_token)
      end
      expect(payload[:snoozed_until]).to eq(woken_first)
    end

    it 'does not broadcast a source conversation hidden by a custom role' do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      inbox = create(:inbox, account: account)
      custom_role = create(:custom_role, account: account, permissions: [])
      restricted_user = create(:user, account: account, role: :agent)
      restricted_user.account_users.find_by(account: account).update!(custom_role: custom_role)
      create(:inbox_member, inbox: inbox, user: restricted_user)
      conversation = create(:conversation, account: account, inbox: inbox)
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }

      described_class.new(
        communication_thread_id: conversation.reload.communication_thread.id,
        source_conversation_id: conversation.id,
        source_event: 'conversation.updated'
      ).perform

      expect(broadcasts.none? { |members, _event, _payload| members.include?(restricted_user.pubsub_token) }).to be(true)
    end

    it 'broadcasts to authorized team members with only their visible linked channels' do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      contact = create(:contact, account: account)
      source_inbox = create(:inbox, account: account)
      hidden_inbox = create(:inbox, account: account)
      source_team = create(:team, account: account)
      hidden_team = create(:team, account: account)
      team_user = create(:user, account: account, role: :agent)
      hidden_inbox_user = create(:user, account: account, role: :agent)
      create(:team_member, team: source_team, user: team_user)
      create(:inbox_member, inbox: hidden_inbox, user: hidden_inbox_user)
      [source_inbox, hidden_inbox].each do |target_inbox|
        target_inbox.inbox_members.where(user: team_user).destroy_all
      end
      source_inbox.inbox_members.where(user: hidden_inbox_user).destroy_all

      source_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: source_inbox,
        team: source_team
      )
      hidden_conversation = create(
        :conversation,
        account: account,
        contact: contact,
        inbox: hidden_inbox,
        team: hidden_team
      )
      thread = source_conversation.reload.communication_thread
      expect(hidden_conversation.reload.communication_thread).to eq(thread)
      expect(team_user.inboxes).not_to include(source_inbox)
      user_context = {
        user: team_user,
        account: account,
        account_user: team_user.account_users.find_by!(account: account)
      }
      expect(ConversationPolicy.new(user_context, source_conversation).show?).to be(true)

      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }

      described_class.new(
        communication_thread_id: thread.id,
        source_conversation_id: source_conversation.id,
        source_event: 'conversation.read'
      ).perform

      thread_broadcasts = broadcasts.select { |_members, event, _payload| event == 'communication_thread.updated' }
      expect(thread_broadcasts.size).to eq(1)
      members, _event, payload = thread_broadcasts.first
      expect(members).to contain_exactly(team_user.pubsub_token)
      expect(payload[:conversation_ids]).to contain_exactly(source_conversation.display_id)
      channel_conversation_ids = payload.fetch(:channels).map { |channel| channel[:conversation_id] }
      expect(channel_conversation_ids).to contain_exactly(source_conversation.display_id)
      expect_hidden_recipient_excluded(
        members, payload, hidden_user: hidden_inbox_user, hidden_conversation: hidden_conversation
      )
    end

    context 'when one person is reachable on two channels' do
      let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
      let(:agent) { create(:user, account: account, role: :agent) }
      let(:contact) { create(:contact, :with_avatar, account: account, name: 'Arman') }
      let(:telegram_inbox) { create(:inbox, account: account) }
      let(:whatsapp_inbox) { create(:inbox, account: account) }
      let(:telegram_contact_inbox) { create(:contact_inbox, contact: contact, inbox: telegram_inbox) }
      let(:whatsapp_contact_inbox) { create(:contact_inbox, contact: contact, inbox: whatsapp_inbox) }
      let(:telegram_conversation) do
        create(:conversation, account: account, contact: contact, inbox: telegram_inbox, contact_inbox: telegram_contact_inbox)
      end
      let(:whatsapp_conversation) do
        create(:conversation, account: account, contact: contact, inbox: whatsapp_inbox, contact_inbox: whatsapp_contact_inbox)
      end
      let(:broadcasts) { [] }

      before do
        create(:inbox_member, inbox: telegram_inbox, user: agent)
        create(:inbox_member, inbox: whatsapp_inbox, user: agent)
        create(
          :contact_channel_profile,
          contact: contact, contact_inbox: telegram_contact_inbox, inbox: telegram_inbox,
          provider: 'telegram_personal',
          display_name: 'Arman Telegram', avatar_url: 'https://cdn.example.com/tg-avatar.jpg'
        )
        create(
          :contact_channel_profile,
          contact: contact, contact_inbox: whatsapp_contact_inbox, inbox: whatsapp_inbox,
          provider: 'whatsapp_web',
          display_name: 'Akhan WhatsApp', avatar_url: nil
        )
        telegram_conversation
        whatsapp_conversation
        allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }
      end

      def thread_payload_for(conversation)
        broadcasts.clear
        described_class.new(
          communication_thread_id: telegram_conversation.reload.communication_thread.id,
          source_conversation_id: conversation.id,
          source_event: 'message.created'
        ).perform
        broadcasts.find { |_members, event, _payload| event == 'communication_thread.updated' }.last
      end

      it 'sends the same name and avatar from a Telegram event and from a WhatsApp event' do
        expect(whatsapp_conversation.reload.communication_thread).to eq(telegram_conversation.reload.communication_thread)

        from_telegram = thread_payload_for(telegram_conversation)
        from_whatsapp = thread_payload_for(whatsapp_conversation)

        expect(from_telegram[:contact_inbox_id]).not_to eq(from_whatsapp[:contact_inbox_id])
        telegram_sender = from_telegram.dig(:meta, :sender)
        whatsapp_sender = from_whatsapp.dig(:meta, :sender)
        expect(telegram_sender.slice(:id, :name, :thumbnail)).to eq(whatsapp_sender.slice(:id, :name, :thumbnail))
        expect(telegram_sender[:name]).to eq('Arman')
        expect(telegram_sender[:thumbnail]).to eq(contact.reload.resolved_avatar_url)
        expect(telegram_sender[:thumbnail]).to eq(contact.contact_avatar_url)
        expect(telegram_sender[:thumbnail]).to be_present
      end

      it 'keeps each channel profile in channels instead of the person sender' do
        payload = thread_payload_for(telegram_conversation)

        expect(payload.dig(:meta, :sender)).not_to have_key(:channel_profile)
        profiles = payload.fetch(:channels).to_h { |channel| [channel[:contact_inbox_id], channel[:channel_profile]] }
        expect(profiles.fetch(telegram_contact_inbox.id)).to include(display_name: 'Arman Telegram')
        expect(profiles.fetch(whatsapp_contact_inbox.id)).to include(display_name: 'Akhan WhatsApp')
      end

      it 'keeps the chosen avatar source for events from either channel' do
        contact.update!(
          additional_attributes: contact.merge_display_source(
            additional_attributes: contact.additional_attributes,
            key: Contact::PRIMARY_AVATAR_SOURCE_KEY,
            source: contact.display_source_for_contact_inbox(telegram_contact_inbox)
          )
        )

        thumbnails = [telegram_conversation, whatsapp_conversation].map do |conversation|
          thread_payload_for(conversation).dig(:meta, :sender, :thumbnail)
        end

        expect(thumbnails).to eq(['https://cdn.example.com/tg-avatar.jpg'] * 2)
      end
    end

    # One person, one status: the live update carries the status of the thread (the most urgent status of the channels), which
    # is what the dashboard shows in the header and matches the tabs with, never the status of the conversation that fired it.
    it 'carries the status of the person, not the status of the channel that fired the update', :aggregate_failures do
      account = create(:account).tap { |record| record.enable_features!('communication_threads') }
      contact = create(:contact, account: account)
      agent = create(:user, account: account, role: :agent)
      conversations = %w[resolved open snoozed].map do |status|
        inbox = create(:inbox, account: account)
        create(:inbox_member, inbox: inbox, user: agent)
        create(:conversation, account: account, contact: contact, inbox: inbox, status: :resolved,
                              contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox)).tap do |conversation|
          conversation.update_columns(status: Conversation.statuses.fetch(status)) # rubocop:disable Rails/SkipsModelValidations
        end
      end
      thread = Conversations::CommunicationThreadResolver.new(
        conversation: conversations.first.reload, enforce_single_open_dialog: false
      ).perform
      broadcasts = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }

      conversations.each do |source|
        described_class.new(
          communication_thread_id: thread.id, source_conversation_id: source.id, source_event: 'conversation.updated'
        ).perform
      end

      payloads = broadcasts.select { |_members, event, _payload| event == 'communication_thread.updated' }.map(&:last)
      expect(payloads.size).to eq(3)
      expect(payloads.pluck(:status)).to eq(%w[open open open])
      expect(payloads.last.fetch(:channels).pluck(:status)).to match_array(%w[resolved open snoozed])
    end

    context 'when broadcasting meta_ad_referral across visible and hidden inboxes' do
      def build_channel_conv(account, contact, inbox, status:)
        create(:conversation, account: account, contact: contact, inbox: inbox,
                              contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox), status: status)
      end

      def build_ad_referral(conv, provider:, type:, url:, received_at:)
        create(
          :meta_ad_referral,
          account: conv.account, inbox: conv.inbox, contact: conv.contact, conversation: conv,
          communication_thread_id: nil, provider: provider, attribution_type: type,
          source_url: url, received_at: received_at
        )
      end

      it 'includes the latest accessible meta_ad_referral without leaking hidden inbox referrals', :aggregate_failures do
        account = create(:account).tap { |record| record.enable_features!('communication_threads') }
        contact = create(:contact, account: account)
        agent = create(:user, account: account, role: :agent)
        admin = create(:user, account: account, role: :administrator)
        whatsapp_inbox, hidden_inbox, voice_inbox = create_list(:inbox, 3, account: account)
        create(:inbox_member, inbox: whatsapp_inbox, user: agent)
        create(:inbox_member, inbox: voice_inbox, user: agent)
        InboxMember.where(user: agent, inbox: hidden_inbox).delete_all

        visible_ref = build_ad_referral(build_channel_conv(account, contact, whatsapp_inbox, status: :resolved),
                                        provider: 'whatsapp', type: 'ctwa_ad', url: 'https://fb.me/visible-ad', received_at: 2.hours.ago)
        hidden_ref = build_ad_referral(build_channel_conv(account, contact, hidden_inbox, status: :resolved),
                                       provider: 'instagram', type: 'ig_ad', url: 'https://instagram.com/p/hidden-ad', received_at: 10.minutes.ago)
        voice_conv = build_channel_conv(account, contact, voice_inbox, status: :open)
        thread = voice_conv.reload.communication_thread
        broadcasts = []
        allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }

        described_class.new(communication_thread_id: thread.id, source_conversation_id: voice_conv.id, source_event: 'conversation.updated').perform

        thread_events = broadcasts.select { |_members, event, _payload| event == 'communication_thread.updated' }
        agent_payload = thread_events.find { |members, _event, _payload| members.include?(agent.pubsub_token) }.last
        admin_payload = thread_events.find { |members, _event, _payload| members.include?(admin.pubsub_token) }.last

        expect(agent_payload.dig(:meta, :meta_ad_referral)).to include(id: visible_ref.id, communication_thread_id: thread.display_id)
        expect(admin_payload.dig(:meta, :meta_ad_referral)).to include(id: hidden_ref.id, communication_thread_id: thread.display_id)
      end
    end

    context 'when broadcasting unlinked contactable channels' do
      let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
      let(:contact) { create(:contact, account: account, phone_number: '+77011234567') }
      let(:linked_inbox) { create(:inbox, account: account) }
      let(:unlinked_whatsapp_inbox) do
        create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false).inbox
      end
      let(:authorized_agent) { create(:user, account: account, role: :agent) }
      let(:restricted_agent) { create(:user, account: account, role: :agent) }
      let!(:admin) { create(:user, account: account, role: :administrator) }
      let!(:conversation) { create(:conversation, account: account, contact: contact, inbox: linked_inbox) }
      let(:broadcasts) { [] }

      before do
        create(:inbox_member, inbox: linked_inbox, user: authorized_agent)
        create(:inbox_member, inbox: unlinked_whatsapp_inbox, user: authorized_agent)
        create(:inbox_member, inbox: linked_inbox, user: restricted_agent)
        InboxMember.where(user: restricted_agent, inbox: unlinked_whatsapp_inbox).delete_all
        allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, event, payload| broadcasts << [members, event, payload] }
      end

      def payload_for_user(user)
        broadcasts.find do |members, event, _payload|
          event == 'communication_thread.updated' && members.include?(user.pubsub_token)
        end&.last
      end

      it 'includes accessible unlinked WhatsApp channels in realtime payloads without leaking inaccessible inboxes', :aggregate_failures do
        described_class.new(
          communication_thread_id: conversation.reload.communication_thread.id,
          source_conversation_id: conversation.id,
          source_event: 'conversation.read'
        ).perform

        authorized_payload = payload_for_user(authorized_agent)
        admin_payload = payload_for_user(admin)
        restricted_payload = payload_for_user(restricted_agent)

        [authorized_payload, admin_payload, restricted_payload].each do |payload|
          expect(payload[:channels_complete]).to be(true)
        end

        [authorized_payload, admin_payload].each do |payload|
          expect(payload.fetch(:channels)).to include(
            a_hash_including(
              conversation_id: conversation.display_id,
              inbox_id: linked_inbox.id
            ),
            a_hash_including(
              conversation_id: nil,
              inbox_id: unlinked_whatsapp_inbox.id,
              channel_key: "inbox:#{unlinked_whatsapp_inbox.id}",
              channel: 'Channel::Whatsapp'
            )
          )
        end

        expect(restricted_payload.fetch(:channels).pluck(:inbox_id)).to eq([linked_inbox.id])
      end
    end

    context 'when scaling unlinked channels and recipient permission groups' do
      def count_realtime_queries(thread:, source_conversation:)
        queries = []
        broadcasts = []
        allow(ActionCableBroadcastJob).to receive(:perform_later) { |*args| broadcasts << args }
        callback = lambda do |_name, _start, _finish, _id, payload|
          sql = payload[:sql].to_s
          queries << sql unless payload[:name] == 'SCHEMA' || sql.match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)
        end
        ActiveRecord::Base.uncached do
          ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
            described_class.new(communication_thread_id: thread.id, source_conversation_id: source_conversation.id,
                                source_event: 'conversation.read').perform
          end
        end
        { total: queries.size, contact_inboxes: queries.count { |sql| sql.include?('contact_inboxes') }, broadcasts: broadcasts }
      end

      def create_scoped_agent(account:, linked_inbox:, unlinked_inboxes:, inbox_indices:)
        agent = create(:user, account: account, role: :agent)
        InboxMember.where(user: agent).delete_all
        create(:inbox_member, user: agent, inbox: linked_inbox)
        inbox_indices.each { |idx| create(:inbox_member, user: agent, inbox: unlinked_inboxes.fetch(idx)) }
        agent
      end

      def build_scaling_account(extra_inboxes:, extra_agent_grants:)
        account = create(:account).tap { |record| record.enable_features!('communication_threads') }
        contact = create(:contact, account: account, phone_number: '+77019998877', email: 'scale@example.com')
        admin = create(:user, account: account, role: :administrator)
        linked_inbox = create(:channel_api, account: account).inbox
        unlinked_inboxes = Array.new(extra_inboxes) { create(:channel_api, account: account).inbox }
        conversation = create(:conversation, account: account, contact: contact, inbox: linked_inbox,
                                             contact_inbox: create(:contact_inbox, contact: contact, inbox: linked_inbox))
        agents = extra_agent_grants.map do |indices|
          create_scoped_agent(account: account, linked_inbox: linked_inbox, unlinked_inboxes: unlinked_inboxes, inbox_indices: indices)
        end
        { thread: conversation.reload.communication_thread, conversation: conversation,
          admin: admin, agents: agents, linked_inbox: linked_inbox, unlinked_inboxes: unlinked_inboxes }
      end

      def inbox_ids_for(broadcasts, user)
        entry = broadcasts.find { |members, event, _payload| event == 'communication_thread.updated' && members.include?(user.pubsub_token) }
        entry&.last&.fetch(:channels)&.pluck(:inbox_id)
      end

      it 'keeps SQL queries bounded across 1 vs 7 channels and constant across 1 vs 4 permission groups with strict ACL', :aggregate_failures do
        one_channel = build_scaling_account(extra_inboxes: 0, extra_agent_grants: [])
        seven_channels_one_group = build_scaling_account(extra_inboxes: 6, extra_agent_grants: [])
        seven_channels_two_groups = build_scaling_account(extra_inboxes: 6, extra_agent_grants: [[]])
        seven_channels_four_groups = build_scaling_account(
          extra_inboxes: 6,
          extra_agent_grants: [[], [0, 1], [2, 3, 4]]
        )

        one_ch_stats = count_realtime_queries(thread: one_channel[:thread], source_conversation: one_channel[:conversation])
        seven_ch_one_grp_stats = count_realtime_queries(
          thread: seven_channels_one_group[:thread], source_conversation: seven_channels_one_group[:conversation]
        )
        seven_ch_two_grp_stats = count_realtime_queries(
          thread: seven_channels_two_groups[:thread], source_conversation: seven_channels_two_groups[:conversation]
        )
        seven_ch_four_grp_stats = count_realtime_queries(
          thread: seven_channels_four_groups[:thread], source_conversation: seven_channels_four_groups[:conversation]
        )

        expect(seven_ch_one_grp_stats[:contact_inboxes] - one_ch_stats[:contact_inboxes]).to be <= 1
        expect(seven_ch_one_grp_stats[:total] - one_ch_stats[:total]).to be <= 2
        expect(seven_ch_four_grp_stats[:contact_inboxes]).to eq(seven_ch_one_grp_stats[:contact_inboxes])
        expect(seven_ch_four_grp_stats[:total] - seven_ch_one_grp_stats[:total]).to be <= 1
        expect(seven_ch_four_grp_stats[:total]).to eq(seven_ch_two_grp_stats[:total])

        linked_id = seven_channels_four_groups[:linked_inbox].id
        unlinked_ids = seven_channels_four_groups[:unlinked_inboxes].map(&:id)
        broadcasts = seven_ch_four_grp_stats[:broadcasts]
        agents = seven_channels_four_groups[:agents]

        expect(inbox_ids_for(broadcasts, seven_channels_four_groups[:admin])).to contain_exactly(linked_id, *unlinked_ids)
        expect(inbox_ids_for(broadcasts, agents[0])).to eq([linked_id])
        expect(inbox_ids_for(broadcasts, agents[1])).to contain_exactly(linked_id, unlinked_ids[0], unlinked_ids[1])
        expect(inbox_ids_for(broadcasts, agents[2])).to contain_exactly(linked_id, unlinked_ids[2], unlinked_ids[3], unlinked_ids[4])
      end
    end
  end
end
