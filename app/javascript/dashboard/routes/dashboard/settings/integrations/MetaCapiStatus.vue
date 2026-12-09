<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import Banner from 'dashboard/components-next/banner/Banner.vue';

const props = defineProps({
  hook: { type: Object, default: null },
  testEventCode: { type: String, default: undefined },
});
const { t, locale } = useI18n();
const error = computed(
  () => props.hook?.status && props.hook?.settings?.last_sync_error
);
const reason = computed(() => {
  const value = error.value || '';
  if (value.includes('invalid_token'))
    return t('INTEGRATION_APPS.META_CAPI.INVALID_TOKEN');
  if (value.includes('rate_limit'))
    return t('INTEGRATION_APPS.META_CAPI.RATE_LIMIT');
  if (value.includes('network')) return t('INTEGRATION_APPS.META_CAPI.NETWORK');
  return t('INTEGRATION_APPS.META_CAPI.DELIVERY_ERROR');
});
const timestamp = computed(() => {
  const date = new Date(props.hook?.settings?.last_sync_error_at);
  return Number.isNaN(date.getTime()) ? '' : date.toLocaleString(locale.value);
});
const testMode = computed(() =>
  (props.testEventCode ?? props.hook?.settings?.test_event_code ?? '').trim()
);
</script>

<template>
  <div v-if="error || testMode" class="flex flex-col gap-3" role="status">
    <Banner v-if="error" color="ruby"> {{ reason }} {{ timestamp }} </Banner>
    <Banner v-if="testMode" color="amber">
      {{ $t('INTEGRATION_APPS.META_CAPI.TEST_MODE') }}
    </Banner>
  </div>
</template>
