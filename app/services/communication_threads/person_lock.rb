# frozen_string_literal: true

require 'digest'

# Transaction locks scoped to one person. Acquire any required conversation row locks before the projection lock,
# then lock the thread row if needed. Message admission shares this key for rolling deploys and uses NOWAIT for
# destination rows, releasing the advisory lock before waiting on a busy row.
module CommunicationThreads::PersonLock
  module_function

  def lock!(account_id:, contact_id:)
    identity = "communication-thread:#{account_id}:#{contact_id}"
    lock_id = Digest::SHA256.digest(identity).unpack1('q>')

    ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{lock_id})")
  end
end
