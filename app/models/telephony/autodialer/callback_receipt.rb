class Telephony::Autodialer::CallbackReceipt < ApplicationRecord
  self.table_name = 'telephony_autodialer_callback_receipts'

  belongs_to :attempt, class_name: 'Telephony::Autodialer::Attempt'
end
