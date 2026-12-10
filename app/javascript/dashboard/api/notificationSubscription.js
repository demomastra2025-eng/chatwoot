/* global axios */
import ApiClient from './ApiClient';

class NotificationSubscriptions extends ApiClient {
  constructor() {
    super('notification_subscriptions');
  }

  destroyByEndpoint(endpoint) {
    return axios.delete(this.url, { data: { endpoint } });
  }

  sendTestPush(endpoint) {
    return axios.post(`${this.url}/test`, endpoint ? { endpoint } : {});
  }
}

export default new NotificationSubscriptions();
