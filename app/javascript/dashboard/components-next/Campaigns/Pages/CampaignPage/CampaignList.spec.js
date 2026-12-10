import { flushPromises, mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';

import { getProcessedTemplateParamEntries } from 'dashboard/helper/whatsappTemplateLibrary';
import kkCampaignLocale from 'dashboard/i18n/locale/kk/campaign.json';
import CampaignList from './CampaignList.vue';
import CampaignAnalyticsDialog from './CampaignAnalyticsDialog.vue';

const getAnalyticsMock = vi.fn(() =>
  Promise.resolve({
    data: {
      coverage_rate: 84,
      success_rate: 84,
      totals: {
        submitted: 129,
        delivered: 108,
        read: 70,
        failed: 19,
        skipped: 2,
      },
      deliveries: [],
      not_sent_contacts: [],
      errors: [],
      recent_runs: [],
      latest_run: null,
    },
  })
);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: { value: 'ru' },
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

vi.mock('dashboard/api/campaigns', () => ({
  default: {
    getAnalytics: (...args) => getAnalyticsMock(...args),
  },
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: vi.fn() }),
}));

const baseCampaign = {
  id: 42,
  title: 'ПРП у травматолога до 31.12',
  message: 'Здравствуйте! **Напоминаем** о скидке на приём.',
  campaign_type: 'one_off',
  campaign_status: 'completed',
  scheduled_at: 1765368000,
  inbox: {
    id: 7,
    name: 'WhatsApp Клиника',
    channel_type: 'Channel::Whatsapp',
    medium: '',
  },
  sender: { id: 3, name: 'Алия' },
  template_params: {
    name: 'intermedical_priem_vracha_v2',
    processed_params: {
      body: {
        1: 'Иван',
        2: '15.12',
        3: '10:00',
        4: 'Каб. 4',
        5: 'Доп.',
      },
    },
  },
  latest_run: {
    id: 99,
    status: 'completed',
    total_count: 129,
    processed_count: 129,
    successful_count: 108,
    failed_count: 19,
    skipped_count: 2,
    started_at: 1765368000,
  },
};

const mountList = (campaigns = [baseCampaign], props = {}) =>
  mount(CampaignList, {
    props: { campaigns, ...props },
    global: {
      mocks: { $t: key => key },
      stubs: {
        Icon: {
          props: ['icon'],
          template: '<span data-test="icon" :data-icon="icon" />',
        },
        Button: {
          props: [
            'icon',
            'variant',
            'color',
            'size',
            'title',
            'ariaLabel',
            'disabled',
            'isLoading',
          ],
          emits: ['click'],
          template:
            '<button type="button" :data-icon="icon" :data-variant="variant" :data-color="color" :title="title" @click="$emit(\'click\', $event)" />',
        },
      },
    },
  });

describe('CampaignList.vue', () => {
  it('renders exactly 5 columns with verbatim title, 1-line preview, no raw template or param pills', () => {
    const wrapper = mountList();

    const headers = wrapper.findAll('thead th');
    expect(headers).toHaveLength(5);

    const titleEl = wrapper.get('[data-test-id="campaign-row-title"]');
    expect(titleEl.text()).toBe('ПРП у травматолога до 31.12');
    expect(titleEl.classes()).not.toContain('capitalize');

    const previewEl = wrapper.get('[data-test-id="campaign-row-preview"]');
    expect(previewEl.text()).toBe(
      'Здравствуйте! Напоминаем о скидке на приём.'
    );

    const text = wrapper.text();
    expect(text).not.toContain('intermedical_priem_vracha_v2');
    expect(text).not.toContain('Intermedical Priem Vracha V2');
    expect(text).not.toContain('{{1}}');
    expect(text).not.toContain('Иван');
  });

  it('renders compact delivery 108 / 129 and shows failed count only when errors > 0', () => {
    const cleanCampaign = {
      ...baseCampaign,
      id: 43,
      latest_run: {
        ...baseCampaign.latest_run,
        successful_count: 129,
        failed_count: 0,
        skipped_count: 0,
      },
    };
    const wrapper = mountList([baseCampaign, cleanCampaign]);

    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(2);

    expect(
      rows[0].get('[data-test-id="campaign-row-delivery"]').text()
    ).toContain('108');
    expect(
      rows[0].get('[data-test-id="campaign-row-delivery"]').text()
    ).toContain('/ 129');
    expect(
      rows[0].get('[data-test-id="campaign-row-failed"]').text()
    ).toContain('19');
    expect(
      rows[0].get('[data-test-id="campaign-row-failed"]').text()
    ).toContain('2');

    expect(
      rows[1].get('[data-test-id="campaign-row-delivery"]').text()
    ).toContain('129');
    expect(rows[1].find('[data-test-id="campaign-row-failed"]').exists()).toBe(
      false
    );
  });

  it('renders quiet ghost slate action buttons without colored boxes and prevents row-click bubbling', async () => {
    const wrapper = mountList();

    const actionButtons = wrapper.findAll(
      '[data-test-id="campaign-row-actions"] button'
    );
    expect(actionButtons.length).toBeGreaterThanOrEqual(3);
    actionButtons.forEach(btn => {
      expect(btn.attributes('data-variant')).toBe('ghost');
      expect(btn.attributes('data-color')).toBe('slate');
    });

    await wrapper
      .get('button[data-icon="i-lucide-rotate-ccw"]')
      .trigger('click');
    expect(wrapper.emitted('retry')).toHaveLength(1);
    expect(wrapper.emitted('analytics')).toBeUndefined();

    await wrapper.get('button[data-icon="i-lucide-trash-2"]').trigger('click');
    expect(wrapper.emitted('delete')).toHaveLength(1);
    expect(wrapper.emitted('analytics')).toBeUndefined();

    await wrapper.get('tbody tr').trigger('click');
    expect(wrapper.emitted('analytics')).toHaveLength(1);
    expect(wrapper.emitted('analytics')[0][0].id).toBe(42);
  });

  it('shows scheduled_at for scheduled campaigns even when a previous run exists', () => {
    const scheduledCampaign = {
      ...baseCampaign,
      id: 44,
      campaign_status: 'active',
      scheduled_at: 1798718400, // 2026-12-31
      latest_run: {
        ...baseCampaign.latest_run,
        started_at: 1765368000, // earlier run
      },
    };
    const wrapper = mountList([scheduledCampaign]);
    const dateText = wrapper.get('[data-test-id="campaign-row-date"]').text();
    expect(dateText).toContain('31');
  });

  it('shows latest_run.started_at for executed campaigns when different from scheduled_at, and falls back to scheduled_at when started_at is missing', () => {
    const executedWithStart = {
      ...baseCampaign,
      id: 45,
      campaign_status: 'completed',
      scheduled_at: 1798718400, // Dec 31
      latest_run: {
        ...baseCampaign.latest_run,
        started_at: 1765368000, // Dec 10
      },
    };
    const executedWithoutStart = {
      ...baseCampaign,
      id: 46,
      campaign_status: 'completed',
      scheduled_at: 1798718400, // Dec 31
      latest_run: {
        ...baseCampaign.latest_run,
        started_at: null,
      },
    };
    const wrapper = mountList([executedWithStart, executedWithoutStart]);
    const dates = wrapper.findAll('[data-test-id="campaign-row-date"]');
    expect(dates[0].text()).toContain('10');
    expect(dates[1].text()).toContain('31');
  });

  it('shows template name and parameters inside CampaignAnalyticsDialog instead of the list', async () => {
    const wrapper = mount(CampaignAnalyticsDialog, {
      props: { selectedCampaign: baseCampaign },
      global: {
        mocks: { $t: key => key },
        stubs: {
          Dialog: {
            template: '<div><slot /></div>',
            methods: { open: vi.fn(), close: vi.fn() },
          },
          Button: true,
          Spinner: true,
        },
      },
    });

    await wrapper.vm.open();
    await flushPromises();

    const details = wrapper.get(
      '[data-test-id="campaign-analytics-template-details"]'
    );
    expect(details.text()).toContain('intermedical_priem_vracha_v2');
    expect(details.text()).toContain('Иван');
    expect(details.text()).toContain('15.12');
  });

  it('strips raw template placeholders and markdown wrappers while preserving underscores in codes and URLs', () => {
    const wrapper = mountList([
      {
        ...baseCampaign,
        message:
          '*Добрый день*, {{1}}! Код ABC_123. https://example.com/my_file',
      },
    ]);

    const preview = wrapper
      .find('[data-test-id="campaign-row-preview"]')
      .text();
    expect(preview).toBe(
      'Добрый день! Код ABC_123. https://example.com/my_file'
    );
    expect(preview).not.toContain('{{1}}');
  });

  it('extracts legacy flat and carousel template params for the analytics details modal', () => {
    const legacy = getProcessedTemplateParamEntries({
      processed_params: { name: 'Алия', date: '15.12', buttons: 'Да' },
    });
    expect(legacy.map(entry => `${entry.label}=${entry.value}`)).toEqual([
      '{{name}}=Алия',
      '{{date}}=15.12',
      '{{buttons}}=Да',
    ]);

    const legacyArray = getProcessedTemplateParamEntries({
      processed_params: ['Алия', '15.12'],
    });
    expect(legacyArray.map(entry => `${entry.label}=${entry.value}`)).toEqual([
      '{{1}}=Алия',
      '{{2}}=15.12',
    ]);

    const carousel = getProcessedTemplateParamEntries(
      {
        processed_params: {
          carousel: {
            cards: [
              {
                header: { media_name: 'promo.png' },
                body: { 1: 'Скидка 20%' },
                buttons: [{ parameter: 'PROMO20' }],
              },
            ],
          },
        },
      },
      {
        header: 'Заголовок',
        mediaName: 'Файл',
        button: 'Кнопка',
        card: 'Карточка',
        catalog: 'Каталог',
        catalogThumbnail: 'Товар на обложке',
      }
    );
    expect(carousel.map(entry => `${entry.label}=${entry.value}`)).toEqual([
      'Карточка 1 · Заголовок · Файл=promo.png',
      'Карточка 1 · {{1}}=Скидка 20%',
      'Карточка 1 · Кнопка 1=PROMO20',
    ]);

    const catalog = getProcessedTemplateParamEntries(
      {
        processed_params: {
          catalog: { thumbnail_product_retailer_id: 'SKU-42' },
        },
      },
      { catalog: 'Каталог', catalogThumbnail: 'Товар на обложке' }
    );
    expect(catalog.map(entry => `${entry.label}=${entry.value}`)).toEqual([
      'Каталог · Товар на обложке=SKU-42',
    ]);
  });

  it('provides Kazakh translations for campaign statuses and row actions', () => {
    expect(kkCampaignLocale.CAMPAIGN.SMS.CARD.STATUS.COMPLETED).toBe(
      'Аяқталды'
    );
    expect(kkCampaignLocale.CAMPAIGN.WHATSAPP.CARD.STATUS.CANCELLED).toBe(
      'Тоқтатылды'
    );
    expect(kkCampaignLocale.CAMPAIGN.OUTBOUND.CARD.CANCEL_CAMPAIGN).toBe(
      'Жіберілімді тоқтату'
    );
    expect(kkCampaignLocale.CAMPAIGN.OUTBOUND.CARD.LATEST_RUN.RETRY).toBe(
      'Қателерді қайта жіберу'
    );
  });

  it('hides retry button and shows neutral skipped label when retryable_contacts_count is 0', () => {
    const deletedOnlyCampaign = {
      ...baseCampaign,
      id: 47,
      latest_run: {
        ...baseCampaign.latest_run,
        successful_count: 10,
        total_count: 12,
        failed_count: 0,
        skipped_count: 2,
        retryable_contacts_count: 0,
      },
    };
    const wrapper = mountList([deletedOnlyCampaign]);
    expect(
      wrapper.find('button[data-icon="i-lucide-rotate-ccw"]').exists()
    ).toBe(false);
    const meta = wrapper.get('[data-test-id="campaign-row-failed"]');
    expect(meta.classes()).toContain('text-n-slate-11');
    expect(meta.text()).toContain('2');
  });
});
