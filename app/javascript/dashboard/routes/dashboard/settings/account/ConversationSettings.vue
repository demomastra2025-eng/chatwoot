<script setup>
import { computed, onMounted } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { useAccount } from 'dashboard/composables/useAccount';

import CaptainAiEditorSettings from './components/CaptainAiEditorSettings.vue';
import MediaTranscription from './components/MediaTranscription.vue';
import WorkspaceAssignmentPolicySettings from './components/WorkspaceAssignmentPolicySettings.vue';
import WorkspaceGreetingSettings from './components/WorkspaceGreetingSettings.vue';
import BaseSettingsHeader from '../components/BaseSettingsHeader.vue';
import SettingsLayout from '../SettingsLayout.vue';

const { t } = useI18n();
const store = useStore();
const { currentAccount } = useAccount();
const inboxes = useMapGetter('inboxes/getInboxes');
const { checkPermissions } = usePolicy();
const isWorkspaceReadOnly = computed(
  () => !checkPermissions(['administrator'])
);

onMounted(() => {
  if (!currentAccount.value?.id) store.dispatch('accounts/get');
  if (!inboxes.value?.length) store.dispatch('inboxes/get');
});
</script>

<template>
  <SettingsLayout :no-records-found="false">
    <template #header>
      <BaseSettingsHeader
        :title="t('GENERAL_SETTINGS.CONVERSATIONS.TITLE')"
        :description="t('GENERAL_SETTINGS.CONVERSATIONS.DESCRIPTION')"
        feature-name="conversation-settings"
      />
    </template>

    <template #body>
      <div
        data-test="conversation-settings-grid"
        class="grid grid-cols-1 lg:grid-cols-2 gap-6 items-start min-w-0"
      >
        <div class="flex flex-col gap-6 min-w-0">
          <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
            <WorkspaceAssignmentPolicySettings
              class="!pt-0 !pb-0 !border-t-0"
            />
          </div>
          <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
            <WorkspaceGreetingSettings
              :account="currentAccount || {}"
              :disabled="isWorkspaceReadOnly"
              class="!pt-0 !pb-0 !border-t-0"
            />
          </div>
        </div>
        <div class="flex flex-col gap-6 min-w-0">
          <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
            <CaptainAiEditorSettings
              :disabled="isWorkspaceReadOnly"
              class="!pt-0 !pb-0 !border-t-0"
            />
          </div>
          <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
            <MediaTranscription
              :disabled="isWorkspaceReadOnly"
              class="!pt-0 !pb-0 !border-t-0"
            />
          </div>
        </div>
      </div>
    </template>
  </SettingsLayout>
</template>
