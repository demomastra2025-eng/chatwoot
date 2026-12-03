/**
 * Composable for branding-related utilities
 * Provides methods to customize text with installation-specific branding
 */
import { useMapGetter } from 'dashboard/composables/store.js';

export function useBranding() {
  const globalConfig = useMapGetter('globalConfig/get');
  /**
   * Replaces legacy/default brand names in text with the installation name from global config
   * @param {string} text - The text to process
   * @returns {string} - Text with the default brand token replaced by installation name
   */
  const replaceInstallationName = text => {
    if (!text) return text;

    const installationName = globalConfig.value?.installationName;
    if (!installationName) return text;

    return text.replace(/(?:OneLink|Chatwoot)/g, installationName);
  };

  const interpolateBrand = (text, brandName) => {
    if (!text) return text;
    const config = globalConfig.value || {};
    const brand =
      brandName ||
      config.brandName ||
      config.installationName ||
      'Customer Support';
    return text.includes('{brand}')
      ? text.replaceAll('{brand}', () => brand)
      : replaceInstallationName(text);
  };

  return {
    interpolateBrand,
    replaceInstallationName,
  };
}
