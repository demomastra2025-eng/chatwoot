/* global axios */
import ApiClient from './ApiClient';

class CallsJournalAPI extends ApiClient {
  constructor() {
    super('calls_journal', { accountScoped: true });
  }

  get({ inboxId, missedOnly, q, sortBy, page = 1, perPage = 25 } = {}) {
    const params = {
      page,
      per_page: perPage,
    };
    if (inboxId) params.inbox_id = inboxId;
    if (missedOnly) params.missed_only = true;
    if (q) params.q = q;
    if (sortBy) params.sort_by = sortBy;

    return axios.get(this.url, { params });
  }
}

export default new CallsJournalAPI();
