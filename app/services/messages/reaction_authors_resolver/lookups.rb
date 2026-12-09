# frozen_string_literal: true

class Messages::ReactionAuthorsResolver::Lookups
  WA_PHONE_ID = /\A\+?(\d{6,})(?::\d+)?(?:@(?:s\.whatsapp\.net|c\.us))?\z/i

  def initialize(actors_by_message)
    messages = actors_by_message.keys
    accounts = messages.filter_map(&:account_id).uniq
    ids = actors_by_message.values.flatten.group_by(&:kind).transform_values { |actors| actors.map(&:id).uniq }
    @history = group_sender_names(messages, accounts)
    @inbox_contacts = inbox_contact_names(messages, inbox_source_ids(ids))
    @telegram_contacts = telegram_contact_names(accounts, ids.fetch(:telegram, []))
    @phone_contacts = phone_contact_names(accounts, phone_digits(ids.fetch(:whatsapp, [])))
    @staff = staff_names(accounts, ids.fetch(:staff, []))
  end

  def name_for(message, actor)
    return @staff[[message.account_id, actor.id]] if actor.kind == :staff

    keys = actor.kind == :whatsapp ? whatsapp_keys(actor.id) : [actor.id]
    keys.filter_map { |key| @history[[message.account_id, message.conversation_id, key]] }.first ||
      keys.filter_map { |key| @inbox_contacts[[message.account_id, message.inbox_id, key]] }.first ||
      account_contact_name(message.account_id, actor)
  end

  private

  def group_sender_names(messages, accounts)
    json = Message.attributes_json_object_sql('content_attributes', Message.table_name)
    sender = "#{json} ->> 'group_sender'"
    rows = Message.where(account_id: accounts, conversation_id: messages.filter_map(&:conversation_id).uniq)
                  .where("#{sender} IS NOT NULL")
                  .reorder(nil).distinct.limit(1000).pluck(:account_id, :conversation_id, Arel.sql(sender))
    rows.each_with_object({}) do |(account_id, conversation_id, raw_sender), names|
      record = parse_sender(raw_sender)
      name = sender_name(record)
      next if name.blank?

      sender_keys(record).each { |key| names[[account_id, conversation_id, key]] ||= name }
    end
  end

  def inbox_source_ids(ids)
    ids.fetch(:telegram, []) + ids.fetch(:whatsapp, []).flat_map { |id| whatsapp_keys(id) }
  end

  def phone_digits(ids)
    ids.filter_map { |id| WA_PHONE_ID.match(id)&.[](1) }.uniq
  end

  def sender_name(record)
    name = Messages::ReactionAuthorsResolver.display_name(record['name'])
    username = record['username'].to_s.strip.presence
    name || (username && "@#{username.delete_prefix('@')}")
  end

  def parse_sender(raw)
    parsed = JSON.parse(raw)
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  def sender_keys(record)
    [record['id'], record['phone_number']].compact_blank.flat_map { |id| whatsapp_keys(id.to_s) }.uniq
  end

  def inbox_contact_names(messages, source_ids)
    ContactInbox.joins(:contact)
                .where(inbox_id: messages.filter_map(&:inbox_id).uniq, source_id: source_ids.uniq)
                .pluck('contacts.account_id', :inbox_id, :source_id, 'contacts.name')
                .each_with_object({}) do |(account_id, inbox_id, source_id, name), names|
      whatsapp_keys(source_id).each { |key| names[[account_id, inbox_id, key]] ||= Messages::ReactionAuthorsResolver.display_name(name) }
    end
  end

  def telegram_contact_names(accounts, ids)
    return {} if ids.empty?

    telegram_id = Arel.sql("additional_attributes->>'social_telegram_user_id'")
    Contact.where(account_id: accounts).where("#{telegram_id} IN (?)", ids)
           .pluck(:account_id, telegram_id, :name).to_h { |account_id, id, name| [[account_id, id], name] }
  end

  def phone_contact_names(accounts, digits)
    Contact.where(account_id: accounts, phone_number: digits.map { |id| "+#{id}" })
           .pluck(:account_id, :phone_number, :name).to_h { |account_id, phone, name| [[account_id, phone], name] }
  end

  def staff_names(accounts, ids)
    AccountUser.joins(:user).where(account_id: accounts, user_id: ids)
               .pluck(:account_id, :user_id, 'users.name').to_h { |account_id, user_id, name| [[account_id, user_id], name] }
  end

  def account_contact_name(account_id, actor)
    return @telegram_contacts[[account_id, actor.id]] if actor.kind == :telegram

    digits = WA_PHONE_ID.match(actor.id)&.[](1)
    @phone_contacts[[account_id, "+#{digits}"]] if digits
  end

  def whatsapp_keys(id)
    digits = WA_PHONE_ID.match(id)&.[](1)
    digits ? [id, digits, "#{digits}@s.whatsapp.net"].uniq : [id]
  end
end
