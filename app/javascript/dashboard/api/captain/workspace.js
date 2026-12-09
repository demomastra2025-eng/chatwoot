/* global axios */
import ApiClient from '../ApiClient';

// The workspace's one AI agent: one read (summary) for the whole clinic
// screen, and the administrator's controls of its name, picture and switch.
// Every write answers with the same summary shape.
class CaptainWorkspace extends ApiClient {
  constructor() {
    super('captain', { accountScoped: true });
  }

  urlForAccount(accountId) {
    if (accountId !== undefined && accountId !== null && accountId !== '') {
      return `${this.apiVersion}/accounts/${accountId}/${this.resource}`;
    }
    return this.url;
  }

  summary(accountId) {
    return axios.get(
      `${this.urlForAccount(accountId)}/rollout/workspace_summary`
    );
  }

  updateProfile({ displayName }, accountId) {
    return axios.patch(`${this.urlForAccount(accountId)}/ai_agent_profile`, {
      ai_agent_profile: { display_name: displayName },
    });
  }

  updateAvatar(avatar, accountId) {
    const formData = new FormData();
    formData.append('avatar', avatar);

    return axios.patch(
      `${this.urlForAccount(accountId)}/ai_agent_profile/avatar`,
      formData,
      {
        headers: { 'Content-Type': 'multipart/form-data' },
      }
    );
  }

  deleteAvatar(accountId) {
    return axios.delete(
      `${this.urlForAccount(accountId)}/ai_agent_profile/avatar`
    );
  }

  setActive(active, accountId) {
    return axios.post(
      `${this.urlForAccount(accountId)}/ai_agent_profile/toggle`,
      {
        active: Boolean(active),
      }
    );
  }
}

export default new CaptainWorkspace();
