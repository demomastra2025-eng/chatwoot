import { computed } from 'vue';
import { useMapGetter, useStore } from 'dashboard/composables/store.js';
import { useAccount } from 'dashboard/composables/useAccount';
import { useConfig } from 'dashboard/composables/useConfig';
import { useCamelCase } from 'dashboard/composables/useTransformKeys';
import { useAlert } from 'dashboard/composables';
import { useI18n } from 'vue-i18n';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import TasksAPI from 'dashboard/api/captain/tasks';
import { CAPTAIN_ERROR_TYPES } from 'dashboard/composables/captain/constants';
import {
  readOwnedDraft,
  resolveMatchingDraftContext,
} from 'dashboard/helper/draftHelper';

export function useCaptain() {
  const store = useStore();
  const { t } = useI18n();
  const {
    accountId,
    isCloudFeatureEnabled,
    currentAccount,
    isOnChatwootCloud,
  } = useAccount();
  const { isEnterprise } = useConfig();
  const uiFlags = useMapGetter('accounts/getUIFlags');
  const currentChat = useMapGetter('getSelectedChat');
  const replyMode = useMapGetter('draftMessages/getReplyEditorMode');
  const storeAccountId = useMapGetter('getCurrentAccountId');
  const currentUser = useMapGetter('getCurrentUser');
  const currentUserId = useMapGetter('getCurrentUserID');
  const getDraftRecord = useMapGetter('draftMessages/getRecord');
  const getDraftMessage = useMapGetter('draftMessages/get');
  const activeDraftContext = useMapGetter(
    'draftMessages/getActiveDraftContext'
  );
  const draftConversationId = computed(() => currentChat.value?.id);
  const matchingDraftContext = computed(() =>
    resolveMatchingDraftContext(
      activeDraftContext.value,
      currentChat.value,
      replyMode.value
    )
  );
  const conversationId = computed(() => {
    // The dialog of a person who has none yet has no conversation.
    if (currentChat.value?.is_draft) return null;
    if (matchingDraftContext.value?.targetConversationId != null) {
      return matchingDraftContext.value.targetConversationId;
    }
    if (currentChat.value?.is_communication_thread) {
      return (
        currentChat.value?.active_reply_channel_conversation_id ||
        currentChat.value?.active_reply_channel?.conversation_id ||
        currentChat.value?.conversation_ids?.[0] ||
        currentChat.value?.id
      );
    }
    return currentChat.value?.id;
  });
  const resolvedAccountId = computed(() => {
    if (storeAccountId.value != null && storeAccountId.value !== '') {
      return storeAccountId.value;
    }
    if (Number.isFinite(accountId?.value)) {
      return accountId.value;
    }
    return currentAccount.value?.id ?? null;
  });
  const resolvedUserId = computed(
    () => currentUser.value?.id ?? currentUserId.value ?? null
  );
  const ownedDraft = computed(() =>
    readOwnedDraft({
      getRecord: getDraftRecord.value,
      getMessage: getDraftMessage.value,
      chat: currentChat.value,
      conversationId: draftConversationId.value,
      replyType: replyMode.value,

      entityKind: matchingDraftContext.value?.entityKind,
      contactId: matchingDraftContext.value?.contactId,
      accountId: resolvedAccountId.value,
      userId: resolvedUserId.value,
    })
  );
  const draftMessage = computed(() => ownedDraft.value.message);

  // === Feature Flags ===
  const captainEnabled = computed(() => {
    return isCloudFeatureEnabled(FEATURE_FLAGS.CAPTAIN);
  });

  const captainTasksEnabled = computed(() => {
    return isCloudFeatureEnabled(FEATURE_FLAGS.CAPTAIN_TASKS);
  });

  // The reply-box AI writing tools (improve, tone, grammar, suggest reply,
  // summarize, follow-up) and AI Assist in Cmd+K. Account admins switch them
  // off with "Text improvement" (captain_features.text_improvement); an unset
  // value keeps them on. A legacy captain_features.editor value from the old
  // per-feature switch is ignored. Label suggestions have their own switch.
  const captainTextImprovementEnabled = computed(() => {
    const accountSettings = currentAccount.value?.settings || {};
    const captainFeatures = accountSettings.captain_features || {};

    return (
      captainTasksEnabled.value && captainFeatures.text_improvement !== false
    );
  });

  // === Limits (Enterprise) ===
  const captainLimits = computed(() => {
    return currentAccount.value?.limits?.captain;
  });

  const documentLimits = computed(() => {
    if (captainLimits.value?.documents) {
      return useCamelCase(captainLimits.value.documents);
    }
    return null;
  });

  const responseLimits = computed(() => {
    if (captainLimits.value?.responses) {
      return useCamelCase(captainLimits.value.responses);
    }
    return null;
  });

  const tokenLimits = computed(() => {
    if (captainLimits.value?.tokens) {
      return useCamelCase(captainLimits.value.tokens);
    }
    return null;
  });

  const isFetchingLimits = computed(() => uiFlags.value.isFetchingLimits);

  const fetchLimits = async ({ silent = true } = {}) => {
    if (isEnterprise && isOnChatwootCloud.value) {
      try {
        return await store.dispatch('accounts/limits', { silent });
      } catch (error) {
        useAlert(error.message || t('GENERAL_SETTINGS.UPDATE.ERROR'));
        return null;
      }
    }

    return Promise.resolve();
  };

  // === Error Handling ===
  /**
   * Handles API errors and displays appropriate error messages.
   * Silently returns for aborted requests.
   * @param {Error} error - The error object from the API call.
   */
  const handleAPIError = error => {
    if (
      error.name === CAPTAIN_ERROR_TYPES.ABORT_ERROR ||
      error.name === CAPTAIN_ERROR_TYPES.CANCELED_ERROR
    ) {
      return;
    }
    const errorMessage =
      error.response?.data?.error ||
      t('INTEGRATION_SETTINGS.OPEN_AI.GENERATE_ERROR');
    useAlert(errorMessage);
  };

  /**
   * Classifies API error types for downstream analytics.
   * @param {Error} error
   * @returns {string}
   */
  const getErrorType = error => {
    if (
      error.name === CAPTAIN_ERROR_TYPES.ABORT_ERROR ||
      error.name === CAPTAIN_ERROR_TYPES.CANCELED_ERROR
    ) {
      return CAPTAIN_ERROR_TYPES.ABORTED;
    }
    if (error.response?.status) {
      return `${CAPTAIN_ERROR_TYPES.HTTP_PREFIX}${error.response.status}`;
    }
    return CAPTAIN_ERROR_TYPES.API_ERROR;
  };

  // === Task Methods ===
  /**
   * Rewrites content with a specific operation.
   * @param {string} content - The content to rewrite.
   * @param {string} operation - The operation (fix_spelling_grammar, casual, professional, expand, shorten, improve, etc).
   * @param {Object} [options={}] - Additional options.
   * @param {AbortSignal} [options.signal] - AbortSignal to cancel the request.
   * @returns {Promise<{message: string, followUpContext?: Object}>} The rewritten content and optional follow-up context.
   */
  const rewriteContent = async (content, operation, options = {}) => {
    const resolvedContent = content || draftMessage.value;
    if (!resolvedContent) {
      return { message: '' };
    }
    try {
      const result = await TasksAPI.rewrite(
        {
          content: resolvedContent,
          operation,
          conversationId: options.conversationId ?? conversationId.value,
        },
        options.signal
      );
      const {
        data: {
          message: generatedMessage,
          follow_up_context: followUpContext,
          request_id: requestId,
          error: backendError,
        },
      } = result;
      if (!generatedMessage && backendError) {
        useAlert(backendError);
        return { message: '', errorType: CAPTAIN_ERROR_TYPES.API_ERROR };
      }
      return {
        message: generatedMessage,
        followUpContext,
        ...(requestId ? { requestId } : {}),
      };
    } catch (error) {
      handleAPIError(error);
      return { message: '', errorType: getErrorType(error) };
    }
  };

  /**
   * Summarizes a conversation.
   * @param {Object} [options={}] - Additional options.
   * @param {AbortSignal} [options.signal] - AbortSignal to cancel the request.
   * @returns {Promise<{message: string, followUpContext?: Object}>} The summary and optional follow-up context.
   */
  const summarizeConversation = async (options = {}) => {
    try {
      const result = await TasksAPI.summarize(
        conversationId.value,
        options.signal
      );
      const {
        data: {
          message: generatedMessage,
          follow_up_context: followUpContext,
          request_id: requestId,
          error: backendError,
        },
      } = result;
      if (!generatedMessage && backendError) {
        useAlert(backendError);
        return { message: '', errorType: CAPTAIN_ERROR_TYPES.API_ERROR };
      }
      return {
        message: generatedMessage,
        followUpContext,
        ...(requestId ? { requestId } : {}),
      };
    } catch (error) {
      handleAPIError(error);
      return { message: '', errorType: getErrorType(error) };
    }
  };

  /**
   * Starts a background reply suggestion run for the conversation.
   * The backend answers 202 with a SuggestionState (queued or running); the
   * draft is delivered later by the cable `result` event or the status GET.
   * No alert is shown: the caller renders a notice card from the error.
   * @param {Object} [options={}] - Additional options.
   * @param {string|number} [options.conversationId] - Conversation to run for. Defaults to the current one.
   * @param {AbortSignal} [options.signal] - AbortSignal to cancel the request.
   * @returns {Promise<{state: Object}|{errorCode: string|null, error: string|null, errorType: string}>}
   */
  const startReplySuggestion = async (options = {}) => {
    try {
      const result = await TasksAPI.replySuggestion(
        options.conversationId ?? conversationId.value,
        options.signal
      );
      const state = result?.data;
      if (!state?.suggestion_request_id) {
        return {
          errorCode: null,
          error: null,
          errorType: CAPTAIN_ERROR_TYPES.API_ERROR,
        };
      }
      return { state };
    } catch (error) {
      return {
        errorCode: error.response?.data?.error_code || null,
        error: error.response?.data?.error || null,
        errorType: getErrorType(error),
      };
    }
  };

  /**
   * Reads the reply suggestion state of the current user from the backend.
   * Without `suggestionRequestId` it returns the newest unconsumed state of the
   * conversation, with it that exact run.
   * @param {Object} [options={}]
   * @param {string|number} [options.conversationId] - Defaults to the current conversation.
   * @param {string} [options.suggestionRequestId] - A specific run to read.
   * @param {AbortSignal} [options.signal]
   * @returns {Promise<{suggestion: Object|null, failed?: boolean, notFound?: boolean}>}
   */
  const getReplySuggestionStatus = async (options = {}) => {
    try {
      const result = await TasksAPI.replySuggestionStatus(
        {
          conversationId: options.conversationId ?? conversationId.value,
          suggestionRequestId: options.suggestionRequestId,
        },
        options.signal
      );
      return { suggestion: result?.data?.suggestion || null };
    } catch (error) {
      return {
        suggestion: null,
        failed: true,
        notFound: error.response?.status === 404,
      };
    }
  };

  /**
   * Asks the backend to stop a queued or running reply suggestion.
   * @param {Object} options
   * @param {string|number} [options.conversationId] - Defaults to the current conversation.
   * @param {string} options.suggestionRequestId - The run to cancel.
   * @returns {Promise<{ok: boolean, status?: string}>}
   */
  const cancelReplySuggestion = async ({
    conversationId: targetConversationId,
    suggestionRequestId,
  } = {}) => {
    try {
      const result = await TasksAPI.cancelReplySuggestion({
        conversationId: targetConversationId ?? conversationId.value,
        suggestionRequestId,
      });
      return { ok: true, status: result?.data?.status };
    } catch {
      return { ok: false };
    }
  };

  /**
   * Sends a follow-up message to refine a previous AI task result.
   * @param {Object} options - The follow-up options.
   * @param {Object} options.followUpContext - The follow-up context from a previous task.
   * @param {string} options.message - The follow-up message/request from the user.
   * @param {AbortSignal} [options.signal] - AbortSignal to cancel the request.
   * @returns {Promise<{message: string, followUpContext: Object}>} The follow-up response and updated context.
   */
  const followUp = async ({ followUpContext, message, signal }) => {
    try {
      const result = await TasksAPI.followUp(
        { followUpContext, message, conversationId: conversationId.value },
        signal
      );
      const {
        data: {
          message: generatedMessage,
          follow_up_context: updatedContext,
          request_id: requestId,
          error: backendError,
        },
      } = result;
      if (!generatedMessage && backendError) {
        useAlert(backendError);
        return {
          message: '',
          followUpContext,
          errorType: CAPTAIN_ERROR_TYPES.API_ERROR,
        };
      }
      return {
        message: generatedMessage,
        followUpContext: updatedContext,
        ...(requestId ? { requestId } : {}),
      };
    } catch (error) {
      handleAPIError(error);
      return {
        message: '',
        followUpContext,
        errorType: getErrorType(error),
      };
    }
  };

  /**
   * Processes an AI event. Routes to the appropriate method based on type.
   * @param {string} [type='improve'] - The type of AI event to process.
   * @param {string} [content=''] - The content to process.
   * @param {Object} [options={}] - Additional options.
   * @param {AbortSignal} [options.signal] - AbortSignal to cancel the request.
   * @returns {Promise<{message: string, followUpContext?: Object}>} The generated message and optional follow-up context.
   */
  const processEvent = async (type = 'improve', content = '', options = {}) => {
    if (type === 'summarize') {
      return summarizeConversation(options);
    }
    if (type === 'reply_suggestion') {
      return startReplySuggestion(options);
    }
    // All other types are rewrite operations
    return rewriteContent(content, type, options);
  };

  return {
    // Feature flags
    captainEnabled,
    captainTasksEnabled,
    captainTextImprovementEnabled,

    // Limits (Enterprise)
    captainLimits,
    documentLimits,
    responseLimits,
    tokenLimits,
    fetchLimits,
    isFetchingLimits,

    // Conversation context
    draftMessage,
    currentChat,
    conversationId,

    // Task methods
    rewriteContent,
    summarizeConversation,
    startReplySuggestion,
    getReplySuggestionStatus,
    cancelReplySuggestion,
    followUp,
    processEvent,
  };
}
