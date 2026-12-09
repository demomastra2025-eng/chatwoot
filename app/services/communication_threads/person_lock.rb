# frozen_string_literal: true

require 'digest'

# Transaction locks scoped to one person. Acquire any required conversation row locks before the projection lock,
# then lock the thread row if needed. Send admission has its own key because it serializes destination selection
# and echo lookup before the send knows which conversation it will write.
module CommunicationThreads::PersonLock
  module_function

  def lock!(account_id:, contact_id:)
    lock_identity!("communication-thread:#{account_id}:#{contact_id}")
  end

  def lock_message_send!(account_id:, contact_id:)
    lock_identity!("communication-thread-message-send:#{account_id}:#{contact_id}")
  end

  def lock_identity!(identity)
    lock_id = Digest::SHA256.digest(identity).unpack1('q>')

    ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{lock_id})")
  end
  private_class_method :lock_identity!
end
