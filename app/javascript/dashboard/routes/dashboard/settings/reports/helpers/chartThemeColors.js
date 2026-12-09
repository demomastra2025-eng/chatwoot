const LIGHT_FALLBACK_CHANNELS = {
  '--blue-9': '39 129 246',
  '--blue-11': '8 109 224',
  '--teal-9': '18 165 148',
  '--teal-11': '0 133 115',
  '--amber-9': '255 197 61',
  '--amber-11': '171 100 0',
  '--iris-9': '91 91 214',
  '--ruby-9': '229 70 102',
  '--solid-2': '255 255 255',
};

const DARK_FALLBACK_CHANNELS = {
  ...LIGHT_FALLBACK_CHANNELS,
  '--blue-11': '126 182 255',
  '--teal-11': '11 216 182',
  '--amber-11': '255 202 22',
  '--solid-2': '29 30 36',
};

const DEFAULT_RGB_CHANNELS = '39 129 246';

const isDarkThemeActive = () => {
  if (typeof document === 'undefined') return false;
  return Boolean(
    document.body?.classList?.contains('dark') ||
      document.documentElement?.classList?.contains('dark')
  );
};

const extractRgbChannels = rawValue => {
  if (!rawValue) return null;
  const trimmed = String(rawValue).trim();
  if (!trimmed || trimmed.includes('var(')) return null;

  const rgbFuncMatch = trimmed.match(
    /^rgba?\(\s*(\d{1,3})\s*[,\s]\s*(\d{1,3})\s*[,\s]\s*(\d{1,3})/i
  );
  if (rgbFuncMatch) {
    return `${rgbFuncMatch[1]}, ${rgbFuncMatch[2]}, ${rgbFuncMatch[3]}`;
  }

  const tripleMatch = trimmed.match(
    /^(\d{1,3})\s*[,\s]\s*(\d{1,3})\s*[,\s]\s*(\d{1,3})(?:\s*\/\s*[\d.]+%?)?$/
  );
  if (tripleMatch) {
    return `${tripleMatch[1]}, ${tripleMatch[2]}, ${tripleMatch[3]}`;
  }

  return null;
};

const readCssCustomProperty = normalizedToken => {
  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return '';
  }

  const candidates = [document.body, document.documentElement].filter(Boolean);
  for (let idx = 0; idx < candidates.length; idx += 1) {
    const raw = window
      .getComputedStyle(candidates[idx])
      .getPropertyValue(normalizedToken)
      .trim();
    if (raw) return raw;
  }

  return '';
};

export const resolveCssRgbToken = (tokenName, alpha) => {
  const normalizedToken = tokenName.startsWith('--')
    ? tokenName
    : `--${tokenName}`;
  const computedValue = readCssCustomProperty(normalizedToken);
  const fallbacks = isDarkThemeActive()
    ? DARK_FALLBACK_CHANNELS
    : LIGHT_FALLBACK_CHANNELS;
  const channels =
    extractRgbChannels(computedValue) ||
    extractRgbChannels(fallbacks[normalizedToken]) ||
    extractRgbChannels(DEFAULT_RGB_CHANNELS);

  if (typeof alpha === 'number' && Number.isFinite(alpha) && alpha < 1) {
    return `rgba(${channels}, ${alpha})`;
  }

  return `rgb(${channels})`;
};

export const observeThemeChange = onChange => {
  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return () => {};
  }

  const cleanups = [];

  if (typeof MutationObserver !== 'undefined') {
    const observer = new MutationObserver(() => {
      onChange();
    });
    const config = { attributes: true, attributeFilter: ['class', 'style'] };
    if (document.body) observer.observe(document.body, config);
    if (document.documentElement) {
      observer.observe(document.documentElement, config);
    }
    cleanups.push(() => observer.disconnect());
  }

  if (typeof window.matchMedia === 'function') {
    const mediaQuery = window.matchMedia('(prefers-color-scheme: dark)');
    if (typeof mediaQuery?.addEventListener === 'function') {
      mediaQuery.addEventListener('change', onChange);
      cleanups.push(() => mediaQuery.removeEventListener('change', onChange));
    }
  }

  return () => {
    cleanups.forEach(fn => fn());
  };
};
