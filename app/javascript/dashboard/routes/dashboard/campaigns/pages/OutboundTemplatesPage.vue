<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { useMapGetter } from 'dashboard/composables/store';
import { INBOX_TYPES, TWILIO_CHANNEL_MEDIUM } from 'dashboard/helper/inbox';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import OutboundWorkspaceLayout from 'dashboard/components-next/Outbound/OutboundWorkspaceLayout.vue';
import CannedHome from '../../settings/canned/Index.vue';
import WhatsAppTemplatesPage from '../../settings/inbox/settingsPage/WhatsAppTemplatesPage.vue';
import WhatsAppFlowsPage from '../../settings/inbox/settingsPage/WhatsAppFlowsPage.vue';

const { t } = useI18n();
const route = useRoute();
const getOutboundCampaignInboxes = useMapGetter(
  'inboxes/getOutboundCampaignInboxes'
);

const cannedHomeRef = ref(null);
// Quick replies, WhatsApp templates, and WhatsApp Flows are separate entries
// of the settings hub, so the route decides which one this page shows.
const activeTabId = computed(() => {
  if (route.name === 'outbound_whatsapp_templates_index') return 'whatsapp';
  if (route.name === 'outbound_whatsapp_flows_index') return 'whatsapp_flows';
  return 'free_text';
});
const selectedWhatsAppInboxId = ref(null);

const whatsAppInboxes = computed(() =>
  (getOutboundCampaignInboxes.value || []).filter(
    inbox =>
      inbox.channel_type === INBOX_TYPES.WHATSAPP ||
      (inbox.channel_type === INBOX_TYPES.TWILIO &&
        inbox.medium === TWILIO_CHANNEL_MEDIUM.WHATSAPP)
  )
);
const selectedWhatsAppInbox = computed(() => {
  return (
    whatsAppInboxes.value.find(
      inbox => Number(inbox.id) === Number(selectedWhatsAppInboxId.value)
    ) || null
  );
});
const whatsAppInboxOptions = computed(() =>
  whatsAppInboxes.value.map(inbox => ({
    value: inbox.id,
    label: inbox.name,
  }))
);

const pageTitle = computed(() => {
  if (activeTabId.value === 'whatsapp') {
    return t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.TITLE');
  }
  if (activeTabId.value === 'whatsapp_flows') {
    return t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.TITLE');
  }
  return t('OUTBOUND_WORKSPACE.TEMPLATES.FREE_TEXT.TITLE');
});
const pageDescription = computed(() => {
  if (activeTabId.value === 'whatsapp_flows') {
    return t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.DESCRIPTION');
  }
  return '';
});

watch(
  whatsAppInboxes,
  inboxes => {
    const queryInboxId = Number(route.query?.inboxId);
    if (
      queryInboxId &&
      inboxes.some(inbox => Number(inbox.id) === queryInboxId)
    ) {
      selectedWhatsAppInboxId.value = queryInboxId;
      return;
    }
    if (
      !inboxes.some(
        inbox => Number(inbox.id) === Number(selectedWhatsAppInboxId.value)
      )
    ) {
      selectedWhatsAppInboxId.value = inboxes[0]?.id || null;
    }
  },
  { immediate: true }
);
</script>

<template>
  <CannedHome
    v-if="activeTabId === 'free_text'"
    ref="cannedHomeRef"
    :title="pageTitle"
  />

  <WhatsAppTemplatesPage
    v-else-if="activeTabId === 'whatsapp' && selectedWhatsAppInbox"
    :inbox="selectedWhatsAppInbox"
    :title="pageTitle"
    :inbox-options="whatsAppInboxOptions"
    :selected-inbox-id="selectedWhatsAppInboxId"
    @update:selected-inbox-id="selectedWhatsAppInboxId = $event"
  />

  <section
    v-else-if="activeTabId === 'whatsapp'"
    class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1"
  >
    <DsPageHeader :title="pageTitle" />
    <div
      class="flex flex-1 flex-col items-center justify-center px-6 py-12 text-center"
    >
      <p class="mb-1 text-base font-medium text-n-slate-12">
        {{ $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.EMPTY_TITLE') }}
      </p>
      <p class="mb-0 text-sm text-n-slate-11">
        {{ $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.EMPTY_DESCRIPTION') }}
      </p>
    </div>
  </section>

  <OutboundWorkspaceLayout
    v-else
    :title="pageTitle"
    :description="pageDescription"
  >
    <div class="grid gap-4 pt-2">
      <div v-if="!whatsAppInboxes.length" class="py-12 text-center">
        <p class="mb-1 text-base font-medium text-n-slate-12">
          {{ $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.EMPTY_TITLE') }}
        </p>
        <p class="mb-0 text-sm text-n-slate-11">
          {{
            $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.EMPTY_DESCRIPTION')
          }}
        </p>
      </div>

      <template v-else>
        <div
          v-if="whatsAppInboxOptions.length > 1"
          class="flex flex-wrap items-center gap-2.5"
        >
          <label
            for="outbound-whatsapp-template-inbox"
            class="text-xs font-medium text-n-slate-11"
          >
            {{ $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.INBOX_LABEL') }}:
          </label>
          <div class="w-64">
            <ComboBox
              id="outbound-whatsapp-template-inbox"
              v-model="selectedWhatsAppInboxId"
              :options="whatsAppInboxOptions"
              :placeholder="
                $t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.INBOX_PLACEHOLDER')
              "
              class="[&>div>button]:bg-n-alpha-black2 [&>div>button:not(.focused)]:dark:outline-n-weak [&>div>button:not(.focused)]:hover:!outline-n-slate-6"
            />
          </div>
        </div>

        <WhatsAppFlowsPage
          v-if="selectedWhatsAppInbox"
          :inbox="selectedWhatsAppInbox"
          embedded
        />
      </template>
    </div>
  </OutboundWorkspaceLayout>
</template>
