require 'rails_helper'

RSpec.describe Crm::TaskType do
  let(:account) { create(:account) }

  describe 'color validation and defaults' do
    it 'assigns calm default colors for the five standard task types' do
      expected = {
        'task' => '#0D9488',
        'call' => '#D97706',
        'meeting' => '#6366F1',
        'message' => '#2563EB',
        'touch' => '#E11D48'
      }

      expected.each do |code, hex|
        record = create(:crm_task_type, account: account, code: code, name: code.capitalize, color: nil)
        expect(record.color).to eq(hex)
      end
    end

    it 'normalizes lowercase hex colors to uppercase' do
      record = create(:crm_task_type, account: account, code: 'vip', name: 'VIP', color: '#7c3aed')
      expect(record.color).to eq('#7C3AED')
    end

    it 'rejects invalid color strings' do
      record = build(:crm_task_type, account: account, code: 'bad', name: 'Bad', color: 'not-a-color')
      expect(record).not_to be_valid
      expect(record.errors[:color]).to be_present
    end

    it 'matches localized RU/EN/KK names when computing default color' do
      expect(described_class.default_color_for(name: 'Звонок')).to eq('#D97706')
      expect(described_class.default_color_for(name: 'Встреча')).to eq('#6366F1')
      expect(described_class.default_color_for(name: 'Сообщение')).to eq('#2563EB')
      expect(described_class.default_color_for(name: 'Напоминание')).to eq('#E11D48')
      expect(described_class.default_color_for(name: 'Кездесу')).to eq('#6366F1')
    end
  end
end
