/* eslint no-console: 0 */
/* global axios */
import ApiClient from '../ApiClient';

export const buildCreatePayload = ({
  message,
  isPrivate,
  contentAttributes,
  echoId,
  files,
  ccEmails = '',
  bccEmails = '',
  toEmails = '',
  mailSubject = '',
  templateParams,
  extraParams = {},
}) => {
  const appendExtraParams = payload => {
    Object.entries(extraParams).forEach(([key, value]) => {
      if (value === undefined || value === null || value === '') return;

      const normalizedValue =
        typeof value === 'object' ? JSON.stringify(value) : value;
      if (payload instanceof FormData) {
        payload.append(key, normalizedValue);
      } else {
        payload[key] = value;
      }
    });
  };

  let payload;
  if (files && files.length !== 0) {
    payload = new FormData();
    if (message) {
      payload.append('content', message);
    }
    files.forEach(file => {
      payload.append('attachments[]', file);
    });
    payload.append('private', isPrivate);
    payload.append('echo_id', echoId);
    payload.append('cc_emails', ccEmails);
    payload.append('bcc_emails', bccEmails);

    if (toEmails) {
      payload.append('to_emails', toEmails);
    }
    if (mailSubject) {
      payload.append('mail_subject', mailSubject);
    }
    if (contentAttributes) {
      payload.append('content_attributes', JSON.stringify(contentAttributes));
    }
    if (templateParams) {
      payload.append('template_params', JSON.stringify(templateParams));
    }
  } else {
    payload = {
      content: message,
      private: isPrivate,
      echo_id: echoId,
      content_attributes: contentAttributes,
      cc_emails: ccEmails,
      bcc_emails: bccEmails,
      to_emails: toEmails,
      mail_subject: mailSubject || undefined,
      template_params: templateParams,
    };
  }
  appendExtraParams(payload);
  return payload;
};

class MessageApi extends ApiClient {
  constructor() {
    super('conversations', { accountScoped: true });
  }

  create({
    conversationId,
    message,
    private: isPrivate,
    contentAttributes,
    echo_id: echoId,
    files,
    ccEmails = '',
    bccEmails = '',
    toEmails = '',
    mailSubject = '',
    templateParams,
  }) {
    return axios({
      method: 'post',
      url: `${this.url}/${conversationId}/messages`,
      data: buildCreatePayload({
        message,
        isPrivate,
        contentAttributes,
        echoId,
        files,
        ccEmails,
        bccEmails,
        toEmails,
        mailSubject,
        templateParams,
      }),
    });
  }

  delete(conversationID, messageId) {
    return axios.delete(`${this.url}/${conversationID}/messages/${messageId}`);
  }

  update(conversationId, messageId, payload) {
    return axios.patch(
      `${this.url}/${conversationId}/messages/${messageId}`,
      payload
    );
  }

  retry(conversationID, messageId) {
    return axios.post(
      `${this.url}/${conversationID}/messages/${messageId}/retry`
    );
  }

  getPreviousMessages({ conversationId, after, before, around, aroundLimit }) {
    const params = {};
    if (around) {
      params.around = around;
      if (aroundLimit) params.around_limit = aroundLimit;
    } else {
      if (before !== undefined && before !== null) params.before = before;
      if (after && Number(after) !== Number(before)) {
        params.after = after;
      }
    }
    return axios.get(`${this.url}/${conversationId}/messages`, { params });
  }

  searchMessages(conversationId, { q, limit } = {}, config = {}) {
    const params = { q };
    if (limit) params.limit = limit;

    return axios.get(`${this.url}/${conversationId}/messages/search`, {
      ...config,
      params,
    });
  }

  translateMessage(conversationId, messageId, targetLanguage) {
    return axios.post(
      `${this.url}/${conversationId}/messages/${messageId}/translate`,
      {
        target_language: targetLanguage,
      }
    );
  }

  reactToMessage(conversationId, messageId, emoji) {
    return axios.post(
      `${this.url}/${conversationId}/messages/${messageId}/react`,
      {
        emoji,
      }
    );
  }
}

export default new MessageApi();
