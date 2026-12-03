import { shallowMount } from '@vue/test-utils';
import en from '../../../widget/i18n/locale/en.json';
import ru from '../../../widget/i18n/locale/ru.json';
import kk from '../../../widget/i18n/locale/kk.json';

vi.mock('dashboard/composables/store.js', () => ({
  useMapGetter: () => ({ value: {} }),
}));

describe('Branding footer', () => {
  it.each([en, ru, kk])(
    'renders the configured brand and URL',
    async locale => {
      window.globalConfig = {
        BRAND_NAME: 'Example Service',
        WIDGET_BRAND_URL: 'https://example.test',
        LOGO_THUMBNAIL: '/logo.svg',
      };
      vi.resetModules();
      const { default: Branding } = await import(
        '../../components/Branding.vue'
      );
      const wrapper = shallowMount(Branding, {
        global: {
          mocks: {
            $t: (key, values) => locale[key].replace('{brand}', values.brand),
            $store: { getters: {} },
          },
        },
      });
      expect(wrapper.text()).toContain('Example Service');
      expect(wrapper.get('img').attributes('alt')).toBe('Example Service');
      expect(wrapper.get('a').attributes('href')).toContain(
        'https://example.test/'
      );
      wrapper.unmount();
      delete window.globalConfig;
    }
  );
});
