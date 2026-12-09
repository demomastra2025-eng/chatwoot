<script setup>
import { computed, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import { useOpenPersonDialog } from 'dashboard/composables/useOpenPersonDialog';
import { dynamicTime } from 'shared/helpers/timeHelper';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import { getInboxIconByType } from 'dashboard/helper/inbox';
import countries from 'shared/constants/countries.js';

import DsPreviewDrawer from 'dashboard/components-next/ds/DsPreviewDrawer.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import ContactsForm from 'dashboard/components-next/Contacts/ContactsForm/ContactsForm.vue';

const props = defineProps({
  contact: {
    type: Object,
    default: null,
  },
  returnFocusElement: {
    type: Object,
    default: null,
  },
});

const emit = defineEmits(['close', 'openProfile']);

const EXCLUDED_CUSTOM_ATTRIBUTE_KEYS = new Set([
  'medelement_patient_code',
  'medelement_last_synced_at',
  'medelement_first_name',
  'medelement_last_name',
  'medelement_middle_name',
  'phone_conflict_comment',
]);

const SOCIAL_NETWORKS = [
  { key: 'instagram', label: 'Instagram', icon: 'i-ri-instagram-line' },
  { key: 'telegram', label: 'Telegram', icon: 'i-ri-telegram-fill' },
  { key: 'facebook', label: 'Facebook', icon: 'i-ri-facebook-circle-fill' },
  { key: 'linkedin', label: 'LinkedIn', icon: 'i-ri-linkedin-box-fill' },
  { key: 'tiktok', label: 'TikTok', icon: 'i-ri-tiktok-fill' },
  { key: 'twitter', label: 'X', icon: 'i-ri-twitter-x-fill' },
  { key: 'github', label: 'GitHub', icon: 'i-ri-github-fill' },
];

const { t } = useI18n();
const store = useStore();
const { openPersonDialog } = useOpenPersonDialog();

const editDialogRef = ref(null);
const contactsFormRef = ref(null);
const editContactData = ref(null);
const isOpeningChat = ref(false);
let editSessionCounter = 0;
let activeEditSessionId = 0;

const contactsUiFlags = useMapGetter('contacts/getUIFlags');
const attributesByModelGetter = useMapGetter('attributes/getAttributesByModel');
const contactAttributesDirectGetter = useMapGetter(
  'attributes/getContactAttributes'
);

const isUpdatingContact = computed(() =>
  Boolean(contactsUiFlags.value?.isUpdating)
);
const isEditFormInvalid = computed(() =>
  Boolean(contactsFormRef.value?.isFormInvalid)
);

const isOpen = computed(() => Boolean(props.contact?.id));
const contactId = computed(() => props.contact?.id ?? null);

const displayName = computed(
  () => props.contact?.name || t('CONTACTS_LAYOUT.TABLE.UNNAMED')
);

const companyName = computed(
  () =>
    props.contact?.additionalAttributes?.companyName ||
    props.contact?.company?.name ||
    ''
);

const countriesById = countries.reduce((acc, country) => {
  if (country.id) {
    acc[country.id.toUpperCase()] = country.name;
  }
  return acc;
}, {});

const countriesByName = countries.reduce((acc, country) => {
  if (country.name) {
    acc[country.name.toLowerCase()] = country.name;
  }
  return acc;
}, {});

const resolveCountryName = attrs => {
  const code = String(attrs?.countryCode || '')
    .trim()
    .toUpperCase();
  if (code && countriesById[code]) {
    return countriesById[code];
  }
  const rawCountry = String(attrs?.country || '').trim();
  if (!rawCountry) return '';
  return (
    countriesById[rawCountry.toUpperCase()] ||
    countriesByName[rawCountry.toLowerCase()] ||
    ''
  );
};

const locationLabel = computed(() => {
  const attrs = props.contact?.additionalAttributes || {};
  const countryName = resolveCountryName(attrs);
  return [attrs.city, countryName].filter(Boolean).join(', ');
});

const subtitle = computed(() =>
  [companyName.value, locationLabel.value].filter(Boolean).join(' · ')
);

const ownerName = computed(
  () => props.contact?.owner?.availableName || props.contact?.owner?.name || ''
);

const channels = computed(() => {
  const summaries = Array.isArray(props.contact?.channels)
    ? props.contact.channels
    : (props.contact?.contactInboxes || []).map(entry => entry?.inbox || {});
  const seen = new Map();
  summaries.forEach(entry => {
    const channelType = entry?.channelType || entry?.channel_type || '';
    const medium = entry?.medium || '';
    const name = entry?.name || channelType;
    if (!channelType && !medium) return;
    const key = `${channelType}:${medium}:${name}`;
    if (!seen.has(key)) {
      seen.set(key, {
        key,
        name,
        icon: getInboxIconByType(channelType, medium, 'line'),
      });
    }
  });
  return [...seen.values()];
});

const contactAttributeDefinitionsByKey = computed(() => {
  const byModel =
    typeof attributesByModelGetter?.value === 'function'
      ? attributesByModelGetter.value('contact_attribute')
      : null;
  let rawList = [];
  if (Array.isArray(byModel)) {
    rawList = byModel;
  } else if (Array.isArray(contactAttributesDirectGetter?.value)) {
    rawList = contactAttributesDirectGetter.value;
  }
  const map = {};
  rawList.forEach(def => {
    const key = def.attributeKey || def.attribute_key;
    if (key) map[key] = def;
  });
  return map;
});

const filledCustomAttributes = computed(() => {
  const raw =
    props.contact?.customAttributes || props.contact?.custom_attributes || {};
  if (!raw || typeof raw !== 'object') return [];
  const defs = contactAttributeDefinitionsByKey.value;
  return Object.entries(raw)
    .filter(([key, value]) => {
      if (EXCLUDED_CUSTOM_ATTRIBUTE_KEYS.has(key)) return false;
      if (value === null || value === undefined) return false;
      if (typeof value === 'boolean') return true;
      if (Array.isArray(value)) return value.length > 0;
      if (typeof value === 'object') return false;
      return String(value).trim() !== '';
    })
    .map(([key, value]) => {
      const def = defs[key];
      let displayValue = String(value).trim();
      if (Array.isArray(value)) {
        displayValue = value.join(', ');
      } else if (typeof value === 'boolean') {
        displayValue = value ? t('YES') : t('NO');
      }
      return {
        key,
        label: def?.attributeDisplayName || def?.attribute_display_name || key,
        value: displayValue,
      };
    });
});

const filledSocialProfiles = computed(() => {
  const profiles = props.contact?.additionalAttributes?.socialProfiles || {};
  const telegramFallback =
    props.contact?.additionalAttributes?.socialTelegramUserName || '';
  return SOCIAL_NETWORKS.map(net => {
    const handle = String(
      profiles[net.key] || (net.key === 'telegram' ? telegramFallback : '')
    ).trim();
    return handle ? { ...net, handle } : null;
  }).filter(Boolean);
});

watch(contactId, () => {
  activeEditSessionId = 0;
  editDialogRef.value?.close?.();
});

onMounted(() => {
  if (
    !Object.keys(contactAttributeDefinitionsByKey.value).length &&
    typeof store?.dispatch === 'function'
  ) {
    store.dispatch('attributes/get', 0);
  }
});

const copyField = async (value, i18nKey) => {
  if (!value) return;
  try {
    await copyTextToClipboard(value);
    useAlert(t(i18nKey));
  } catch {
    // Clipboard unavailable
  }
};

const handleOpenChat = async () => {
  if (!contactId.value || isOpeningChat.value) return;
  isOpeningChat.value = true;
  try {
    await openPersonDialog(contactId.value);
  } finally {
    isOpeningChat.value = false;
  }
};

const handleOpenProfile = () => {
  if (!contactId.value) return;
  emit('openProfile', contactId.value);
};

const buildEditContactSnapshot = contact => ({
  id: contact.id,
  name: contact.name || '',
  email: contact.email || '',
  phoneNumber: contact.phoneNumber || '',
  ownerId: contact.ownerId ?? contact.owner_id ?? contact.owner?.id ?? null,
  customAttributes: {
    ...(contact.customAttributes || contact.custom_attributes || {}),
  },
  additionalAttributes: {
    ...(contact.additionalAttributes || {}),
    socialProfiles: {
      ...(contact.additionalAttributes?.socialProfiles || {}),
    },
  },
});

const openQuickEditDialog = () => {
  if (!props.contact?.id) return;
  editSessionCounter += 1;
  activeEditSessionId = editSessionCounter;
  editContactData.value = buildEditContactSnapshot(props.contact);
  editDialogRef.value?.open?.();
};

const handleEditDialogClose = () => {
  activeEditSessionId = 0;
};

const handleEditFormUpdate = updatedData => {
  if (!editContactData.value) {
    editContactData.value = { ...updatedData };
    return;
  }
  editContactData.value = {
    ...editContactData.value,
    ...updatedData,
  };
};

const handleUpdateContact = async () => {
  if (!editContactData.value?.id || isEditFormInvalid.value) return;
  const saveSessionId = activeEditSessionId;
  const payload = { ...editContactData.value };
  try {
    await store.dispatch('contacts/update', payload);
    useAlert(t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.SUCCESS_MESSAGE'));
    if (activeEditSessionId === saveSessionId) {
      activeEditSessionId = 0;
      editDialogRef.value?.close?.();
    }
  } catch (error) {
    useAlert(
      error?.message ||
        t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.ERROR_MESSAGE')
    );
  }
};
</script>

<template>
  <DsPreviewDrawer
    :open="isOpen"
    :title="displayName"
    :subtitle="subtitle"
    :focus-key="contactId"
    :return-focus-element="returnFocusElement"
    @close="emit('close')"
  >
    <template #header>
      <div class="flex min-w-0 items-center gap-3">
        <Avatar
          :name="displayName"
          :src="contact?.thumbnail"
          :size="40"
          :status="contact?.availabilityStatus"
          hide-offline-status
          rounded-full
          class="shrink-0"
        />
        <div class="min-w-0 flex-1">
          <h2 class="m-0 truncate text-heading-2 text-n-slate-12">
            {{ displayName }}
          </h2>
          <p
            v-if="subtitle"
            class="mb-0 mt-0.5 truncate text-label-small text-n-slate-11"
          >
            {{ subtitle }}
          </p>
        </div>
      </div>
    </template>

    <div class="flex flex-col gap-4">
      <dl
        class="m-0 grid grid-cols-[112px_minmax(0,1fr)] gap-x-3 gap-y-2.5 border-b border-n-weak pb-4 text-body-main"
      >
        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.PHONE') }}
        </dt>
        <dd class="m-0 min-w-0">
          <button
            v-if="contact?.phoneNumber"
            type="button"
            class="-ms-1.5 inline-flex max-w-full items-center gap-1 rounded-md px-1.5 py-0.5 font-mono text-xs tabular-nums text-n-slate-12 hover:bg-n-alpha-2"
            @click="
              copyField(
                contact.phoneNumber,
                'CONTACTS_LAYOUT.TABLE.PHONE_COPIED'
              )
            "
          >
            <span class="truncate">{{ contact.phoneNumber }}</span>
          </button>
          <span v-else class="text-n-slate-11">—</span>
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.EMAIL') }}
        </dt>
        <dd class="m-0 min-w-0">
          <button
            v-if="contact?.email"
            type="button"
            class="-ms-1.5 inline-flex max-w-full items-center gap-1 rounded-md px-1.5 py-0.5 text-body-main text-n-slate-12 hover:bg-n-alpha-2"
            @click="
              copyField(contact.email, 'CONTACTS_LAYOUT.TABLE.EMAIL_COPIED')
            "
          >
            <span class="truncate">{{ contact.email }}</span>
          </button>
          <span v-else class="text-n-slate-11">—</span>
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.COMPANY') }}
        </dt>
        <dd class="m-0 min-w-0">
          <span
            v-if="companyName"
            class="inline-flex max-w-full items-center rounded-md border border-n-weak bg-n-alpha-1 px-2 py-0.5 text-label-small text-n-slate-12"
          >
            <span class="truncate">{{ companyName }}</span>
          </span>
          <span v-else class="text-n-slate-11">—</span>
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.LOCATION') }}
        </dt>
        <dd class="m-0 min-w-0 truncate text-n-slate-12">
          {{ locationLabel || '—' }}
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.CHANNELS') }}
        </dt>
        <dd class="m-0 min-w-0">
          <div v-if="channels.length" class="flex flex-wrap gap-1.5">
            <span
              v-for="channel in channels"
              :key="channel.key"
              class="inline-flex items-center gap-1 rounded-md border border-n-weak bg-n-alpha-1 px-2 py-0.5 text-label-small text-n-slate-12"
            >
              <span class="size-3.5" :class="channel.icon" aria-hidden="true" />
              <span class="max-w-[9rem] truncate">{{ channel.name }}</span>
            </span>
          </div>
          <span v-else class="text-n-slate-11">—</span>
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.OWNER') }}
        </dt>
        <dd class="m-0 min-w-0 truncate text-n-slate-12">
          {{ ownerName || '—' }}
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.LAST_ACTIVITY') }}
        </dt>
        <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
          {{
            contact?.lastActivityAt ? dynamicTime(contact.lastActivityAt) : '—'
          }}
        </dd>

        <dt class="text-n-slate-11">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.CREATED_AT') }}
        </dt>
        <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
          {{ contact?.createdAt ? dynamicTime(contact.createdAt) : '—' }}
        </dd>
      </dl>

      <div
        v-if="contact?.additionalAttributes?.description"
        class="flex flex-col gap-1 border-b border-n-weak pb-4"
      >
        <span class="text-heading-3 text-n-slate-12">
          {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.DESCRIPTION') }}
        </span>
        <p class="mb-0 text-body-para text-n-slate-11">
          {{ contact.additionalAttributes.description }}
        </p>
      </div>

      <div
        v-if="filledSocialProfiles.length"
        data-test-id="contact-drawer-socials"
        class="flex flex-col gap-2 border-b border-n-weak pb-4"
      >
        <span class="text-heading-3 text-n-slate-12">
          {{ t('CONTACTS_LAYOUT.DRAWER.SOCIAL_PROFILES') }}
        </span>
        <div class="flex flex-wrap gap-1.5">
          <span
            v-for="social in filledSocialProfiles"
            :key="social.key"
            class="inline-flex items-center gap-1.5 rounded-md border border-n-weak bg-n-alpha-1 px-2 py-0.5 text-label-small text-n-slate-12"
          >
            <span class="size-3.5 text-n-slate-11" :class="social.icon" />
            <span class="max-w-[11rem] truncate">{{ social.handle }}</span>
          </span>
        </div>
      </div>

      <div
        v-if="filledCustomAttributes.length"
        data-test-id="contact-drawer-custom-attributes"
        class="flex flex-col gap-2"
      >
        <span class="text-heading-3 text-n-slate-12">
          {{ t('CONTACTS_LAYOUT.DRAWER.CUSTOM_ATTRIBUTES') }}
        </span>
        <dl
          class="m-0 grid grid-cols-[112px_minmax(0,1fr)] gap-x-3 gap-y-2 text-body-main"
        >
          <template v-for="attr in filledCustomAttributes" :key="attr.key">
            <dt class="truncate text-n-slate-11" :title="attr.label">
              {{ attr.label }}
            </dt>
            <dd
              class="m-0 min-w-0 break-words text-n-slate-12"
              :data-test-id="`contact-drawer-attr-${attr.key}`"
            >
              {{ attr.value }}
            </dd>
          </template>
        </dl>
      </div>
    </div>

    <template #footer>
      <div class="flex items-center gap-2">
        <Button
          data-test-id="contact-drawer-edit"
          :label="t('EDIT_CONTACT.BUTTON_LABEL')"
          icon="i-lucide-pencil"
          variant="faded"
          color="slate"
          size="sm"
          class="shrink-0"
          @click="openQuickEditDialog"
        />
        <Button
          v-tooltip.top="t('CONTACTS_LAYOUT.DRAWER.OPEN_CHAT')"
          data-test-id="contact-drawer-open-chat"
          icon="i-lucide-message-square"
          variant="faded"
          color="slate"
          size="sm"
          class="shrink-0"
          :aria-label="t('CONTACTS_LAYOUT.DRAWER.OPEN_CHAT')"
          :is-loading="isOpeningChat"
          @click="handleOpenChat"
        />
        <Button
          data-test-id="contact-drawer-open-profile"
          :label="t('CONTACTS_LAYOUT.DRAWER.OPEN_FULL_PROFILE')"
          icon="i-lucide-arrow-up-right"
          trailing-icon
          variant="faded"
          color="slate"
          size="sm"
          class="flex-1 min-w-0"
          @click="handleOpenProfile"
        />
      </div>
    </template>
  </DsPreviewDrawer>

  <Dialog
    ref="editDialogRef"
    width="lg"
    :title="t('EDIT_CONTACT.TITLE')"
    :description="t('EDIT_CONTACT.DESC')"
    :confirm-button-label="
      t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.UPDATE_BUTTON')
    "
    :is-loading="isUpdatingContact"
    :disable-confirm-button="isEditFormInvalid"
    @confirm="handleUpdateContact"
    @close="handleEditDialogClose"
  >
    <ContactsForm
      v-if="editContactData"
      ref="contactsFormRef"
      :contact-data="editContactData"
      @update="handleEditFormUpdate"
    />
  </Dialog>
</template>
