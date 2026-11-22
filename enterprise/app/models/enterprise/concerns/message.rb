module Enterprise::Concerns::Message
  extend ActiveSupport::Concern

  included do
    has_one :call, dependent: :nullify
    prepend Enterprise::Message::SuppressedLiveEchoShadowCapture
  end
end
