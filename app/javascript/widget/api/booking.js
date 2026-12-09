import { API } from 'widget/helpers/axios';

const BASE_SEARCH_PARAMS = ['website_token', 'clinic_preset'];
const CONFIG_SEARCH_PARAMS = [...BASE_SEARCH_PARAMS, 'service_id'];

const getSearch = (allowedParams = BASE_SEARCH_PARAMS) => {
  const sourceParams = new URLSearchParams(window.location.search);
  const cleanParams = new URLSearchParams();

  allowedParams.forEach(key => {
    const value = sourceParams.get(key);
    if (value) {
      cleanParams.set(key, value);
    }
  });

  const locale =
    sourceParams.get('locale') || window.WOOT_WIDGET?.$root?.$i18n?.locale;
  if (locale) {
    cleanParams.set('locale', locale);
  }

  const query = cleanParams.toString();
  return query ? `?${query}` : '';
};

export default {
  getConfig() {
    return API.get(`/api/v1/widget/booking${getSearch(CONFIG_SEARCH_PARAMS)}`);
  },
  getSlots(params = {}, config = {}) {
    return API.get(`/api/v1/widget/booking/slots${getSearch()}`, {
      ...config,
      params,
    });
  },
  createBooking(payload = {}) {
    return API.post(`/api/v1/widget/booking${getSearch()}`, {
      booking: payload,
    });
  },
};
