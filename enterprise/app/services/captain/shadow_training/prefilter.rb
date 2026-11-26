# frozen_string_literal: true

# Deterministic zero-token pre-filter for empty, emoji-only, punctuation-only, sticker,
# media-without-caption, pure RU/KK/EN greeting/farewell, reaction, and context-aware pure thanks messages.
class Captain::ShadowTraining::Prefilter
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
  MEDIA_PLACEHOLDER = /\A[\s\[\]()<>]*(?:sticker|стикер|photo|фото|image|картинка|video|видео|gif|audio|аудио|voice|голосовое|
    document|документ|файл|media|медиа)[\s\[\]()<>.,!\p{Emoji_Presentation}\p{Extended_Pictographic}]*\z/ix
  REACTION_TEXT = /\A(?:отреагировал(?:\(а\)|а)?\b|поставил(?:\(а\)|а)?\s+реакцию\b|понравилось\s+сообщение\b|
                     reacted\b|liked\s+(?:a|your)\s+message\b|(?:а?хах[ах]*|хех+|лол|ого|вау)[.!?\s]*\z)/ix

  class << self
    def skip?(message, text = nil)
      return true if message.nil?

      body = text.nil? ? message.content.to_s.strip : text
      body.blank? || sticker_or_media_only?(message, body) || non_alphanumeric?(body) ||
        trivial_text?(body) || reaction_attributes?(message)
    end

    def passive_acknowledgement?(text, clinic_text)
      !text.match?(/[?？]/) && text.match?(THANKS_ONLY) && !clinic_text.to_s.match?(CLINIC_ACTION_PROMPT)
    end

    private

    def non_alphanumeric?(body)
      !body.match?(/[\p{L}\p{N}]/)
    end

    def trivial_text?(body)
      body.match?(CLOSING) || body.match?(PURE_GREETING) || body.match?(REACTION_TEXT)
    end

    def sticker_or_media_only?(message, body)
      return true if message.respond_to?(:content_type) && message.content_type.to_s == 'sticker'
      return true if body.match?(MEDIA_PLACEHOLDER)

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
