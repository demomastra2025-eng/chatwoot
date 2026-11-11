<script setup>
import { provide, onUnmounted } from 'vue';
import { routeLocationKey } from 'vue-router';
import AgentReadiness from './AgentReadiness.vue';

// Story sandbox transport only. The product component always uses the account API.
const previous = window.axios;
provide(routeLocationKey, { params: { accountId: 1 } });
const demo = {
  accuracy: 86,
  evaluated: 57,
  percentage: 10,
  stage_clean: 18,
  open_critical: 0,
  can_advance: false,
  counters: { equivalent: 42, success: 9, takeover: 2, exemplar: 8, error: 2 },
  pause: {},
};
window.axios = {
  get: async () => ({ data: demo }),
  post: async () => ({ data: { ...demo, percentage: 0 } }),
};
onUnmounted(() => {
  window.axios = previous;
});
</script>

<template>
  <Story title="Captain/Readiness">
    <Variant title="Preliminary score and staged launch">
      <AgentReadiness :assistant-id="1" assistant-name="AI" can-advance />
    </Variant>
  </Story>
</template>
