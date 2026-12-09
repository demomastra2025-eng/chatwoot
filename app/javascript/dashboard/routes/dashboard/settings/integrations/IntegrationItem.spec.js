import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import IntegrationItem from './IntegrationItem.vue';
import en from 'dashboard/i18n/locale/en/integrationApps.json';
import settings from 'dashboard/i18n/locale/en/integrations.json';
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: 1 } }),
}));
vi.mock('shared/composables/useBranding', () => ({
  useBranding: () => ({ replaceInstallationName: value => value }),
}));

describe('Meta CAPI card', () => {
  it('replaces the healthy badge and exposes error and test mode', () => {
    const wrapper = mount(IntegrationItem, {
      props: {
        id: 'meta_capi',
        name: 'Meta CAPI',
        enabled: true,
        hooks: [
          {
            status: true,
            settings: {
              last_sync_error: 'Meta CAPI invalid_token (HTTP 400, code 190)',
              last_sync_error_at: '2026-11-11T02:00:00Z',
              test_event_code: 'TEST1',
            },
          },
        ],
      },
      global: {
        plugins: [
          createI18n({
            legacy: false,
            locale: 'en',
            messages: { en: { ...en, ...settings } },
          }),
        ],
        stubs: { RouterLink: { template: '<a><slot /></a>' } },
      },
    });
    expect(wrapper.text()).toContain(
      en.INTEGRATION_APPS.META_CAPI.DELIVERY_ERROR
    );
    expect(wrapper.text()).toContain(en.INTEGRATION_APPS.META_CAPI.TEST_MODE);
    expect(wrapper.text()).not.toContain(
      settings.INTEGRATION_SETTINGS.STATUS.ACTIVE
    );
    expect(wrapper.find('.bg-n-ruby-3').exists()).toBe(true);
  });

  it('renders only a single status badge without repeating status text in the footer', () => {
    const wrapper = mount(IntegrationItem, {
      props: {
        id: 'medelement',
        name: 'MedElement',
        description: 'Clinic integration',
        enabled: false,
      },
      global: {
        plugins: [
          createI18n({
            legacy: false,
            locale: 'en',
            messages: { en: { ...en, ...settings } },
          }),
        ],
        stubs: { RouterLink: { template: '<a><slot /></a>' } },
      },
    });
    expect(wrapper.text()).toContain(
      settings.INTEGRATION_SETTINGS.STATUS.INACTIVE
    );
    expect(wrapper.text()).not.toContain(en.INTEGRATION_APPS.STATUS.DISABLED);
  });
});
