# frozen_string_literal: true

# Deterministic zero-token pre-filter for empty, emoji-only, punctuation-only, sticker,
# media-placeholder, pure RU/KK/EN greeting/farewell, reaction, context-aware pure thanks,
# and non-evaluable admin replies (post-booking confirmations & WhatsApp auto-greetings).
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

  BOOKING_CONFIRMATION_NEGATION = /(?<![[:alpha:]])(?:не\s+(?:были\s+)?записан[ыа]?|не\s+подтвержден[аоы]?|
    жазылма(?:ған|ган|ды)|жазылған\s+жоқ|расталма(?:ған|ган|ды)|
    not\s+(?:yet\s+)?(?:booked|scheduled|confirmed))(?![[:alpha:]])/ix
  BOOKING_CONFIRMATION_QUESTION = /(?:\A|[^.!?\n]*)(?:(?:вы|сіз|сиз)\s+(?:уже\s+|бұрын\s+)?(?:записаны|жазылды[ңн]ыз)\s*(?:ба|бе|ма|ме|\?)|
    (?:если|когда|егер)\s+(?:вы|сіз|сиз)\s+(?:уже\s+)?(?:записаны|жазылды[ңн]ыз)|
    are\s+you\s+(?:already\s+)?booked|did\s+you\s+book)/ix
  BOOKING_CONFIRMATION = /(?<![[:alpha:]])(?:
    (?:сіз\s+(?:сәтті\s+)?|сиз\s+(?:сатти\s+)?)?жазылды[ңн]ыз(?:дар)?(?![[:alpha:]])(?!\s*(?:ба|бе|ма|ме|\?))|
    жазба(?:ңыз|ныз)?\s+(?:сәтті\s+|сатти\s+)?расталды(?![[:alpha:]])|
    (?:сізді|сизди)\s+[^!?\n]{0,80}(?<![[:alpha:]])жазды[қк](?![[:alpha:]])|
    қабылдауға\s+жазылды[ңн]ыз(?![[:alpha:]])|
    вы\s+(?:успешно\s+)?записаны(?![[:alpha:]])(?!\s*\?)|
    записаны\s*(?:[✅✔☑👍!.]|\z)|
    (?:я\s+|мы\s+)?записал[аи]?\s+(?:вас|реб[её]нка|пациента)(?![[:alpha:]])|
    (?:ваша\s+)?запись\s+(?:успешно\s+)?(?:подтверждена|оформлена|создана)(?![[:alpha:]])|
    (?:мы\s+)?(?:подтверждаем|подтвердили)\s+(?:вашу\s+)?запись(?![[:alpha:]])|
    you(?:'re|\s+are)\s+(?:successfully\s+)?(?:booked|scheduled)(?![[:alpha:]])(?!\s*\?)|
    (?:your\s+)?(?:appointment|booking)\s+(?:is\s+|has\s+been\s+)?confirmed(?![[:alpha:]])|
    successfully\s+booked\s+(?:for|on|at)(?![[:alpha:]])
  )/ix

  CLINICAL_REPLY_SIGNAL = /(?:\d[\d\s]*\s*(?:тг|тенге|теңге|₸|руб|₽|\$)|(?<![[:alpha:]])(?:натощак|аш\s+қарын|
    свободн\p{L}*\s+(?:окош|окн|врем|слот)|бос\s+уақыт|бос\s+орын))/ix
  UNAMBIGUOUS_AUTO_GREETING = /(?<![[:alpha:]])(?:
    (?:спасибо|благодарим)\s+за\s+сообщение|
    (?:сіздің\s+|сиздин\s+)?хабарлама(?:ңыз|ныз)\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    thank(?:s|\s+you)\s+for\s+(?:your\s+message|contacting\s+us|reaching\s+out)|
    в\s+данный\s+момент\s+мы\s+не\s+можем\s+ответить|
    сейчас\s+(?:мы\s+не\s+на\s+месте|мы\s+не\s+в\s+сети|нерабочее\s+время)|
    қазір\s+біз\s+жауап\s+бере\s+алмаймыз|
    казир\s+биз\s+жауап\s+бере\s+алмаймыз|
    қазір\s+жұмыс\s+уақыты\s+емес|
    we(?:'re|\s+are)\s+(?:currently\s+)?(?:unavailable|away|closed|out\s+of\s+office)|
    это\s+автоматическое\s+сообщение|автоматический\s+ответ|automated\s+reply
  )(?![[:alpha:]])/ix
  AUTO_ACK_OPENER = /(?<![[:alpha:]])(?:(?:спасибо|благодарим)\s+за\s+обращение|
    мы\s+получили\s+ваше\s+сообщение|ваше\s+сообщение\s+получено|
    хабарласқаныңыз\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    бізге\s+жазғаныңыз\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    біз\s+сіздің\s+хабарламаңызды\s+алдық|
    we\s+(?:have\s+)?received\s+your\s+message)(?![[:alpha:]])/ix
  AUTO_DEFERRED_PROMISE = /(?<![[:alpha:]])(?:ответим\s+(?:вам\s+)?(?:в\s+ближайшее\s+время|как\s+только|скоро|позже|в\s+рабочее\s+время)|
    свяжемся\s+с\s+вами\s+(?:в\s+ближайшее\s+время|скоро|как\s+только)|
    жақын\s+арада\s+жауап\s+береміз|жұмыс\s+уақытында\s+(?:міндетті\s+түрде\s+)?жауап\s+береміз|
    get\s+back\s+to\s+you|respond\s+as\s+soon\s+as\s+possible|reply\s+(?:shortly|as\s+soon\s+as))(?![[:alpha:]])/ix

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

    def skip_human_reply?(message, text = nil)
      human_reply_skip_reason(message, text).present?
    end

    def human_reply_skip_reason(message, text = nil)
      body = (text.nil? ? message&.content : text).to_s.strip
      return nil if body.blank?
      return 'auto_greeting_reply' if auto_greeting_reply?(body)
      return 'booking_confirmation_reply' if booking_confirmation_reply?(body)

      nil
    end

    def booking_confirmation_reply?(text)
      body = text.to_s.strip
      return false if body.blank?
      return false if body.match?(BOOKING_CONFIRMATION_NEGATION) || body.match?(BOOKING_CONFIRMATION_QUESTION)

      body.match?(BOOKING_CONFIRMATION)
    end

    def auto_greeting_reply?(text)
      body = text.to_s.strip
      return false if body.blank? || body.match?(CLINICAL_REPLY_SIGNAL)

      body.match?(UNAMBIGUOUS_AUTO_GREETING) || (body.match?(AUTO_ACK_OPENER) && body.match?(AUTO_DEFERRED_PROMISE))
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
