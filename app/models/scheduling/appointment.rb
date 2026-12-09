# == Schema Information
#
# Table name: scheduling_appointments
#
#  id                            :bigint           not null, primary key
#  appointment_type              :string           default("primary"), not null
#  client_birth_date             :date
#  client_comment                :text
#  client_first_name             :string
#  client_gender                 :string
#  client_identifier             :string
#  client_last_name              :string
#  client_middle_name            :string
#  client_name                   :string           not null
#  client_phone                  :string
#  compensation_percent_snapshot :integer          default(0), not null
#  compensation_type_snapshot    :string
#  compensation_value_snapshot   :integer
#  custom_attributes             :jsonb            not null
#  duration_min                  :integer          default(30), not null
#  ends_at                       :datetime         not null
#  external_ref                  :string
#  idempotency_key               :string
#  payment_status                :string           default("awaiting_payment"), not null
#  prepaid_amount                :integer          default(0), not null
#  prepaid_payment_method        :string
#  service_amount                :integer          default(0), not null
#  service_duration_min_snapshot :integer
#  service_name_snapshot         :string
#  service_type_snapshot         :string
#  settlement_amount             :integer          default(0), not null
#  settlement_payment_method     :string
#  source                        :string           default("manual"), not null
#  starts_at                     :datetime         not null
#  status                        :string           default("scheduled"), not null
#  created_at                    :datetime         not null
#  updated_at                    :datetime         not null
#  account_id                    :bigint           not null
#  company_id                    :bigint
#  contact_id                    :bigint
#  conversation_id               :bigint
#  created_by_id                 :bigint
#  owner_id                      :bigint
#  patient_contact_id            :bigint
#  resource_id                   :bigint           not null
#  service_id                    :bigint
#
# Indexes
#
#  idx_scheduling_appointments_on_account_external_ref     (account_id,external_ref) UNIQUE WHERE (external_ref IS NOT NULL)
#  idx_scheduling_appointments_on_account_idempotency_key  (account_id,idempotency_key) UNIQUE WHERE (idempotency_key IS NOT NULL)
#  idx_scheduling_appointments_on_account_resource_range   (account_id,resource_id,starts_at,ends_at)
#  idx_scheduling_appointments_on_account_starts_at        (account_id,starts_at)
#  index_scheduling_appointments_on_account_id             (account_id)
#  index_scheduling_appointments_on_company_id             (company_id)
#  index_scheduling_appointments_on_contact_id             (contact_id)
#  index_scheduling_appointments_on_conversation_id        (conversation_id)
#  index_scheduling_appointments_on_created_by_id          (created_by_id)
#  index_scheduling_appointments_on_owner_id               (owner_id)
#  index_scheduling_appointments_on_patient_contact_id     (patient_contact_id)
#  index_scheduling_appointments_on_resource_id            (resource_id)
#  index_scheduling_appointments_on_service_id             (service_id)
#
# Foreign Keys
#
#  fk_rails_...  (account_id => accounts.id)
#  fk_rails_...  (company_id => companies.id)
#  fk_rails_...  (contact_id => contacts.id)
#  fk_rails_...  (conversation_id => conversations.id)
#  fk_rails_...  (created_by_id => users.id)
#  fk_rails_...  (owner_id => users.id)
#  fk_rails_...  (patient_contact_id => contacts.id) ON DELETE => nullify
#  fk_rails_...  (resource_id => scheduling_resources.id)
#  fk_rails_...  (service_id => scheduling_services.id)
#

class Scheduling::Appointment < ApplicationRecord
  attr_accessor :medelement_provider_command_receipt

  include LlmFormattable

  belongs_to :account
  belongs_to :company, optional: true
  belongs_to :contact, optional: true
  belongs_to :patient_contact, class_name: 'Contact', optional: true
  belongs_to :conversation, optional: true
  belongs_to :crm_deal, class_name: 'Crm::Deal', optional: true, inverse_of: :appointments
  belongs_to :created_by, class_name: 'User', optional: true
  belongs_to :owner, class_name: 'User', optional: true
  belongs_to :resource, class_name: 'Scheduling::Resource', inverse_of: :appointments
  belongs_to :service, class_name: 'Scheduling::Service', optional: true, inverse_of: :appointments

  has_one :expense, class_name: 'Scheduling::Expense', dependent: :destroy_async, inverse_of: :appointment
  has_many :payments, -> { order(:created_at, :id) }, class_name: 'Scheduling::Payment', dependent: :destroy_async, inverse_of: :appointment
  has_many :crm_tasks, class_name: 'Crm::Task', dependent: :nullify, inverse_of: :appointment
  has_many :reminders, as: :remindable, dependent: :nullify
  has_many :touch_plan_enrollments, as: :remindable, dependent: :nullify

  before_validation :sync_account_id
  before_validation :inherit_contact_owner
  before_validation :assign_duration_min
  before_validation :mark_local_medelement_cancellation, on: :update
  before_save :reset_confirmation_when_moved_to_another_day, unless: :new_record?
  after_update :capture_updated_changes_for_commit
  before_destroy :cancel_deferred_touch_enrollments, prepend: true
  after_save :stamp_crm_appointment_delivery_policy
  after_create_commit :dispatch_created_event
  after_update_commit :dispatch_updated_events
  after_update_commit :retime_visit_touches
  after_update_commit :sync_deferred_touch_enrollments
  after_commit :sync_contact_owner_from_owner, if: :saved_change_to_owner_id?

  validates :client_name, :starts_at, :ends_at, :source, presence: true
  validates :status, inclusion: { in: Scheduling::Constants::APPOINTMENT_STATUSES }
  validates :appointment_type, inclusion: { in: Scheduling::Constants::APPOINTMENT_TYPES }
  validates :payment_status, inclusion: { in: Scheduling::Constants::PAYMENT_STATUSES }
  validates :duration_min,
            inclusion: {
              in: Scheduling::Constants::MIN_DURATION_MINUTES..Scheduling::Constants::MAX_DURATION_MINUTES
            }
  validates :service_amount, numericality: { greater_than_or_equal_to: 0, only_integer: true }
  validates :external_ref, uniqueness: { scope: :account_id }, allow_blank: true
  validates :idempotency_key, uniqueness: { scope: :account_id }, allow_blank: true
  validate :ends_after_starts
  validate :associations_belong_to_account

  scope :ordered, -> { order(:starts_at, :id) }
  scope :active_statuses, -> { where.not(status: 'cancelled') }

  def automation_webhook_data
    payload = {
      account: account.webhook_data,
      appointment: {
        id: id,
        starts_at: starts_at&.iso8601,
        ends_at: ends_at&.iso8601,
        duration_min: duration_min,
        status: status,
        appointment_type: appointment_type,
        source: source,
        client_name: client_name,
        client_phone: client_phone,
        client_identifier: client_identifier,
        service_amount: service_amount,
        contact_id: contact_id,
        patient_contact_id: patient_contact_id,
        company_id: company_id,
        conversation_id: conversation_id,
        resource_id: resource_id,
        resource_name: resource.name,
        owner_id: owner_id,
        service_id: service_id,
        custom_attributes: custom_attributes
      },
      resource: {
        id: resource.id,
        name: resource.name
      }
    }

    payload[:contact] = contact.webhook_data if contact.present?
    payload[:company] = { id: company.id, name: company.name, domain: company.domain } if company.present?
    payload[:conversation] = conversation.webhook_data if conversation.present?
    payload[:service] = { id: service.id, name: service.name } if service.present?
    payload[:created_by] = created_by.webhook_data if created_by.present?
    payload[:owner] = owner.webhook_data if owner.present?

    payload
  end

  def mark_medelement_provider_reconciled!
    @medelement_provider_reconciled = true
  end

  # Whether the start now falls on another calendar day than previous_starts_at, in the timezone of the specialist (the one the
  # calendar and the availability use). A change of the time within one day is not a move to another day.
  def moved_to_another_day_from?(previous_starts_at)
    return false if previous_starts_at.blank? || starts_at.blank?

    zone = ActiveSupport::TimeZone[resource.timezone] || Time.zone
    previous_starts_at.in_time_zone(zone).to_date != starts_at.in_time_zone(zone).to_date
  end

  private

  # A confirmation answers one visit date. The patient has not agreed to the date the visit is moved to, so a confirmed
  # appointment becomes scheduled again and asks for a new confirmation. A move within the same day keeps it; an appointment
  # that is saved as confirmed by this very change (a status change in the same save) is the staff confirming the new date.
  # This runs for every save, so a calendar edit, the API, the AI tools, a provider command and the MedElement import all end up here.
  def reset_confirmation_when_moved_to_another_day
    return unless will_save_change_to_starts_at? && status == 'confirmed' && !will_save_change_to_status?
    return unless moved_to_another_day_from?(starts_at_in_database)

    self.status = 'scheduled'
    self.attendance_confirmed_at = nil
  end

  def mark_local_medelement_cancellation
    return clear_medelement_local_only_cancellation if status != 'cancelled'
    return unless source != 'medelement' && will_save_change_to_status?
    return if medelement_provider_reconciled?
    return if custom_attributes.to_h['medelement_reception_code'].blank?
    # A local-only cancellation keeps the MedElement reception; sync reconciles it through its own marker.
    return if Integrations::Medelement::LocalCancellation.marked?(custom_attributes)

    self.custom_attributes = custom_attributes.to_h.merge(
      Integrations::Medelement::AppointmentSnapshotGuard::LOCAL_CANCELLATION_ATTRIBUTE => Time.current.iso8601
    )
  end

  # Re-opening a locally cancelled appointment makes it consistent with the still-active MedElement reception.
  def clear_medelement_local_only_cancellation
    return unless will_save_change_to_status? && Integrations::Medelement::LocalCancellation.marked?(custom_attributes)

    self.custom_attributes = custom_attributes.to_h.except(Integrations::Medelement::LocalCancellation::MARKER_KEY)
  end

  def sync_deferred_touch_enrollments
    Reminders::SyncEnrollmentService.new(remindable: self).perform
  end

  def retime_visit_touches
    return unless (@retime_changes_for_commit || saved_changes).keys.intersect?(%w[starts_at ends_at resource_id status])

    Reminders::RetimeVisitTouchesService.new(appointment: self).perform
  ensure
    @retime_changes_for_commit = nil
  end

  def cancel_deferred_touch_enrollments
    Reminders::SyncEnrollmentService.new(remindable: self).cancel_before_destroy!
  end

  def changed_attributes_payload
    (@updated_changes_for_commit.presence || previous_changes).except('updated_at', :updated_at)
  end

  def capture_updated_changes_for_commit
    @updated_changes_for_commit ||= {}
    @retime_changes_for_commit ||= {}
    saved_changes.each do |attribute, (previous_value, current_value)|
      original_value = @updated_changes_for_commit.key?(attribute) ? @updated_changes_for_commit.dig(attribute, 0) : previous_value
      @updated_changes_for_commit[attribute] = [original_value, current_value]
      @retime_changes_for_commit[attribute] = [original_value, current_value]
    end
  end

  def dispatch_created_event
    Rails.configuration.dispatcher.dispatch(
      APPOINTMENT_CREATED,
      Time.zone.now,
      appointment: self,
      performed_by: Current.executed_by,
      medelement_source_updated_at: medelement_source_updated_at,
      medelement_outbound_snapshot: medelement_outbound_snapshot
    )
  end

  def dispatch_updated_events
    changed_attributes = changed_attributes_payload
    return if changed_attributes.blank?

    Rails.configuration.dispatcher.dispatch(
      APPOINTMENT_UPDATED,
      Time.zone.now,
      appointment: self,
      performed_by: Current.executed_by,
      changed_attributes: changed_attributes,
      medelement_source_updated_at: medelement_source_updated_at,
      medelement_provider_reconciled: medelement_provider_reconciled?,
      medelement_outbound_snapshot: medelement_outbound_snapshot
    )

    dispatch_status_event(changed_attributes) if changed_attributes.key?('status')
  ensure
    @updated_changes_for_commit = nil
    @medelement_provider_reconciled = nil
  end

  def dispatch_status_event(changed_attributes)
    event_name = {
      'cancelled' => APPOINTMENT_CANCELLED,
      'completed' => APPOINTMENT_COMPLETED,
      'no_show' => APPOINTMENT_NO_SHOW
    }[status]

    return if event_name.blank?

    Rails.configuration.dispatcher.dispatch(
      event_name,
      Time.zone.now,
      appointment: self,
      performed_by: Current.executed_by,
      changed_attributes: changed_attributes,
      medelement_source_updated_at: medelement_source_updated_at,
      medelement_provider_reconciled: medelement_provider_reconciled?,
      medelement_outbound_snapshot: medelement_outbound_snapshot
    )
  end

  def medelement_provider_reconciled?
    @medelement_provider_reconciled == true
  end

  def medelement_source_updated_at
    updated_at&.utc&.iso8601(6)
  end

  def medelement_outbound_snapshot
    return unless medelement_outbound_actor?

    Integrations::Medelement::OutboundChangeService.appointment_event_snapshot(self)
  end

  def medelement_outbound_actor?
    actor = Current.executed_by
    actor.is_a?(User) ||
      (defined?(Captain::Assistant) && actor.is_a?(Captain::Assistant) && actor.account_id == account_id) ||
      (actor.is_a?(Channel::Whatsapp) && actor.account_id == account_id)
  end

  def assign_duration_min
    return if starts_at.blank? || ends_at.blank?

    return unless duration_min.blank? || duration_min.to_i <= 0

    self.duration_min = [((ends_at - starts_at) / 60).round,
                         Scheduling::Constants::MIN_DURATION_MINUTES].max
  end

  def associations_belong_to_account
    {
      company: company,
      contact: contact,
      patient_contact: patient_contact,
      conversation: conversation,
      crm_deal: crm_deal,
      created_by: created_by,
      owner: owner,
      service: service
    }.each do |name, record|
      next if record.blank?
      next if record_belongs_to_account?(record)

      errors.add(:"#{name}_id", 'must belong to the current account')
    end
  end

  def record_belongs_to_account?(record)
    return account.users.exists?(id: record.id) if record.is_a?(User)
    return false unless record.respond_to?(:account_id)

    record.account_id == account_id
  end

  def inherit_contact_owner
    return unless new_record?
    return if owner_id.present?

    self.owner = contact&.owner || resource&.user
  end

  def sync_contact_owner_from_owner
    return if contact.blank? || contact.owner_id == owner_id
    return if owner_id.present? && !account.users.exists?(id: owner_id)

    contact.sync_owner!(owner_id)
  end

  def stamp_crm_appointment_delivery_policy
    return unless crm_deal && crm_deal.account_id == account_id

    Crm::Appointments::DeliveryPolicy.stamp!(crm_deal)
  end

  def ends_after_starts
    return if starts_at.blank? || ends_at.blank?
    return if ends_at > starts_at

    errors.add(:ends_at, 'must be after starts_at')
  end

  def sync_account_id
    self.account_id = resource.account_id if resource.present?
  end
end
