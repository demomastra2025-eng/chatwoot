class Crm::TaskType < ApplicationRecord
  self.table_name = 'crm_task_types'

  DEFAULT_ICON = 'i-lucide-list-todo'.freeze
  HEX_COLOR_FORMAT = /\A#[A-F0-9]{6}\z/i
  DEFAULT_COLOR = '#0D9488'.freeze
  STANDARD_COLORS = {
    'task' => '#0D9488',
    'call' => '#D97706',
    'meeting' => '#6366F1',
    'message' => '#2563EB',
    'touch' => '#E11D48'
  }.freeze
  STANDARD_COLORS_BY_KEY = STANDARD_COLORS.merge(
    'задача' => '#0D9488',
    'міндет' => '#0D9488',
    'звонок' => '#D97706',
    'қоңырау' => '#D97706',
    'встреча' => '#6366F1',
    'кездесу' => '#6366F1',
    'сообщение' => '#2563EB',
    'хабарлама' => '#2563EB',
    'reminder' => '#E11D48',
    'напоминание' => '#E11D48',
    'еске салу' => '#E11D48'
  ).freeze
  PALETTE_COLORS = %w[
    #0D9488 #D97706 #6366F1 #2563EB #E11D48
    #16A34A #9333EA #EA580C #0284C7 #64748B
  ].freeze

  belongs_to :account, class_name: '::Account'
  has_many :outcomes,
           -> { ordered },
           class_name: '::Crm::TaskOutcome',
           foreign_key: :task_type_id,
           inverse_of: :task_type,
           dependent: :restrict_with_exception
  has_many :tasks,
           class_name: '::Crm::Task',
           inverse_of: :task_type,
           dependent: :restrict_with_exception

  validates :name, :code, :icon, presence: true
  validates :color, presence: true, format: { with: HEX_COLOR_FORMAT }
  validates :code, uniqueness: { scope: :account_id }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  scope :ordered, -> { order(:position, :id) }
  scope :active, -> { where(active: true) }

  before_validation :normalize_attributes
  before_validation :assign_position, on: :create
  before_save :clear_other_defaults, if: :reassigning_default?

  def self.default_color_for(code: nil, name: nil)
    STANDARD_COLORS_BY_KEY[code.to_s.strip.downcase] ||
      STANDARD_COLORS_BY_KEY[name.to_s.strip.downcase] ||
      DEFAULT_COLOR
  end

  private

  def normalize_attributes
    self.name = name.to_s.strip
    self.code = Crm::CodeNormalizer.normalize(code.presence || name)
    self.icon = icon.to_s.strip.presence || DEFAULT_ICON
    normalize_color_attribute
    self.default = false unless active?
  end

  def normalize_color_attribute
    self.color = color.present? ? color.to_s.strip.upcase : self.class.default_color_for(code: code, name: name)
  end

  def assign_position
    return if position.present?

    self.position = account&.crm_task_types&.maximum(:position).to_i + 1
  end

  def clear_other_defaults
    account.crm_task_types.where.not(id: id).where(default: true).find_each do |task_type|
      task_type.update!(default: false)
    end
  end

  def reassigning_default?
    default? && active? && account.present? &&
      (new_record? || will_save_change_to_default? || will_save_change_to_active?)
  end
end
