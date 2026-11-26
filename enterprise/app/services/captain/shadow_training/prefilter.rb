# frozen_string_literal: true

# Deterministic zero-token pre-filter for empty, emoji-only, punctuation-only, sticker,
# media-placeholder, pure RU/KK/EN greeting/farewell, reaction, and context-aware pure thanks messages.
class Captain::ShadowTraining::Prefilter
  NONTRIVIAL_ATTACHMENT_TYPES = %w[image file audio video].freeze
  TRAILING_ACK = '[.,!\s\p{Emoji_Presentation}\p{Extended_Pictographic}\uFE0F\u200D\u{1F3FB}-\u{1F3FF}]*\z'
  THANKS_PHRASE = '(?:(?:огромное|большое)\s+спасибо|спасибочки|' \
                  'спасибо(?:\s+(?:большое|огромное|вам|за\s+ответ|за\s+информацию|за\s+помощь))?|' \
                  'благодарю(?:\s+вас)?|спс|' \
                  '(?:(?:көп|коп|үлкен|улкен)\s+)?(?:рахмет|рақмет)(?:\s+(?:көп|коп|үлкен|улкен|сізге|сизге))?|' \
                  '(?:many\s+)?thanks(?:\s+(?:a\s+lot|so\s+much))?|thank\s+you(?:\s+so\s+much)?|appreciate\s+it|thx|ty)'
  CLOSING = /\A(?:(?:#{THANKS_PHRASE}[,\s]+)?(?:до\s+свидания|до\s+встречи|всего\s+доброго|всего\s+хорошего|
    хорошего\s+дня|спокойной\s+ночи|сау\s+болыңыз|сау\s+болыныз|аман\s+болыңыз|аман\s+болыныз|қайырлы\s+түн|кайырлы\s+тун|
    see\s+you|bye(?:\s+bye)?|goodbye|good\s+night))#{TRAILING_ACK}/ix
  THANKS_ONLY = /\A#{THANKS_PHRASE}#{TRAILING_ACK}/ix
  CLINIC_ACTION_PROMPT = /[?？]|(?<![[:alpha:]])(?:назовит|напишит|уточнит|сообщит|пришлит|отправ(?:ьте|ь(?![[:alpha:]])|ить)|
    выберит|подскаж|укажит|ответьт|дайте\s+знать|подтверд(?:ит[еь]|и(?![[:alpha:]])|ьте)|
    раста(?:ңыз|ныз|шы|у|(?![[:alpha:]]))|нақтыла|нактыла|хабарла|жібер|жибер|таңда|танда|көрсет|корсет|
    жауап\s+бер|confirm(?![[:alpha:]])|let\s+us\s+know|please)/ix
  PURE_GREETING = /\A(?:здравствуйте|здравствуй|привет(?:ствую)?|здрасьте|здрасте|
    добрый\s+(?:день|вечер)|доброе\s+утро|доброй\s+ночи|доброго\s+времени\s+суток|
    сәлеметсіз\s+бе|салеметсиз\s+бе|сәлем|салем|
    ассалаумағалейк[уү]м|ассалаумагалейкум|ассаляму\s+алейкум|
    (?:қайырлы|кайырлы)\s+(?:таң|тан|күн|кун|кеш)|
    hello|hi|hey|good\s+(?:morning|afternoon|evening))#{TRAILING_ACK}/ix
  MEDIA_PLACEHOLDER_TOKEN = '(?:sticker|стикер|photo|фото|image|картинка|video|видео|gif|audio|аудио|voice|голосовое|' \
                            'document|документ|файл|media|медиа)'
  MEDIA_PLACEHOLDER = /\A\s*(?:\[#{MEDIA_PLACEHOLDER_TOKEN}\]|<#{MEDIA_PLACEHOLDER_TOKEN}>|\(#{MEDIA_PLACEHOLDER_TOKEN}\))\s*\z/ix
  REACTION_TEXT = /\A(?:отреагировал(?:\(а\)|а)?\b|поставил(?:\(а\)|а)?\s+реакцию\b|понравилось\s+сообщение\b|
                     reacted\b|liked\s+(?:a|your)\s+message\b|(?:а?хах[ах]*|хех+|лол|ого|вау)[.!?\s]*\z)/ix

  class << self
    def skip?(message, text = nil, clinic_text: nil)
      return true if message.nil?
      return true if sticker_message?(message)
      return false if nontrivial_attachment?(message)

      body = text.nil? ? message.content.to_s.strip : text
      return true if unconditional_skip?(message, body)
      return false if clinic_action_prompt?(clinic_text)

      contextual_trivial_text?(body)
    end

    def passive_acknowledgement?(text, clinic_text)
      !text.match?(/[?？]/) && text.match?(THANKS_ONLY) && !clinic_action_prompt?(clinic_text)
    end

    def needs_clinic_context?(text)
      body = text.to_s.strip
      contextual_trivial_text?(body) || (body.match?(THANKS_ONLY) && !body.match?(/[?？]/))
    end

    def nontrivial_attachment?(message)
      attachments = message.attachments if message.respond_to?(:attachments)
      return false if attachments.nil?
      return attachments.exists?(file_type: NONTRIVIAL_ATTACHMENT_TYPES) if unloaded_relation?(attachments)

      Array(attachments).any? { |att| nontrivial_file_type?(att) }
    end

    def clinic_action_prompt?(clinic_text)
      clinic_text.to_s.match?(CLINIC_ACTION_PROMPT)
    end

    private

    def unconditional_skip?(message, body)
      body.blank? || body.match?(MEDIA_PLACEHOLDER) || non_alphanumeric?(body) ||
        body.match?(CLOSING) || reaction_attributes?(message)
    end

    def unloaded_relation?(attachments)
      attachments.respond_to?(:loaded?) && !attachments.loaded? && attachments.respond_to?(:exists?)
    end

    def nontrivial_file_type?(attachment)
      attachment.respond_to?(:file_type) && NONTRIVIAL_ATTACHMENT_TYPES.include?(attachment.file_type.to_s)
    end

    def non_alphanumeric?(body)
      !body.match?(/[\p{L}\p{N}]/)
    end

    def contextual_trivial_text?(body)
      body.match?(PURE_GREETING) || body.match?(REACTION_TEXT)
    end

    def sticker_message?(message)
      return true if message.respond_to?(:content_type) && message.content_type.to_s == 'sticker'

      attrs = message.content_attributes if message.respond_to?(:content_attributes)
      attrs.is_a?(Hash) && (attrs['sticker'].present? || attrs[:sticker].present?)
    end

    def reaction_attributes?(message)
      attrs = message.content_attributes if message.respond_to?(:content_attributes)
      attrs.is_a?(Hash) && (attrs['reaction'].present? || attrs[:reaction].present? ||
        [true, 'true'].include?(attrs['is_reaction'] || attrs[:is_reaction]))
    end
  end
end
