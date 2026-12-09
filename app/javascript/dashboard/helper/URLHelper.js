export const frontendURL = (path, params) => {
  const queryEntries = Object.entries(params || {}).filter(
    ([, value]) => value !== undefined && value !== null && value !== ''
  );
  const stringifiedParams = queryEntries.length
    ? `${path.includes('?') ? '&' : '?'}${new URLSearchParams(queryEntries)}`
    : '';
  return `/app/${path}${stringifiedParams}`;
};

// "all" is the "All statuses" page status of the list header; it is carried
// through conversation links and the back link like any concrete status.
const CONVERSATION_STATUSES = ['open', 'pending', 'snoozed', 'resolved', 'all'];
const CONVERSATION_ASSIGNEE_TYPES = ['me', 'unassigned', 'all'];

const normalizeConversationStatus = status => {
  return CONVERSATION_STATUSES.includes(status) ? status : undefined;
};

const normalizeConversationAssigneeType = assigneeType => {
  return CONVERSATION_ASSIGNEE_TYPES.includes(assigneeType)
    ? assigneeType
    : undefined;
};

const currentConversationStatusFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return normalizeConversationStatus(params.get('status'));
};

const currentConversationAssigneeTypeFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return normalizeConversationAssigneeType(
    params.get('assignee_type') || params.get('assigneeType')
  );
};

const currentCrmDealContextFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return {};
  }

  const params = new URLSearchParams(window.location.search);
  return {
    crmPipelineId: params.get('crm_pipeline_id') || params.get('crmPipelineId'),
    crmStageId: params.get('crm_stage_id') || params.get('crmStageId'),
  };
};

const currentAppointmentContextFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return {};
  }

  const params = new URLSearchParams(window.location.search);
  return {
    appointmentStatus:
      params.get('appointment_status') || params.get('appointmentStatus'),
  };
};

const currentConversationScopesFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return {};
  }

  const params = new URLSearchParams(window.location.search);
  return {
    labelsScope: params.get('labels_scope') || params.get('labelsScope'),
    teamScope: params.get('team_scope') || params.get('teamScope'),
  };
};

const truthyQueryValue = value =>
  value === true || value === 'true' || value === '1' || value === 1;

const currentConversationUnreadFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return truthyQueryValue(params.get('unread') || params.get('unreadOnly'))
    ? 'true'
    : undefined;
};

const currentConversationWaitingForCallbackFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return truthyQueryValue(
    params.get('waiting_for_callback') || params.get('waitingForCallback')
  )
    ? 'true'
    : undefined;
};

const currentConversationCallsOnlyFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return truthyQueryValue(params.get('calls_only') || params.get('callsOnly'))
    ? 'true'
    : undefined;
};

const currentConversationAwaitingReplyFromLocation = () => {
  if (typeof window === 'undefined' || !window.location?.search) {
    return undefined;
  }

  const params = new URLSearchParams(window.location.search);
  return truthyQueryValue(
    params.get('awaiting_reply') || params.get('awaitingReply')
  )
    ? 'true'
    : undefined;
};

const conversationQuery = (options = {}) => {
  const {
    status,
    assigneeType,
    defaultAssigneeType,
    crmPipelineId,
    crmStageId,
    appointmentStatus,
    labelsScope,
    teamScope,
    unread,
    waitingForCallback,
    callsOnly,
    awaitingReply,
  } = options;
  const normalizedAssigneeType =
    normalizeConversationAssigneeType(assigneeType) ??
    currentConversationAssigneeTypeFromLocation() ??
    normalizeConversationAssigneeType(defaultAssigneeType);
  const currentCrmDealContext = currentCrmDealContextFromLocation();
  const currentAppointmentContext = currentAppointmentContextFromLocation();
  const currentConversationScopes = currentConversationScopesFromLocation();
  const hasUnreadOption = unread !== undefined;
  let unreadQueryValue = currentConversationUnreadFromLocation();
  if (hasUnreadOption) {
    unreadQueryValue = truthyQueryValue(unread) ? 'true' : undefined;
  }
  const hasWaitingForCallbackOption = waitingForCallback !== undefined;
  let waitingForCallbackQueryValue =
    currentConversationWaitingForCallbackFromLocation();
  if (hasWaitingForCallbackOption) {
    waitingForCallbackQueryValue = truthyQueryValue(waitingForCallback)
      ? 'true'
      : undefined;
  }
  const hasCallsOnlyOption = callsOnly !== undefined;
  let callsOnlyQueryValue = currentConversationCallsOnlyFromLocation();
  if (hasCallsOnlyOption) {
    callsOnlyQueryValue = truthyQueryValue(callsOnly) ? 'true' : undefined;
  }
  const hasAwaitingReplyOption = awaitingReply !== undefined;
  let awaitingReplyQueryValue = currentConversationAwaitingReplyFromLocation();
  if (hasAwaitingReplyOption) {
    awaitingReplyQueryValue = truthyQueryValue(awaitingReply)
      ? 'true'
      : undefined;
  }

  return {
    status:
      normalizeConversationStatus(status) ??
      currentConversationStatusFromLocation(),
    assignee_type: normalizedAssigneeType,
    crm_pipeline_id: crmPipelineId || currentCrmDealContext.crmPipelineId,
    crm_stage_id: crmStageId || currentCrmDealContext.crmStageId,
    appointment_status:
      appointmentStatus || currentAppointmentContext.appointmentStatus,
    labels_scope: labelsScope || currentConversationScopes.labelsScope,
    team_scope: teamScope || currentConversationScopes.teamScope,
    unread: unreadQueryValue,
    waiting_for_callback: waitingForCallbackQueryValue,
    calls_only: callsOnlyQueryValue,
    awaiting_reply: awaitingReplyQueryValue,
  };
};

const appendQueryToPath = (path, query = {}) => {
  const queryEntries = Object.entries(query).filter(
    ([, value]) => value !== undefined && value !== null && value !== ''
  );

  if (!queryEntries.length) {
    return path;
  }

  return `${path}?${new URLSearchParams(queryEntries).toString()}`;
};

export const conversationUrl = ({
  accountId,
  activeInbox,
  id,
  label,
  teamId,
  conversationType = '',
  foldersId,
  status,
  assigneeType,
  crmPipelineId,
  crmStageId,
  appointmentStatus,
  labelsScope,
  teamScope,
  unread,
  waitingForCallback,
  callsOnly,
  awaitingReply,
  communicationThread = false,
}) => {
  if (communicationThread) {
    let threadUrl = `accounts/${accountId}/communication_threads/${id}`;
    if (label) {
      threadUrl = `accounts/${accountId}/label/${label}/conversations/${id}`;
    } else if (teamId) {
      threadUrl = `accounts/${accountId}/team/${teamId}/conversations/${id}`;
    } else if (foldersId && foldersId !== 0) {
      threadUrl = `accounts/${accountId}/custom_view/${foldersId}/conversations/${id}`;
    }
    return appendQueryToPath(
      threadUrl,
      conversationQuery({
        status,
        assigneeType,
        defaultAssigneeType: 'all',
        crmPipelineId,
        crmStageId,
        appointmentStatus,
        labelsScope,
        teamScope,
        unread,
        waitingForCallback,
        callsOnly,
        awaitingReply,
      })
    );
  }
  let url = `accounts/${accountId}/conversations/${id}`;
  if (activeInbox) {
    url = `accounts/${accountId}/inbox/${activeInbox}/conversations/${id}`;
  } else if (label) {
    url = `accounts/${accountId}/label/${label}/conversations/${id}`;
  } else if (teamId) {
    url = `accounts/${accountId}/team/${teamId}/conversations/${id}`;
  } else if (foldersId && foldersId !== 0) {
    url = `accounts/${accountId}/custom_view/${foldersId}/conversations/${id}`;
  } else if (conversationType === 'mention') {
    url = `accounts/${accountId}/mentions/conversations/${id}`;
  } else if (conversationType === 'participating') {
    url = `accounts/${accountId}/participating/conversations/${id}`;
  } else if (conversationType === 'unattended') {
    url = `accounts/${accountId}/unattended/conversations/${id}`;
  }
  return appendQueryToPath(
    url,
    conversationQuery({
      status,
      assigneeType,
      crmPipelineId,
      crmStageId,
      appointmentStatus,
      labelsScope,
      teamScope,
      unread,
      waitingForCallback,
      callsOnly,
      awaitingReply,
    })
  );
};

export const conversationListPageURL = ({
  accountId,
  conversationType = '',
  inboxId,
  label,
  teamId,
  customViewId,
  status,
  assigneeType,
  crmPipelineId,
  crmStageId,
  appointmentStatus,
  labelsScope,
  teamScope,
  unread,
  waitingForCallback,
  callsOnly,
  awaitingReply,
  communicationThread = false,
}) => {
  if (communicationThread) {
    let threadListUrl = `accounts/${accountId}/communication_threads`;
    if (label) {
      threadListUrl = `accounts/${accountId}/label/${label}`;
    } else if (teamId) {
      threadListUrl = `accounts/${accountId}/team/${teamId}`;
    } else if (customViewId) {
      threadListUrl = `accounts/${accountId}/custom_view/${customViewId}`;
    }
    return frontendURL(
      appendQueryToPath(
        threadListUrl,
        conversationQuery({
          status,
          assigneeType,
          defaultAssigneeType: 'all',
          crmPipelineId,
          crmStageId,
          appointmentStatus,
          labelsScope,
          teamScope,
          unread,
          waitingForCallback,
          callsOnly,
          awaitingReply,
        })
      )
    );
  }
  let url = `accounts/${accountId}/dashboard`;
  if (label) {
    url = `accounts/${accountId}/label/${label}`;
  } else if (teamId) {
    url = `accounts/${accountId}/team/${teamId}`;
  } else if (inboxId) {
    url = `accounts/${accountId}/inbox/${inboxId}`;
  } else if (customViewId) {
    url = `accounts/${accountId}/custom_view/${customViewId}`;
  } else if (conversationType) {
    const urlMap = {
      mention: 'mentions/conversations',
      participating: 'participating/conversations',
      unattended: 'unattended/conversations',
    };
    url = `accounts/${accountId}/${urlMap[conversationType]}`;
  }
  return frontendURL(
    appendQueryToPath(
      url,
      conversationQuery({
        status,
        assigneeType,
        crmPipelineId,
        crmStageId,
        appointmentStatus,
        labelsScope,
        teamScope,
        unread,
        waitingForCallback,
        callsOnly,
        awaitingReply,
      })
    )
  );
};

export const isValidURL = value => {
  /* eslint-disable no-useless-escape */
  const URL_REGEX =
    /^https?:\/\/(?:www\.)?[-a-zA-Z0-9@:%._\+~#=]{1,256}\.[a-zA-Z0-9()]{1,6}\b([-a-zA-Z0-9()@:%_\+.~#?&//=]*)$/gm;
  return URL_REGEX.test(value);
};

export const getArticleSearchURL = ({
  host,
  portalSlug,
  pageNumber,
  locale,
  status,
  authorId,
  categorySlug,
  sort,
  query,
}) => {
  const queryParams = new URLSearchParams({});

  const params = {
    page: pageNumber,
    locale,
    status,
    author_id: authorId,
    category_slug: categorySlug,
    sort,
    query,
  };

  Object.entries(params).forEach(([key, value]) => {
    if (value !== null && value !== undefined) {
      queryParams.set(key, value);
    }
  });

  return `${host}/${portalSlug}/articles?${queryParams.toString()}`;
};

export const hasValidAvatarUrl = avatarUrl => {
  try {
    const { host: avatarUrlHost } = new URL(avatarUrl);
    const isFromGravatar = ['www.gravatar.com', 'gravatar'].includes(
      avatarUrlHost
    );
    return avatarUrl && !isFromGravatar;
  } catch (error) {
    return false;
  }
};

export const timeStampAppendedURL = dataUrl => {
  const url = new URL(dataUrl);
  if (!url.searchParams.has('t')) {
    url.searchParams.append('t', Date.now());
  }

  return url.toString();
};

export const getHostNameFromURL = url => {
  try {
    return new URL(url).hostname;
  } catch (error) {
    return null;
  }
};

/**
 * Extracts filename from a URL
 * @param {string} url - The URL to extract filename from
 * @returns {string} - The extracted filename or original URL if extraction fails
 */
export const extractFilenameFromUrl = url => {
  if (!url || typeof url !== 'string') return url;

  try {
    const urlObj = new URL(url);
    const pathname = urlObj.pathname;
    const filename = pathname.split('/').pop();
    return filename || url;
  } catch (error) {
    // If URL parsing fails, try to extract filename using regex
    const match = url.match(/\/([^/?#]+)(?:[?#]|$)/);
    return match ? match[1] : url;
  }
};

/**
 * Normalizes a comma/newline separated list of domains
 * @param {string} domains - The comma/newline separated list of domains
 * @returns {string} - The normalized list of domains
 * - Converts newlines to commas
 * - Trims whitespace
 * - Lowercases entries
 * - Removes empty values
 * - De-duplicates while preserving original order
 */
export const sanitizeAllowedDomains = domains => {
  if (!domains) return '';

  const tokens = domains
    .replace(/\r\n/g, '\n')
    .replace(/\s*\n\s*/g, ',')
    .split(',')
    .map(d => d.trim().toLowerCase())
    .filter(d => d.length > 0);

  // De-duplicate while preserving order using Set and filter index
  const seen = new Set();
  const unique = tokens.filter(d => {
    if (seen.has(d)) return false;
    seen.add(d);
    return true;
  });

  return unique.join(',');
};
