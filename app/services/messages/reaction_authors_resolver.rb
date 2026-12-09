# frozen_string_literal: true

class Messages::ReactionAuthorsResolver
  Actor = Data.define(:kind, :id, :attributes)
  OPAQUE_NAME = /\A\+?\d{5,}\z|@(s\.whatsapp\.net|lid|g\.us|c\.us|broadcast)\z/i

  def self.resolve_for_messages(messages)
    payloads = Array(messages).compact.filter_map do |message|
      next if actors(message.content_attributes).empty?

      [message, message.public_content_attributes(resolve_reaction_authors: false)]
    end
    return {} if payloads.empty?

    new(payloads).resolve
  end

  def self.call(attrs, message:)
    return attrs if message.blank? || actors(attrs).empty?

    new([[message, attrs]]).resolve.fetch(message.id)
  end

  def self.actors(attrs)
    return [] unless attrs.is_a?(Hash)

    telegram_actors(attrs) + whatsapp_actors(attrs)
  end

  def self.telegram_actors(attrs)
    reactions = attrs['telegram_reactions']
    return [] unless reactions.is_a?(Hash)

    Array(reactions['recent_reactions']).filter_map do |entry|
      next unless unresolved?(entry)

      peer = entry['peer_id']
      peer_id = peer['id'].to_s.presence if peer.is_a?(Hash)
      next Actor.new(:telegram, peer_id, entry) if peer_id

      user_id = entry['user_id'].to_i
      Actor.new(:staff, user_id, entry) if user_id.positive?
    end
  end

  def self.whatsapp_actors(attrs)
    reactions = attrs['whatsapp_reactions']
    return [] unless reactions.is_a?(Hash)

    reactions.filter_map do |key, entry|
      id = key.to_s
      Actor.new(:whatsapp, id, entry) if id.present? && id != 'business' && unresolved?(entry)
    end
  end

  def self.unresolved?(entry)
    entry.is_a?(Hash) && display_name(entry['user_name'].presence || entry['userName']).nil?
  end

  def self.display_name(value)
    name = value.to_s.strip
    name.presence unless OPAQUE_NAME.match?(name)
  end

  def initialize(payloads)
    @payloads = payloads.to_h.transform_values(&:deep_dup)
    @actors = @payloads.transform_values { |attrs| self.class.actors(attrs) }
  end

  def resolve
    lookups = Lookups.new(@actors)
    @payloads.to_h do |message, attrs|
      @actors.fetch(message).each do |actor|
        name = self.class.display_name(lookups.name_for(message, actor))
        actor.attributes['user_name'] = name if name
      end
      [message.id, attrs]
    end
  end
end
