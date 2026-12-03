import { useBranding } from '../useBranding';
import { useMapGetter } from 'dashboard/composables/store.js';
import en from '../../../widget/i18n/locale/en.json';
import ru from '../../../widget/i18n/locale/ru.json';
import kk from '../../../widget/i18n/locale/kk.json';

vi.mock('dashboard/composables/store.js', () => ({ useMapGetter: vi.fn() }));

describe('named brand interpolation', () => {
  it('preserves special replacement characters and legacy words in a brand', () => {
    useMapGetter.mockReturnValue({
      value: { brandName: 'Example OneLink $&' },
    });
    expect(useBranding().interpolateBrand('Powered by {brand}')).toBe(
      'Powered by Example OneLink $&'
    );
  });
  it.each([en, ru, kk])(
    'uses the configured brand in powered-by copy',
    locale => {
      useMapGetter.mockReturnValue({ value: { brandName: 'Example Service' } });
      const { interpolateBrand } = useBranding();
      expect(interpolateBrand(locale.POWERED_BY)).toContain('Example Service');
      expect(interpolateBrand(locale.POWERED_BY)).not.toMatch(
        /onelink|chatwoot/i
      );
    }
  );

  it('uses installation name when brand name is absent', () => {
    useMapGetter.mockReturnValue({
      value: { installationName: 'Example Service' },
    });
    expect(useBranding().interpolateBrand('Powered by {brand}')).toBe(
      'Powered by Example Service'
    );
  });
});
