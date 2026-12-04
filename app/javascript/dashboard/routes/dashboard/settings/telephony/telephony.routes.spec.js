import { describe, expect, it } from 'vitest';
import { FEATURE_FLAGS } from '../../../../featureFlags';
import telephonyRoutes from './telephony.routes';

describe('telephony.routes', () => {
  it('defines standalone telephony index and autodialer routes for administrators', () => {
    const parentRoute = telephonyRoutes.routes[0];
    expect(parentRoute.path).toContain('settings/telephony');

    const indexRoute = parentRoute.children.find(
      child => child.name === 'settings_telephony_index'
    );
    expect(indexRoute).toBeDefined();
    expect(indexRoute.path).toBe('');
    expect(indexRoute.meta).toEqual({
      featureFlag: FEATURE_FLAGS.INBOX_MANAGEMENT,
      permissions: ['administrator'],
    });

    const autodialerRoute = parentRoute.children.find(
      child => child.name === 'settings_telephony_autodialer'
    );
    expect(autodialerRoute).toBeDefined();
    expect(autodialerRoute.path).toBe('autodialer');
    expect(autodialerRoute.props).toEqual({ initialTab: 'autodialer' });
    expect(autodialerRoute.redirect).toBeUndefined();
    expect(autodialerRoute.meta).toEqual({
      featureFlag: FEATURE_FLAGS.INBOX_MANAGEMENT,
      permissions: ['administrator'],
    });
  });
});
