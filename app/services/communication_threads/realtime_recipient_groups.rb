class CommunicationThreads::RealtimeRecipientGroups
  def self.hydrate_links(links)
    links.each do |link|
      next unless (conv = link.conversation)

      conv.association(:inbox).target = link.inbox if link.association(:inbox).loaded?
      conv.association(:contact_inbox).target = link.contact_inbox if link.association(:contact_inbox).loaded?
    end
  end

  def initialize(account:, links:, source_conversation:)
    @account = account
    @links = links
    @source_conversation = source_conversation
  end

  def perform
    visible_links_by_user.each_with_object({}) do |(user, visible_links), groups|
      visible_links = visible_source_links(user, visible_links)
      next if visible_links.blank?

      available_inboxes = accessible_inboxes_for(user)
      group_key = [visible_links.map(&:id), available_inboxes.map(&:id)]
      group = groups[group_key] ||= { links: visible_links, available_inboxes: available_inboxes, users: [] }
      group[:users] << user
    end
  end

  private

  attr_reader :account, :links, :source_conversation

  def visible_source_links(user, visible_links)
    account_user = account_users_by_user_id[user.id]
    return if account_user.blank?

    user_context = { user: user, account: account, account_user: account_user }
    visible_links = visible_links.select do |link|
      conversation = link.conversation
      conversation&.account_id == account.id && ConversationPolicy.new(user_context, conversation).show?
    end
    return unless source_visible?(visible_links)

    visible_links
  end

  def source_visible?(visible_links)
    source_conversation.nil? || visible_links.any? { |link| link.conversation_id == source_conversation.id }
  end

  def visible_links_by_user
    result = Hash.new { |hash, user| hash[user] = [] }
    preload_team_members

    links.each { |link| add_link_members_to_visible_users(result, link) }
    account.administrators.each { |user| result[user] = links }

    result
  end

  def add_link_members_to_visible_users(result, link)
    members = link.inbox.members.to_a
    team = link.conversation&.team
    members.concat(team.members.to_a) if team&.account_id == account.id
    members.uniq.each { |user| result[user] << link }
  end

  def preload_team_members
    conversations = links.filter_map(&:conversation)
                         .select { |conversation| conversation.account_id == account.id }
                         .uniq
    return if conversations.empty?

    ActiveRecord::Associations::Preloader.new(records: conversations, associations: { team: :members }).call
  end

  def accessible_inboxes_for(user)
    account_user = account_users_by_user_id[user.id]
    return [] if account_user.blank?
    return account_inboxes if account_user.administrator?

    inbox_ids = member_inbox_ids_by_user_id[user.id]
    return [] if inbox_ids.blank?

    account_inboxes.select { |inbox| inbox_ids.include?(inbox.id) }
  end

  def account_inboxes
    @account_inboxes ||= account.inboxes.includes(:channel).order(:id).to_a
  end

  def member_inbox_ids_by_user_id
    @member_inbox_ids_by_user_id ||= InboxMember
                                     .where(inbox_id: account_inboxes.map(&:id))
                                     .pluck(:user_id, :inbox_id)
                                     .each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |(uid, iid), map|
                                       map[uid] << iid
                                     end
  end

  def account_users_by_user_id
    @account_users_by_user_id ||= account.account_users.includes(:custom_role).index_by(&:user_id)
  end
end
