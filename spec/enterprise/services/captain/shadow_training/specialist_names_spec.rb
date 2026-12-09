# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::SpecialistNames do
  def normalize(mention, *catalog)
    facts = catalog.each_with_index.map { |name, index| { 'ref' => "resource:#{index}", 'data' => { 'name' => name } } }
    described_class.new(facts).normalize_replies(ai_reply: mention, human_reply: mention)
  end

  {
    'Иванова-Сидорова А.Б.' => 'Иванова-Петрова А.Б.',
    'А.Б. Иванова-Петрова' => 'Иванова-Сидорова А.Б.',
    'Иванова - Сидорова А.Б.' => 'Сидорова Анна Борисовна',
    'Иванова А.Б.' => 'Иванова-Петрова Анна Борисовна',
    'Петрова-Иванова А.Б.' => 'Иванова-Петрова Анна Борисовна',
    'Иванова-Петрова Б.А.' => 'Иванова-Петрова Анна Борисовна',
    'Ли А.В.' => 'Де Ли Анна Викторовна',
    'Де Ким А.В.' => 'Де Ли Анна Викторовна'
  }.each do |mention, catalog|
    it "keeps #{mention} when the catalog contains #{catalog}" do
      expect(normalize(mention, catalog)).to eq(ai_reply: mention, human_reply: mention)
    end
  end

  {
    'Врач А.Б. Иванова-Петрова.' => 'Врач Иванова-Петрова Анна Борисовна.',
    'К врачу Ивановой-Петровой А. Б. в 12:00.' => 'К врачу Иванова-Петрова Анна Борисовна в 12:00.',
    'К врачу А.Б. Ивановой‑Петровой.' => 'К врачу Иванова-Петрова Анна Борисовна.'
  }.each do |mention, expected|
    it "matches every part of #{mention} including declensions" do
      catalog = 'Иванова-Петрова Анна Борисовна'
      expect(normalize(mention, catalog)).to eq(ai_reply: expected, human_reply: expected)
    end
  end

  it 'matches abbreviated catalog entries and surnames before or after initials' do
    expect(normalize('А.Б. Ивановой-Петровой', 'Иванова-Петрова А.Б.')).to eq(
      ai_reply: 'Иванова-Петрова А.Б.', human_reply: 'Иванова-Петрова А.Б.'
    )
    expect(normalize('А.В. Де Ли', 'Анна Викторовна Де Ли')).to eq(
      ai_reply: 'Анна Викторовна Де Ли', human_reply: 'Анна Викторовна Де Ли'
    )
  end

  {
    'Ли А.В.' => 'Ли Анна Викторовна',
    'А.В. Ким' => 'Анна Викторовна Ким',
    'И.И. Ли' => 'Ли Иван Иванович'
  }.each do |mention, catalog|
    it "expands #{mention} to the unique specialist" do
      expect(normalize(mention, catalog)).to eq(ai_reply: catalog, human_reply: catalog)
    end
  end
end
