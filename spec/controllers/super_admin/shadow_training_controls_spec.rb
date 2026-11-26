require 'rails_helper'

RSpec.describe 'SuperAdmin shadow training controls', type: :request do
  let(:account) { create(:account) }
  let(:super_admin) { create(:super_admin) }

  before do
    sign_in(super_admin, scope: :super_admin)
    # Request specs exercise the real ERB; browser tests compile the stylesheet separately.
    allow(ViteRuby.instance.manifest).to receive(:resolve_entries).and_return(scripts: [], imports: [], stylesheets: [])
  end

  def save_settings(settings, tokens: SuperAdmin::AccountFormState.tokens_for(account))
    patch super_admin_account_path(account), params: { account: { shadow_training_settings: settings }, form_state: tokens }
  end

  it 'renders controls and current-month counters on the account page' do
    get super_admin_account_path(account)

    expect(response).to have_http_status(:ok)
    document = Nokogiri::HTML(response.body)
    expect(document.at_css('[data-testid="shadow-training-form"]')).to be_present
    expect(document.css('#shadow-training-mode option').map { |option| option['value'] }).to eq(%w[auto off maintenance ramp_up custom])
    expect(document.at_css('[data-testid="shadow-training-spend"]').text).to include('0', '$', '₸')
  end

  it 'saves and redraws a manual override with the checkbox disabled' do
    save_settings({ mode: 'custom', percentage: '35', ramp_up_days: '30', auto_transition: '0' })

    expect(response).to have_http_status(:redirect)
    expect(account.reload.shadow_training_settings).to include(
      'mode' => 'custom', 'percentage' => 35, 'ramp_up_days' => 30, 'auto_transition' => false
    )
    get super_admin_account_path(account)
    document = Nokogiri::HTML(response.body)
    expect(document.at_css('#shadow-training-mode option[selected]')['value']).to eq('custom')
    expect(document.at_css('#shadow-training-percentage')['value']).to eq('35')
    expect(document.at_css('#shadow-training-auto')['checked']).to be_nil
  end

  it 'keeps a more recent change when an old form is submitted' do
    tokens = SuperAdmin::AccountFormState.tokens_for(account)
    account.update!(shadow_training_settings: { mode: 'maintenance' })

    save_settings({ mode: 'ramp_up', percentage: '100' }, tokens: tokens)

    expect(response).to have_http_status(:redirect)
    expect(account.reload.shadow_training_settings).to eq('mode' => 'maintenance')
    expect(flash[:alert]).to be_present
  end

  it 'starts an explicit ramp-up at the time it is enabled, ignoring submitted start times' do
    freeze_time do
      save_settings({ mode: 'ramp_up', ramp_up_started_at: '2000-01-01T00:00:00Z' })
      expect(account.reload.shadow_training_settings['ramp_up_started_at']).to eq(Time.current.iso8601)
    end
  end

  it 'rejects an out-of-range percentage without changing the saved settings' do
    save_settings({ mode: 'custom', percentage: '101' })

    expect(response).to have_http_status(:unprocessable_content)
    expect(account.reload.shadow_training_settings).to eq({})
  end

  it 'preserves shadow settings when an older unrelated account form has no shadow token' do
    account.update!(shadow_training_settings: { mode: 'maintenance' })
    tokens = SuperAdmin::AccountFormState.tokens_for(account).except('shadow_training')
    patch super_admin_account_path(account), params: { account: { name: 'Renamed' }, form_state: tokens }
    expect(response).to have_http_status(:redirect)
    expect(account.reload.name).to eq('Renamed')
    expect(account.shadow_training_settings).to eq('mode' => 'maintenance')
  end

  it 'displays fair verifiable accuracy and uncertain count in the shadow training summary' do
    user = create(:user, account: account)
    assistant = create(:captain_assistant, account: account)
    %w[equivalent equivalent equivalent equivalent discrepancy uncertain uncertain].each do |verdict|
      conv = create(:conversation, account: account)
      inbound = create(:message, conversation: conv, sender: conv.contact, content: 'Цена?')
      human = create(:message, conversation: conv, sender: user, message_type: :outgoing, content: '10 000 тг')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conv, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '10 000 тг', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: { 'verdict' => verdict, 'category' => verdict == 'discrepancy' ? 'price' : verdict }
      )
    end

    get super_admin_account_path(account)
    expect(response).to have_http_status(:ok)
    document = Nokogiri::HTML(response.body)
    expect(document.at_css('[data-testid="shadow-training-accuracy"]').text.squish).to eq('80% (4 / 5)')
    expect(document.at_css('[data-testid="shadow-training-uncertain"]').text.squish).to eq('2')
  end

  it 'displays fractional accuracy without truncation and factual_errors breakdown for 1/3' do
    user = create(:user, account: account)
    assistant = create(:captain_assistant, account: account)
    [
      %w[equivalent equivalent],
      %w[discrepancy price],
      %w[discrepancy availability],
      %w[uncertain uncertain]
    ].each do |verdict, category|
      conv = create(:conversation, account: account)
      inbound = create(:message, conversation: conv, sender: conv.contact, content: 'График?')
      human = create(:message, conversation: conv, sender: user, message_type: :outgoing, content: '09:00-11:00')
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conv, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'с 14:00', status: 'completed', completed_at: Time.current,
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] },
        comparison: { 'verdict' => verdict, 'category' => category }
      )
    end

    get super_admin_account_path(account)
    expect(response).to have_http_status(:ok)
    document = Nokogiri::HTML(response.body)
    expect(document.at_css('[data-testid="shadow-training-accuracy"]').text.squish).to eq('33.33% (1 / 3)')
    expect(document.at_css('[data-testid="shadow-training-uncertain"]').text.squish).to eq('1')
    expected_errors = [
      "#{I18n.t('super_admin.shadow_training.categories.price', locale: :ru)}: 1",
      "#{I18n.t('super_admin.shadow_training.categories.specialist', locale: :ru)}: 0",
      "#{I18n.t('super_admin.shadow_training.categories.rules', locale: :ru)}: 0",
      "#{I18n.t('super_admin.shadow_training.categories.availability', locale: :ru)}: 1"
    ].join(' · ')
    expect(document.at_css('[data-testid="shadow-training-factual-errors"]').text.squish).to eq(expected_errors)
  end
end
