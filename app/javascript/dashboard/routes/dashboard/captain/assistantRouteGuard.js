import { canInspectCompiledPrompts } from 'dashboard/composables/captain/usePromptInspectorAccess';
import store from '../../../store';
import { isInternalAssistant } from '../../../store/captain/assistant';

// Internal assistants are gone from the product, so a link to one of their
// pages (an old bookmark, an observability event) behaves like a missing
// agent: the person lands on the agents gallery, never on a reduced page.
export const redirectHiddenAssistant = async to => {
  const assistantId = Number(to.params?.assistantId);
  if (!assistantId) {
    return true;
  }

  const loaded = store.state.captainAssistants?.records?.find(
    record => record.id === assistantId
  );
  let assistant = loaded;

  if (!assistant) {
    try {
      assistant = await store.dispatch('captainAssistants/show', assistantId);
    } catch {
      // A failed lookup keeps the page as it was: it shows its own error.
      return true;
    }
  }

  if (!isInternalAssistant(assistant)) {
    return true;
  }

  return {
    name: 'captain_agents_index',
    params: { accountId: to.params.accountId },
    replace: true,
  };
};

export default redirectHiddenAssistant;

export const redirectPlatformOnly = to =>
  canInspectCompiledPrompts({ currentUser: store.getters?.getCurrentUser })
    ? true
    : {
        name: 'captain_agents_index',
        params: { accountId: to.params.accountId },
        replace: true,
      };

// The page of one internal role is for the platform team: a clinic user who
// follows a link to it lands on the one AI agent screen without a request.
// The platform team still cannot open a hidden (internal) assistant.
export const redirectAgentPage = async to => {
  const platform = redirectPlatformOnly(to);
  if (platform !== true) return platform;
  return redirectHiddenAssistant(to);
};
