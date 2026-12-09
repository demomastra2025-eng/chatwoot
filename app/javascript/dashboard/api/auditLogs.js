/* global axios */

import ApiClient from './ApiClient';

class AuditLogs extends ApiClient {
  constructor() {
    super('audit_logs', { accountScoped: true });
  }

  get({ page, q, from, to, actionType, auditableType } = {}) {
    const params = {};
    if (page) params.page = page;
    if (q) params.q = q;
    if (from) params.from = from;
    if (to) params.to = to;
    if (actionType) params.action_type = actionType;
    if (auditableType) params.auditable_type = auditableType;

    return axios.get(this.url, { params });
  }
}

export default new AuditLogs();
