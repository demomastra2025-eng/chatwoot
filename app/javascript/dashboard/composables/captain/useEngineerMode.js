import { computed } from 'vue';

// Hidden SuperAdmin-only technical access (`?engineer=1` or `?engineer=true`).
// Never shown in the normal client workspace UI and never persisted in storage,
// so opening «Обзор» normally always renders the unified single-agent screen.
export const ENGINEER_MODE_QUERY = 'engineer';

export const queryAsksEngineerMode = query =>
  ['1', 'true'].includes(String(query?.[ENGINEER_MODE_QUERY] ?? ''));

export function useEngineerMode({ canInspectPrompts, route }) {
  const isEngineerMode = computed(
    () =>
      canInspectPrompts.value === true && queryAsksEngineerMode(route?.query)
  );

  return { isEngineerMode };
}

export default useEngineerMode;
