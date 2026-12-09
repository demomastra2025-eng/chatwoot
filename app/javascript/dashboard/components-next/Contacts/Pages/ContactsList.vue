<script setup>
import { computed, onBeforeUnmount, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import { dynamicTime } from 'shared/helpers/timeHelper';
import { getInboxIconByType } from 'dashboard/helper/inbox';

import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';

defineProps({
  contacts: {
    type: Array,
    required: true,
  },
  selectedContactIds: {
    type: Array,
    default: () => [],
  },
  activeContactId: {
    type: [Number, String],
    default: null,
  },
  activeSort: {
    type: String,
    default: 'last_activity_at',
  },
  activeOrdering: {
    type: String,
    default: '',
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'toggleContact',
  'toggleAll',
  'selectContact',
  'sort',
  'filterCompany',
]);

const { t } = useI18n();

const copiedPhoneKey = ref('');
let copyResetTimer;

onBeforeUnmount(() => {
  clearTimeout(copyResetTimer);
});

const columns = computed(() => [
  {
    key: 'name',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.CONTACT'),
    sortable: true,
    sortKey: 'name',
  },
  {
    key: 'phoneNumber',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.PHONE'),
  },
  {
    key: 'email',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.EMAIL'),
    sortable: true,
    sortKey: 'email',
  },
  {
    key: 'company',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.COMPANY'),
    sortable: true,
    sortKey: 'company',
  },
  {
    key: 'channels',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.CHANNELS'),
  },
  {
    key: 'owner',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.OWNER'),
  },
  {
    key: 'lastActivityAt',
    label: t('CONTACTS_LAYOUT.TABLE.COLUMNS.ACTIVITY'),
    sortable: true,
    sortKey: 'last_activity_at',
    numeric: true,
    align: 'end',
  },
]);

const contactName = contact =>
  contact?.name || t('CONTACTS_LAYOUT.TABLE.UNNAMED');

const companyNameFor = contact =>
  contact?.additionalAttributes?.companyName || contact?.company?.name || '';

const ownerNameFor = contact =>
  contact?.owner?.availableName || contact?.owner?.name || '';

const normalizeChannelBadge = (channelType = '', medium = '') => {
  const normalizedType = String(channelType || '').trim();
  const normalizedMedium = String(medium || '')
    .trim()
    .toLowerCase();

  if (normalizedMedium === 'whatsapp' || /whatsapp/i.test(normalizedType)) {
    return { key: 'whatsapp', label: 'WhatsApp' };
  }
  if (/instagram/i.test(normalizedType)) {
    return { key: 'instagram', label: 'Instagram' };
  }
  if (/telegram/i.test(normalizedType)) {
    return { key: 'telegram', label: 'Telegram' };
  }
  if (/facebook/i.test(normalizedType)) {
    return { key: 'facebook', label: 'Facebook' };
  }
  if (/webwidget/i.test(normalizedType)) {
    return { key: 'webwidget', label: t('CONTACT_PANEL.CHANNEL_WEB') };
  }
  if (/voice/i.test(normalizedType)) {
    return { key: 'voice', label: t('CONTACT_PANEL.CHANNEL_CALLS') };
  }
  if (/email/i.test(normalizedType)) {
    return { key: 'email', label: 'Email' };
  }
  if (/api/i.test(normalizedType)) {
    return { key: 'api', label: 'API' };
  }
  if (/weixin|wechat/i.test(normalizedType)) {
    return { key: 'weixin', label: 'WeChat' };
  }
  if (normalizedMedium === 'sms' || /twilio|sms/i.test(normalizedType)) {
    return { key: 'sms', label: 'SMS' };
  }
  if (/vk/i.test(normalizedType)) {
    return { key: 'vk', label: 'VK' };
  }
  if (/line/i.test(normalizedType)) {
    return { key: 'line', label: 'LINE' };
  }
  if (/tiktok/i.test(normalizedType)) {
    return { key: 'tiktok', label: 'TikTok' };
  }
  if (/twitter/i.test(normalizedType)) {
    return { key: 'twitter', label: 'X' };
  }

  const strippedType = normalizedType.replace(/^Channel::/i, '');
  return {
    key: `other:${normalizedType.toLowerCase()}:${normalizedMedium}`,
    label: strippedType || normalizedMedium || t('CONTACT_PANEL.CHANNEL_OTHER'),
  };
};

const channelsFor = contact => {
  const summaries = Array.isArray(contact?.channels)
    ? contact.channels
    : (contact?.contactInboxes || []).map(entry => entry?.inbox || {});
  const seen = new Map();

  summaries.forEach(entry => {
    const channelType = entry?.channelType || entry?.channel_type || '';
    const medium = entry?.medium || '';
    if (!channelType && !medium) return;

    const { key, label } = normalizeChannelBadge(channelType, medium);
    if (!seen.has(key)) {
      seen.set(key, {
        key,
        label,
        icon: getInboxIconByType(channelType, medium, 'line'),
      });
    }
  });

  return [...seen.values()];
};

const formattedActivity = contact =>
  contact?.lastActivityAt ? dynamicTime(contact.lastActivityAt) : '';

const copyPhone = async contact => {
  if (!contact?.phoneNumber) return;
  try {
    await copyTextToClipboard(contact.phoneNumber);
    copiedPhoneKey.value = `${contact.id}:${contact.phoneNumber}`;
    clearTimeout(copyResetTimer);
    copyResetTimer = setTimeout(() => {
      copiedPhoneKey.value = '';
    }, 1800);
    useAlert(t('CONTACTS_LAYOUT.TABLE.PHONE_COPIED'));
  } catch {
    // Clipboard access may be blocked in restricted browser contexts
  }
};

const handleRowClick = ({ row }) => {
  emit('selectContact', row);
};

const handleToggleSelect = ({ id, checked }) => {
  emit('toggleContact', { id, value: checked });
};

const handleToggleSelectAll = checked => {
  emit('toggleAll', checked);
};

const handleSort = payload => {
  emit('sort', payload);
};

const handleCompanyClick = companyName => {
  if (!companyName) return;
  emit('filterCompany', companyName);
};
</script>

<template>
  <DsTable
    variant="workspace"
    :columns="columns"
    :rows="contacts"
    :selected-ids="selectedContactIds"
    :active-row-key="activeContactId"
    :sort-key="activeSort"
    :sort-order="activeOrdering"
    :loading="isLoading"
    :show-empty-state="false"
    selectable
    clickable-rows
    :caption="t('CONTACTS_LAYOUT.HEADER.TITLE')"
    @row-click="handleRowClick"
    @toggle-select="handleToggleSelect"
    @toggle-select-all="handleToggleSelectAll"
    @sort="handleSort"
  >
    <template #cell-name="{ row }">
      <div class="flex min-w-0 max-w-[18rem] items-center gap-2.5">
        <Avatar
          :name="contactName(row)"
          :src="row.thumbnail"
          :size="28"
          :status="row.availabilityStatus"
          hide-offline-status
          rounded-full
          class="shrink-0"
        />
        <button
          type="button"
          data-test-id="contact-name-button"
          :data-contact-row-trigger="row.id"
          class="min-w-0 truncate p-0 text-start text-heading-3 text-n-slate-12 transition-colors hover:text-n-blue-11 focus-visible:outline-none focus-visible:underline"
          @click.stop="emit('selectContact', row)"
        >
          {{ contactName(row) }}
        </button>
      </div>
    </template>

    <template #cell-phoneNumber="{ row }">
      <button
        v-if="row.phoneNumber"
        type="button"
        data-test-id="contact-phone-copy"
        :title="t('CONTACTS_LAYOUT.TABLE.COPY_PHONE')"
        class="-ms-1.5 inline-flex items-center gap-1.5 rounded-md px-1.5 py-0.5 font-mono text-xs tabular-nums text-n-slate-12 transition-colors hover:bg-n-alpha-2"
        @click.stop="copyPhone(row)"
      >
        <span>{{ row.phoneNumber }}</span>
        <span
          v-if="copiedPhoneKey === `${row.id}:${row.phoneNumber}`"
          class="i-lucide-check size-3.5 text-n-teal-11"
          aria-hidden="true"
        />
      </button>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-email="{ row }">
      <span
        v-if="row.email"
        data-test-id="contact-email-cell"
        :title="row.email"
        class="block max-w-[15rem] truncate text-body-main text-n-slate-11"
      >
        {{ row.email }}
      </span>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-company="{ row }">
      <button
        v-if="companyNameFor(row)"
        type="button"
        data-test-id="contact-company-chip"
        class="inline-flex max-w-[12rem] items-center gap-1 rounded-md border border-n-weak bg-n-alpha-1 px-2 py-0.5 text-label-small text-n-slate-12 transition-colors hover:bg-n-alpha-2"
        @click.stop="handleCompanyClick(companyNameFor(row))"
      >
        <span class="truncate">{{ companyNameFor(row) }}</span>
      </button>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-channels="{ row }">
      <div
        v-if="channelsFor(row).length"
        data-test-id="contact-channels"
        class="inline-flex items-center gap-1"
      >
        <span
          v-for="channel in channelsFor(row)"
          :key="channel.key"
          :title="channel.label"
          class="inline-flex size-6 items-center justify-center rounded-full border border-n-weak bg-n-alpha-1 text-n-slate-11"
        >
          <span class="size-3.5" :class="channel.icon" aria-hidden="true" />
        </span>
      </div>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-owner="{ row }">
      <div
        v-if="ownerNameFor(row)"
        class="inline-flex max-w-[11rem] items-center gap-2 text-body-main text-n-slate-11"
      >
        <Avatar
          :name="ownerNameFor(row)"
          :src="row.owner?.thumbnail"
          :size="20"
          hide-offline-status
          rounded-full
          class="shrink-0"
        />
        <span class="truncate">{{ ownerNameFor(row) }}</span>
      </div>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-lastActivityAt="{ row }">
      <span
        v-if="formattedActivity(row)"
        class="text-label-small tabular-nums text-n-slate-11"
      >
        {{ formattedActivity(row) }}
      </span>
      <span v-else class="text-n-slate-11">—</span>
    </template>
  </DsTable>
</template>
