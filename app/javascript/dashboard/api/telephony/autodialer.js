/* global axios */
import ApiClient from '../ApiClient';

class AutodialerAPI extends ApiClient {
  constructor() {
    super('telephony/autodialer', { accountScoped: true });
  }

  getSettings() {
    return axios
      .get(this.url)
      .then(response => response.data?.payload || response.data);
  }

  updateSettings(autodialer) {
    return axios
      .patch(this.url, { autodialer })
      .then(response => response.data?.payload || response.data);
  }

  refreshClip(language) {
    return axios
      .post(`${this.url}/clips/${encodeURIComponent(language)}/refresh`)
      .then(response => response.data?.payload || response.data);
  }

  fetchClipBlob(language, { signal } = {}) {
    return axios
      .get(`${this.url}/clips/${encodeURIComponent(language)}`, {
        responseType: 'blob',
        signal,
      })
      .then(response => response.data);
  }

  getAttempts(
    { days = 7, limit = 25, status = '', beforeId = null } = {},
    { signal } = {}
  ) {
    const params = { days, limit };
    if (status) {
      params.status = status;
    }
    if (beforeId !== null && beforeId !== undefined && beforeId !== '') {
      params.before_id = beforeId;
    }
    const config = signal ? { params, signal } : { params };
    return axios.get(`${this.url}/attempts`, config).then(response => ({
      payload: response.data?.payload || [],
      meta: response.data?.meta || { next_before_id: null },
    }));
  }

  getStats({ days = 7 } = {}, { signal } = {}) {
    const config = signal ? { params: { days }, signal } : { params: { days } };
    return axios
      .get(`${this.url}/stats`, config)
      .then(response => response.data?.payload || { total: 0, by_status: {} });
  }
}

export default new AutodialerAPI();
