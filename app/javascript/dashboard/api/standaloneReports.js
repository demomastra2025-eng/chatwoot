/* global axios */
import ApiClient from './ApiClient';

class StandaloneReportsAPI extends ApiClient {
  constructor() {
    super('reports', { accountScoped: true, apiVersion: 'v1' });
  }

  getCalls({ fromDate, toDate, inboxId } = {}) {
    const params = { from_date: fromDate, to_date: toDate };
    if (inboxId !== undefined && inboxId !== null && inboxId !== '') {
      params.inbox_id = inboxId;
    }
    return axios.get(`${this.url}/calls`, { params });
  }

  getLeads({ fromDate, toDate } = {}) {
    return axios.get(`${this.url}/leads`, {
      params: { from_date: fromDate, to_date: toDate },
    });
  }

  getAiAgents({ fromDate, toDate, assistantId, includeBenefit } = {}) {
    const params = {
      from_date: fromDate,
      to_date: toDate,
      assistant_id: assistantId,
    };
    if (includeBenefit) {
      params.include_benefit = true;
    }
    return axios.get(`${this.url}/ai_agents`, { params });
  }

  getDailyResponse({ fromDate, toDate, inboxId, businessHours } = {}) {
    const params = { from_date: fromDate, to_date: toDate };
    if (inboxId !== undefined && inboxId !== null && inboxId !== '') {
      params.inbox_id = inboxId;
    }
    if (businessHours === true || businessHours === 'true') {
      params.business_hours = true;
    }
    return axios.get(`${this.url}/daily_response`, { params });
  }
}

export default new StandaloneReportsAPI();
