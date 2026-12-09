<script setup>
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';

import Button from 'dashboard/components-next/button/Button.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import SchedulingAccountSettings from 'dashboard/routes/dashboard/settings/account/Scheduling.vue';

const { t } = useI18n();
const route = useRoute();
const router = useRouter();

const backToCalendar = () => {
  router.push({
    name: 'scheduling_calendar',
    params: { accountId: route.params.accountId },
  });
};
</script>

<template>
  <section
    data-testid="scheduling-settings-page"
    class="flex h-full min-h-0 flex-1 flex-col overflow-hidden bg-n-surface-1"
  >
    <DsPageHeader
      :title="t('SCHEDULING.SETTINGS_HUB.TITLE')"
      :description="t('GENERAL_SETTINGS.FORM.SCHEDULING.PAGE.NOTE')"
      :sticky="false"
    >
      <template #back>
        <Button
          size="sm"
          variant="faded"
          color="slate"
          icon="i-lucide-chevron-left"
          data-testid="scheduling-settings-back"
          :label="t('SCHEDULING.SETTINGS_HUB.BACK_TO_CALENDAR')"
          @click="backToCalendar"
        />
      </template>
    </DsPageHeader>

    <div class="min-h-0 flex-1 overflow-y-auto px-6 py-6">
      <div class="w-full min-w-0">
        <SchedulingAccountSettings
          embedded
          data-testid="scheduling-settings-tab-content"
        />
      </div>
    </div>
  </section>
</template>
