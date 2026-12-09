/* global axios */
import ApiClient from './ApiClient';

const getTimeOffset = () => -new Date().getTimezoneOffset() / 60;

class ReportsAPI extends ApiClient {
  constructor() {
    super('reports', { accountScoped: true, apiVersion: 'v2' });
  }

  getReports({
    metric,
    from,
    to,
    type = 'account',
    id,
    inboxId,
    groupBy,
    businessHours,
    timezone,
  }) {
    return axios.get(`${this.url}`, {
      params: {
        metric,
        since: from,
        until: to,
        type,
        id,
        ...(inboxId ? { inbox_id: inboxId } : {}),
        group_by: groupBy,
        business_hours: businessHours,
        timezone_offset: getTimeOffset(),
        ...(timezone ? { timezone } : {}),
      },
    });
  }

  // eslint-disable-next-line default-param-last
  getSummary(since, until, type, id, groupBy, businessHours, options = {}) {
    const resolvedType = type ?? 'account';
    const { timezone, prevSince, prevUntil, inboxId } = options || {};
    return axios.get(`${this.url}/summary`, {
      params: {
        since,
        until,
        type: resolvedType,
        id,
        ...(inboxId ? { inbox_id: inboxId } : {}),
        group_by: groupBy,
        business_hours: businessHours,
        timezone_offset: getTimeOffset(),
        ...(timezone ? { timezone } : {}),
        ...(prevSince !== undefined ? { prev_since: prevSince } : {}),
        ...(prevUntil !== undefined ? { prev_until: prevUntil } : {}),
      },
    });
  }

  getConversationMetric(type = 'account', page = 1) {
    return axios.get(`${this.url}/conversations`, {
      params: {
        type,
        page,
      },
    });
  }

  getAgentReports({ from: since, to: until, businessHours }) {
    return axios.get(`${this.url}/agents`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getConversationsSummaryReports({ from: since, to: until, businessHours }) {
    return axios.get(`${this.url}/conversations_summary`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getConversationTrafficCSV({ daysBefore = 6 } = {}) {
    return axios.get(`${this.url}/conversation_traffic`, {
      params: { timezone_offset: getTimeOffset(), days_before: daysBefore },
    });
  }

  getLabelReports({ from: since, to: until, businessHours }) {
    return axios.get(`${this.url}/labels`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getInboxReports({ from: since, to: until, businessHours }) {
    return axios.get(`${this.url}/inboxes`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getInboxSummary({ since, until, businessHours } = {}) {
    return axios.get(`${this.baseUrl()}/summary_reports/inbox`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getTeamReports({ from: since, to: until, businessHours }) {
    return axios.get(`${this.url}/teams`, {
      params: { since, until, business_hours: businessHours },
    });
  }

  getBotMetrics({ from, to } = {}) {
    return axios.get(`${this.url}/bot_metrics`, {
      params: { since: from, until: to },
    });
  }

  getBotSummary({ from, to, groupBy, businessHours } = {}) {
    return axios.get(`${this.url}/bot_summary`, {
      params: {
        since: from,
        until: to,
        type: 'account',
        group_by: groupBy,
        business_hours: businessHours,
      },
    });
  }

  getEndToEnd(params = {}) {
    return axios.get(`${this.url}/end_to_end`, { params });
  }

  getEndToEndCsv(params = {}) {
    return axios.get(`${this.url}/end_to_end_csv`, {
      params,
      responseType: 'text',
    });
  }
}

export default new ReportsAPI();
