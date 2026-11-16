require 'digest'

# A reviewed plan changes only named fields. Receipts belong in secure rollback storage.
class Captain::Configuration::StagedRunner
  class Mismatch < StandardError; end

  MODELS = {
    'assistant' => 'Captain::Assistant', 'faq' => 'Captain::AssistantResponse',
    'resource' => 'Scheduling::Resource', 'price' => 'Scheduling::ServicePrice', 'label' => 'Label'
  }.freeze

  def initialize(account:, plan:)
    raise Mismatch, 'Wrong account' unless account.id == 74

    @account = account
    @plan = plan.map(&:deep_stringify_keys)
  end

  # A repeat apply requires the original receipt, never inference from partial changes.
  def apply(dry_run: true, receipt: nil)
    @account.with_lock do
      return verify_receipt!(receipt) if receipt

      rows = @plan.map { |entry| prepare(entry) }
      return rows.map { |row| row.except('record') } if dry_run

      rows.map do |row|
        record = row.delete('record')
        record.update!(row.fetch('after'))
        row.merge('id' => record.id, 'written' => record.reload.attributes.as_json)
      end
    end
  end

  def rollback(receipt:, dry_run: true)
    @account.with_lock do
      verify_receipt!(receipt)
      receipt.reverse_each do |entry|
        record = relation(entry).find(entry.fetch('id'))
        ensure_unreferenced!(record, entry) if entry.fetch('created')
      end
      return receipt if dry_run

      receipt.reverse_each do |entry|
        record = relation(entry).find(entry.fetch('id'))
        entry.fetch('created') ? record.destroy! : record.update!(entry.fetch('before'))
      end
    end
  end

  private

  def relation(entry)
    MODELS.fetch(entry.fetch('kind')).constantize.where(account_id: @account.id)
  end

  def prepare(entry)
    scope = relation(entry).where(entry.fetch('selector'))
    raise Mismatch, 'Ambiguous selector' if scope.count > 1

    record = scope.lock.first
    created = record.nil?
    raise Mismatch, 'Baseline existence mismatch' unless created == entry.fetch('absent', false)

    record ||= relation(entry).new(entry.fetch('selector'))
    before = record.attributes.slice(*entry.fetch('after').keys)
    verify_baseline!(record, entry, before) unless created
    { 'kind' => entry.fetch('kind'), 'selector' => entry.fetch('selector'), 'created' => created,
      'before' => before, 'after' => entry.fetch('after'), 'record' => record }
  end

  def verify_baseline!(record, entry, before)
    entry.fetch('fingerprints').each do |field, fingerprint|
      raise Mismatch, 'Baseline fingerprint mismatch' unless Digest::MD5.hexdigest(record.public_send(field).to_s) == fingerprint
    end
    raise Mismatch, 'Baseline field mismatch' unless before == entry.fetch('before')
  end

  def verify_receipt!(receipt)
    raise Mismatch, 'Receipt size mismatch' unless receipt.size == @plan.size

    receipt.zip(@plan).each do |entry, planned|
      raise Mismatch, 'Receipt plan mismatch' unless entry.values_at('kind', 'selector', 'after') == planned.values_at('kind', 'selector', 'after')

      record = relation(entry).lock.find(entry.fetch('id'))
      raise Mismatch, 'Concurrent edit; review required' unless record.attributes.as_json == entry.fetch('written')
    end
    receipt
  end

  def ensure_unreferenced!(record, entry)
    # Created links/FAQs can be referenced outside Rails associations. Require a fresh explicit check.
    if entry.fetch('kind') == 'label'
      raise Mismatch, 'Label is referenced' if record.conversations.exists? || record.contacts_count.positive?
    elsif entry.fetch('kind') == 'price'
      ensure_price_unused!(record)
    elsif entry.fetch('kind') == 'faq'
      ensure_faq_unused!(record)
    else
      raise Mismatch, 'Unsupported created object'
    end
  end

  def ensure_price_unused!(record)
    appointments = Scheduling::Appointment.where(account_id: @account.id, resource_id: record.resource_id, service_id: record.service_id)
    raise Mismatch, 'Price is in use' if appointments.exists?(['created_at >= ?', record.created_at])
  end

  def ensure_faq_unused!(record)
    grants = Captain::KnowledgeGrant.where(account_id: @account.id, knowledge_record_type: 'Captain::AssistantResponse',
                                           knowledge_record_id: record.id)
    raise Mismatch, 'FAQ is referenced' if grants.exists?
  end
end
