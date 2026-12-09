<script setup>
import {
  computed,
  defineAsyncComponent,
  onBeforeUnmount,
  onMounted,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import { dynamicTime } from 'shared/helpers/timeHelper';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import { getInboxIconByType } from 'dashboard/helper/inbox';
import { getCommunicationReplyInboxId } from 'dashboard/helper/communicationThreadHelper';
import countries from 'shared/constants/countries.js';

import ContactSharedPhoneAPI from 'dashboard/api/contactSharedPhone';
import PersonDialogApi from 'dashboard/api/personDialog';
import {
  isManualPromotionEnabled,
  sharedPhoneErrorReason,
  visibleSharedPhoneHint,
} from 'dashboard/components-next/Contacts/ContactsSidebar/sharedPhoneState';

import ContactsDetailsLayout from 'dashboard/components-next/Contacts/ContactsDetailsLayout.vue';
import ContactCustomAttributes from 'dashboard/components-next/Contacts/ContactsSidebar/ContactCustomAttributes.vue';
import ContactMerge from 'dashboard/components-next/Contacts/ContactsSidebar/ContactMerge.vue';
import ContactSharedPhoneHint from 'dashboard/components-next/Contacts/ContactsSidebar/ContactSharedPhoneHint.vue';
import SharedPhonePromotionDialog from 'dashboard/components-next/Contacts/ContactsSidebar/SharedPhonePromotionDialog.vue';
import ContactPhonesManager from 'dashboard/components-next/Contacts/ContactPhonesManager.vue';
import ContactLabels from 'dashboard/components-next/Contacts/ContactLabels/ContactLabels.vue';
import ContactsForm from 'dashboard/components-next/Contacts/ContactsForm/ContactsForm.vue';
import ConfirmContactDeleteDialog from 'dashboard/components-next/Contacts/ContactsForm/ConfirmContactDeleteDialog.vue';
import SidepanelSwitch from 'dashboard/components-next/Conversation/SidepanelSwitch.vue';
import ConversationBox from 'dashboard/components/widgets/conversation/ConversationBox.vue';
import Policy from 'dashboard/components/policy.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';

const ConversationSidebar = defineAsyncComponent(
  () =>
    import('dashboard/components/widgets/conversation/ConversationSidebar.vue')
);

const SOCIAL_NETWORKS = [
  { key: 'instagram', label: 'Instagram', icon: 'i-ri-instagram-line' },
  { key: 'telegram', label: 'Telegram', icon: 'i-ri-telegram-fill' },
  { key: 'facebook', label: 'Facebook', icon: 'i-ri-facebook-circle-fill' },
  { key: 'linkedin', label: 'LinkedIn', icon: 'i-ri-linkedin-box-fill' },
  { key: 'tiktok', label: 'TikTok', icon: 'i-ri-tiktok-fill' },
  { key: 'twitter', label: 'X', icon: 'i-ri-twitter-x-fill' },
  { key: 'github', label: 'GitHub', icon: 'i-ri-github-fill' },
];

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
  const code = String(attrs?.countryCode || attrs?.country_code || '')
    .trim()
    .toUpperCase();
  if (code && countriesById[code]) return countriesById[code];
  const rawCountry = String(attrs?.country || '').trim();
  if (!rawCountry) return '';
  return (
    countriesById[rawCountry.toUpperCase()] ||
    countriesByName[rawCountry.toLowerCase()] ||
    ''
  );
};

const { t } = useI18n();
const store = useStore();
const route = useRoute();
const router = useRouter();

const contactGetter = useMapGetter('contacts/getContactById');
const uiFlags = useMapGetter('contacts/getUIFlags');
const currentChat = useMapGetter('getSelectedChat');
const verifiedAgentsGetter = useMapGetter('agents/getVerifiedAgents');

const sharedPhone = ref(null);
const promotionDialogRef = ref(null);
const isPromotingSharedPhone = ref(false);
const editDialogRef = ref(null);
const mergeDialogRef = ref(null);
const contactsFormRef = ref(null);
const confirmDeleteContactDialogRef = ref(null);
const editContactData = ref(null);
const isSavingNotificationsMuted = ref(false);

const chatState = ref('loading'); // 'loading' | 'active' | 'empty' | 'error'
const isStartingDialog = ref(false);
let chatLoadToken = 0;

const contactId = computed(() => route.params.contactId);
const selectedContact = computed(() => contactGetter.value(contactId.value));
const isFetchingItem = computed(() => Boolean(uiFlags.value?.isFetchingItem));
const isMergingContact = computed(() => Boolean(uiFlags.value?.isMerging));
const isUpdatingContact = computed(() => Boolean(uiFlags.value?.isUpdating));
const isEditFormInvalid = computed(() =>
  Boolean(contactsFormRef.value?.isFormInvalid)
);

const showDossierSpinner = computed(
  () =>
    (isFetchingItem.value && !selectedContact.value?.id) ||
    isMergingContact.value
);

const manualPromotionEnabled = computed(() =>
  isManualPromotionEnabled(sharedPhone.value)
);
const sharedPhoneHint = computed(() =>
  visibleSharedPhoneHint(sharedPhone.value)
);

const displayName = computed(
  () => selectedContact.value?.name || t('CONTACTS_LAYOUT.TABLE.UNNAMED')
);

const additionalAttrs = computed(
  () =>
    selectedContact.value?.additionalAttributes ||
    selectedContact.value?.additional_attributes ||
    {}
);

const companyName = computed(
  () =>
    additionalAttrs.value?.companyName ||
    additionalAttrs.value?.company_name ||
    selectedContact.value?.company?.name ||
    ''
);

const locationLabel = computed(() => {
  const countryName = resolveCountryName(additionalAttrs.value);
  return [additionalAttrs.value?.city, countryName].filter(Boolean).join(', ');
});

const subtitle = computed(() =>
  [companyName.value, locationLabel.value].filter(Boolean).join(' · ')
);

const ownerName = computed(() => {
  const direct =
    selectedContact.value?.owner?.availableName ||
    selectedContact.value?.owner?.available_name ||
    selectedContact.value?.owner?.name ||
    '';
  if (direct) return direct;
  const ownerId =
    selectedContact.value?.ownerId ?? selectedContact.value?.owner_id;
  if (!ownerId) return '';
  const agents = Array.isArray(verifiedAgentsGetter?.value)
    ? verifiedAgentsGetter.value
    : [];
  const match = agents.find(agent => Number(agent.id) === Number(ownerId));
  return match?.availableName || match?.name || match?.email || '';
});

const channels = computed(() => {
  const summaries = Array.isArray(selectedContact.value?.channels)
    ? selectedContact.value.channels
    : (selectedContact.value?.contactInboxes || []).map(
        entry => entry?.inbox || {}
      );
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

const filledSocialProfiles = computed(() => {
  const profiles =
    additionalAttrs.value?.socialProfiles ||
    additionalAttrs.value?.social_profiles ||
    {};
  const telegramFallback =
    additionalAttrs.value?.socialTelegramUserName ||
    additionalAttrs.value?.social_telegram_user_name ||
    '';
  return SOCIAL_NETWORKS.map(net => {
    const handle = String(
      profiles[net.key] || (net.key === 'telegram' ? telegramFallback : '')
    ).trim();
    return handle ? { ...net, handle } : null;
  }).filter(Boolean);
});

const isNotificationsMuted = computed(() =>
  Boolean(
    selectedContact.value?.notificationsMuted ??
      selectedContact.value?.notifications_muted
  )
);

const hasLiveSelectedChat = computed(() => {
  const chat = currentChat.value;
  if (!chat?.id) return false;
  const idStr = String(contactId.value || '');
  if (!idStr) return false;
  if (chat.is_draft) {
    return String(chat.person_contact_id || '') === idStr;
  }
  const chatContactId = chat.contact_id ?? chat.meta?.sender?.id;
  return !chatContactId || String(chatContactId) === idStr;
});

const sidebarChatContext = computed(() => {
  if (hasLiveSelectedChat.value && currentChat.value?.id) {
    return currentChat.value;
  }
  const numericContactId = Number(
    selectedContact.value?.id || contactId.value || 0
  );
  return {
    id: null,
    is_draft: false,
    contact_id: numericContactId || null,
    meta: {
      sender: {
        id: numericContactId || null,
        name: selectedContact.value?.name || '',
        email: selectedContact.value?.email || '',
        phone_number:
          selectedContact.value?.phoneNumber ||
          selectedContact.value?.phone_number ||
          '',
      },
    },
  };
});

const goToContactsList = () => {
  if (window.history.state?.back || window.history.length > 1) {
    router.back();
  } else {
    router.push(`/app/accounts/${route.params.accountId}/contacts?page=1`);
  }
};

const fetchActiveContact = async id => {
  if (!id) return;
  await store.dispatch('contacts/show', { id });
  await store.dispatch('contacts/fetchContactableInbox', id);
};

const fetchAttributes = () => {
  store.dispatch('attributes/get', 0);
};

const fetchSharedPhone = async id => {
  if (!id) return;
  try {
    const { data } = await ContactSharedPhoneAPI.get(id);
    sharedPhone.value = data;
  } catch {
    sharedPhone.value = null;
  }
};

const ensureReplyInboxLoaded = async conversation => {
  const replyInboxId =
    conversation?.active_reply_channel?.inbox_id ||
    getCommunicationReplyInboxId(conversation);
  const getInbox = store.getters?.['inboxes/getInbox'];
  if (replyInboxId && getInbox && !getInbox(replyInboxId)?.channel_type) {
    await store.dispatch('inboxes/get');
  }
};

const loadContactConversation = async id => {
  if (!id) {
    chatState.value = 'empty';
    return;
  }
  chatLoadToken += 1;
  const token = chatLoadToken;
  chatState.value = 'loading';

  try {
    const { data } = await PersonDialogApi.show(id);
    if (token !== chatLoadToken) return;

    const threadId = Number(data?.communication_thread_id || 0);
    if (!threadId) {
      await store.dispatch('clearSelectedState');
      if (token !== chatLoadToken) return;
      chatState.value = 'empty';
      return;
    }

    const thread = await store.dispatch('getCommunicationThread', {
      conversationId: threadId,
      ensureVisible: true,
    });
    if (token !== chatLoadToken) return;

    if (!thread) {
      chatState.value = 'error';
      return;
    }

    await ensureReplyInboxLoaded(thread);
    if (token !== chatLoadToken) return;

    await store.dispatch('setActiveChat', { data: thread });
    if (token !== chatLoadToken) return;

    chatState.value = 'active';
  } catch {
    if (token !== chatLoadToken) return;
    chatState.value = 'error';
  }
};

const startNewDialog = async () => {
  const id = selectedContact.value?.id || contactId.value;
  if (!id || isStartingDialog.value) return;

  isStartingDialog.value = true;
  chatLoadToken += 1;
  const token = chatLoadToken;

  try {
    const inboxes = store.getters?.['inboxes/getInboxes'];
    if (!Array.isArray(inboxes) || !inboxes.length) {
      await store.dispatch('inboxes/get');
    }
    const result = await store.dispatch('openPersonDialog', { contactId: id });
    if (token !== chatLoadToken) return;

    if (result?.communicationThreadId) {
      const thread = await store.dispatch('getCommunicationThread', {
        conversationId: result.communicationThreadId,
        ensureVisible: true,
      });
      if (token !== chatLoadToken) return;
      if (thread) {
        await ensureReplyInboxLoaded(thread);
        await store.dispatch('setActiveChat', { data: thread });
      }
    }
    chatState.value = 'active';
  } catch {
    if (token === chatLoadToken) {
      useAlert(t('CONTACTS_LAYOUT.DETAIL.LOAD_CHAT_ERROR'));
    }
  } finally {
    if (token === chatLoadToken) {
      isStartingDialog.value = false;
    }
  }
};

const copyField = async (value, i18nKey) => {
  if (!value) return;
  try {
    await copyTextToClipboard(value);
    useAlert(t(i18nKey));
  } catch {
    // Clipboard unavailable
  }
};

const buildEditContactSnapshot = contact => ({
  id: contact.id,
  name: contact.name || '',
  email: contact.email || '',
  phoneNumber: contact.phoneNumber || contact.phone_number || '',
  ownerId: contact.ownerId ?? contact.owner_id ?? contact.owner?.id ?? null,
  customAttributes: {
    ...(contact.customAttributes || contact.custom_attributes || {}),
  },
  additionalAttributes: {
    ...(contact.additionalAttributes || contact.additional_attributes || {}),
    socialProfiles: {
      ...(contact.additionalAttributes?.socialProfiles ||
        contact.additional_attributes?.social_profiles ||
        {}),
    },
  },
});

const openEditDialog = () => {
  if (!selectedContact.value?.id) return;
  editContactData.value = buildEditContactSnapshot(selectedContact.value);
  editDialogRef.value?.open?.();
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
  try {
    await store.dispatch('contacts/update', { ...editContactData.value });
    useAlert(t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.SUCCESS_MESSAGE'));
    editDialogRef.value?.close?.();
  } catch (error) {
    useAlert(
      error?.message ||
        t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.ERROR_MESSAGE')
    );
  }
};

const openMergeDialog = () => {
  mergeDialogRef.value?.open?.();
};

const closeMergeDialog = () => {
  mergeDialogRef.value?.close?.();
};

const handleAvatarUpload = async ({ file }) => {
  if (!selectedContact.value?.id || !file) return;
  try {
    await store.dispatch('contacts/update', {
      id: selectedContact.value.id,
      avatar: file,
      isFormData: true,
    });
    useAlert(t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.SUCCESS_MESSAGE'));
  } catch (error) {
    useAlert(
      error?.message ||
        t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.ERROR_MESSAGE')
    );
  }
};

const handleAvatarDelete = async () => {
  if (!selectedContact.value?.id) return;
  try {
    await store.dispatch('contacts/deleteAvatar', selectedContact.value.id);
    useAlert(t('CONTACT_FORM.DELETE_AVATAR.API.SUCCESS_MESSAGE'));
  } catch (error) {
    useAlert(
      error?.message || t('CONTACT_FORM.DELETE_AVATAR.API.ERROR_MESSAGE')
    );
  }
};

const toggleNotificationsMuted = async nextValue => {
  if (!selectedContact.value?.id || isSavingNotificationsMuted.value) return;
  isSavingNotificationsMuted.value = true;
  try {
    await store.dispatch('contacts/update', {
      id: selectedContact.value.id,
      notificationsMuted: Boolean(nextValue),
    });
  } catch (error) {
    useAlert(
      error?.message ||
        t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.ERROR_MESSAGE')
    );
  } finally {
    isSavingNotificationsMuted.value = false;
  }
};

const openSharedPhonePromotion = () => {
  promotionDialogRef.value?.open();
};

const sharedPhoneErrorMessage = code => {
  const reason = sharedPhoneErrorReason(code);
  if (reason === 'taken') {
    return t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.TAKEN');
  }
  if (reason === 'state_changed') {
    return t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.STATE_CHANGED');
  }
  if (reason === 'disabled') {
    return t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.PROMOTION_DISABLED');
  }
  return t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.FAILED');
};

const promoteSharedPhone = async () => {
  const id = contactId.value;
  const fingerprint = sharedPhone.value?.promotion_preview?.fingerprint;
  if (!id || !fingerprint) return;

  isPromotingSharedPhone.value = true;
  try {
    await ContactSharedPhoneAPI.promote(id, fingerprint);
    useAlert(t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.PROMOTED'));
    promotionDialogRef.value?.close();
    await store.dispatch('contacts/show', { id });
  } catch (error) {
    useAlert(sharedPhoneErrorMessage(error?.response?.data?.code));
  } finally {
    isPromotingSharedPhone.value = false;
    fetchSharedPhone(id);
  }
};

const dismissSharedPhoneHint = async () => {
  const id = contactId.value;
  if (!id) return;

  try {
    await ContactSharedPhoneAPI.dismissHint(id);
  } catch {
    useAlert(t('CONTACTS_LAYOUT.SIDEBAR.SHARED_PHONE.FAILED'));
  } finally {
    fetchSharedPhone(id);
  }
};

const toggleContactBlock = async isBlocked => {
  const ALERT_MESSAGES = {
    success: {
      block: t('CONTACTS_LAYOUT.HEADER.ACTIONS.BLOCK_SUCCESS_MESSAGE'),
      unblock: t('CONTACTS_LAYOUT.HEADER.ACTIONS.UNBLOCK_SUCCESS_MESSAGE'),
    },
    error: {
      block: t('CONTACTS_LAYOUT.HEADER.ACTIONS.BLOCK_ERROR_MESSAGE'),
      unblock: t('CONTACTS_LAYOUT.HEADER.ACTIONS.UNBLOCK_ERROR_MESSAGE'),
    },
  };

  try {
    await store.dispatch('contacts/update', {
      ...selectedContact.value,
      blocked: !isBlocked,
    });
    useAlert(
      isBlocked ? ALERT_MESSAGES.success.unblock : ALERT_MESSAGES.success.block
    );
  } catch {
    useAlert(
      isBlocked ? ALERT_MESSAGES.error.unblock : ALERT_MESSAGES.error.block
    );
  }
};

const loadAllForContact = id => {
  if (!id) return;
  fetchActiveContact(id);
  fetchSharedPhone(id);
  loadContactConversation(id);
};

watch(contactId, (newId, prevId) => {
  if (newId && String(newId) !== String(prevId)) {
    loadAllForContact(newId);
  }
});

watch(
  () => [
    selectedContact.value?.phoneNumber,
    selectedContact.value?.customAttributes,
  ],
  () => fetchSharedPhone(contactId.value),
  { deep: true }
);

onMounted(() => {
  fetchAttributes();
  if (
    !Array.isArray(verifiedAgentsGetter?.value) ||
    !verifiedAgentsGetter.value.length
  ) {
    store.dispatch('agents/get');
  }
  loadAllForContact(contactId.value);
});

onBeforeUnmount(() => {
  chatLoadToken += 1;
  store.dispatch('clearSelectedState');
});
</script>

<template>
  <div
    class="flex flex-col justify-between flex-1 h-full m-0 overflow-hidden bg-n-surface-1"
  >
    <ContactsDetailsLayout
      :selected-contact="selectedContact"
      :is-updating="isUpdatingContact"
      @go-to-contacts-list="goToContactsList"
      @toggle-block="toggleContactBlock"
    >
      <template #default>
        <div
          v-if="showDossierSpinner"
          class="flex items-center justify-center py-12 text-n-slate-11"
        >
          <Spinner />
        </div>

        <div
          v-else-if="selectedContact"
          data-testid="contact-card-dossier"
          class="flex flex-col gap-5 pb-6"
        >
          <div class="flex items-start gap-3.5">
            <Avatar
              :name="displayName"
              :src="selectedContact.thumbnail"
              :size="56"
              :status="selectedContact.availabilityStatus"
              allow-upload
              hide-offline-status
              rounded-full
              class="shrink-0"
              @upload="handleAvatarUpload"
              @delete="handleAvatarDelete"
            />
            <div class="min-w-0 flex-1">
              <h2 class="m-0 truncate text-lg font-semibold text-n-slate-12">
                {{ displayName }}
              </h2>
              <p
                v-if="subtitle"
                class="mb-0 mt-0.5 truncate text-xs text-n-slate-11"
              >
                {{ subtitle }}
              </p>
              <div class="mt-3 flex flex-wrap items-center gap-2">
                <Button
                  data-testid="contact-card-edit-button"
                  :label="t('CONTACTS_LAYOUT.DETAIL.EDIT_BUTTON')"
                  icon="i-lucide-pencil"
                  variant="faded"
                  color="slate"
                  size="sm"
                  @click="openEditDialog"
                />
                <Button
                  data-testid="contact-card-merge-button"
                  :label="t('CONTACTS_LAYOUT.DETAIL.MERGE_DUPLICATES')"
                  icon="i-ph-arrows-merge"
                  variant="faded"
                  color="slate"
                  size="sm"
                  @click="openMergeDialog"
                />
                <Policy :permissions="['administrator']">
                  <Button
                    v-tooltip.top="t('DELETE_CONTACT.BUTTON_LABEL')"
                    data-testid="contact-card-delete-button"
                    icon="i-lucide-trash-2"
                    variant="faded"
                    color="ruby"
                    size="sm"
                    :aria-label="t('DELETE_CONTACT.BUTTON_LABEL')"
                    @click="confirmDeleteContactDialogRef?.dialogRef?.open()"
                  />
                </Policy>
              </div>
            </div>
          </div>

          <ContactSharedPhoneHint
            v-if="sharedPhoneHint"
            :hint="sharedPhoneHint"
            :patient-name="selectedContact?.name || ''"
            @promote="openSharedPhonePromotion"
            @dismiss="dismissSharedPhoneHint"
          />

          <SharedPhonePromotionDialog
            v-if="manualPromotionEnabled"
            ref="promotionDialogRef"
            :preview="sharedPhone?.promotion_preview || null"
            :patient-name="selectedContact?.name || ''"
            :is-loading="isPromotingSharedPhone"
            @confirm="promoteSharedPhone"
          />

          <ContactPhonesManager
            v-if="selectedContact.id"
            :contact="selectedContact"
            compact
          />

          <section
            class="flex flex-col gap-3 rounded-xl border border-n-weak bg-n-alpha-1 p-4"
          >
            <dl
              class="m-0 grid grid-cols-[108px_minmax(0,1fr)] gap-x-3 gap-y-2.5 text-sm"
            >
              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.PHONE') }}
              </dt>
              <dd class="m-0 min-w-0">
                <button
                  v-if="selectedContact.phoneNumber"
                  type="button"
                  class="-ms-1.5 inline-flex max-w-full items-center gap-1 rounded-md px-1.5 py-0.5 font-mono text-xs tabular-nums text-n-slate-12 hover:bg-n-alpha-2"
                  @click="
                    copyField(
                      selectedContact.phoneNumber,
                      'CONTACTS_LAYOUT.TABLE.PHONE_COPIED'
                    )
                  "
                >
                  <span class="truncate">{{
                    selectedContact.phoneNumber
                  }}</span>
                </button>
                <span v-else class="text-n-slate-11">—</span>
              </dd>

              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.EMAIL') }}
              </dt>
              <dd class="m-0 min-w-0">
                <button
                  v-if="selectedContact.email"
                  type="button"
                  class="-ms-1.5 inline-flex max-w-full items-center gap-1 rounded-md px-1.5 py-0.5 text-sm text-n-slate-12 hover:bg-n-alpha-2"
                  @click="
                    copyField(
                      selectedContact.email,
                      'CONTACTS_LAYOUT.TABLE.EMAIL_COPIED'
                    )
                  "
                >
                  <span class="truncate">{{ selectedContact.email }}</span>
                </button>
                <span v-else class="text-n-slate-11">—</span>
              </dd>

              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.CHANNELS') }}
              </dt>
              <dd class="m-0 min-w-0">
                <div v-if="channels.length" class="flex flex-wrap gap-1.5">
                  <span
                    v-for="channel in channels"
                    :key="channel.key"
                    class="inline-flex items-center gap-1 rounded-md border border-n-weak bg-n-surface-1 px-2 py-0.5 text-xs text-n-slate-12"
                  >
                    <span
                      class="size-3.5"
                      :class="channel.icon"
                      aria-hidden="true"
                    />
                    <span class="max-w-[9rem] truncate">{{
                      channel.name
                    }}</span>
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
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.COMPANY') }}
              </dt>
              <dd class="m-0 min-w-0 truncate text-n-slate-12">
                {{ companyName || '—' }}
              </dd>

              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.LOCATION') }}
              </dt>
              <dd class="m-0 min-w-0 truncate text-n-slate-12">
                {{ locationLabel || '—' }}
              </dd>

              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.LAST_ACTIVITY') }}
              </dt>
              <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
                {{
                  selectedContact.lastActivityAt
                    ? dynamicTime(selectedContact.lastActivityAt)
                    : '—'
                }}
              </dd>

              <dt class="text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.CREATED_AT') }}
              </dt>
              <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
                {{
                  selectedContact.createdAt
                    ? dynamicTime(selectedContact.createdAt)
                    : '—'
                }}
              </dd>
            </dl>

            <div
              v-if="additionalAttrs.description"
              class="border-t border-n-weak pt-3"
            >
              <span class="block text-xs font-medium text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.FIELDS.DESCRIPTION') }}
              </span>
              <p class="mb-0 mt-1 text-sm text-n-slate-12 whitespace-pre-wrap">
                {{ additionalAttrs.description }}
              </p>
            </div>

            <div
              v-if="filledSocialProfiles.length"
              class="border-t border-n-weak pt-3"
            >
              <span class="block text-xs font-medium text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DRAWER.SOCIAL_PROFILES') }}
              </span>
              <div class="mt-1.5 flex flex-wrap gap-1.5">
                <span
                  v-for="social in filledSocialProfiles"
                  :key="social.key"
                  class="inline-flex items-center gap-1.5 rounded-md border border-n-weak bg-n-surface-1 px-2 py-0.5 text-xs text-n-slate-12"
                >
                  <span class="size-3.5 text-n-slate-11" :class="social.icon" />
                  <span class="max-w-[10rem] truncate">{{
                    social.handle
                  }}</span>
                </span>
              </div>
            </div>

            <div
              class="flex items-center justify-between gap-2 border-t border-n-weak pt-3 text-xs"
            >
              <span class="text-n-slate-11">
                {{ t('CONTACT_PANEL.NOTIFICATIONS_MUTED_LABEL') }}
              </span>
              <Switch
                :model-value="isNotificationsMuted"
                :disabled="isSavingNotificationsMuted"
                :aria-label="t('CONTACT_PANEL.NOTIFICATIONS_MUTED_LABEL')"
                @change="toggleNotificationsMuted"
              />
            </div>
          </section>

          <ContactLabels
            v-if="selectedContact.id"
            :contact-id="selectedContact.id"
          />

          <section
            data-testid="contact-card-custom-attributes"
            class="flex flex-col gap-2 rounded-xl border border-n-weak bg-n-alpha-1 p-4"
          >
            <h3 class="m-0 text-sm font-semibold text-n-slate-12">
              {{ t('CONTACTS_LAYOUT.DRAWER.CUSTOM_ATTRIBUTES') }}
            </h3>
            <ContactCustomAttributes
              :selected-contact="selectedContact"
              class="!px-0 !py-1"
            />
          </section>

          <Policy :permissions="['administrator']">
            <ConfirmContactDeleteDialog
              ref="confirmDeleteContactDialogRef"
              :selected-contact="selectedContact"
              @go-to-contacts-list="goToContactsList"
            />
          </Policy>
        </div>
      </template>

      <template #chat>
        <div class="relative flex flex-1 min-h-0 min-w-0 overflow-hidden">
          <div
            v-if="chatState === 'loading'"
            class="relative flex flex-1 items-center justify-center bg-n-surface-1"
          >
            <Spinner />
            <SidepanelSwitch hide-contact />
          </div>

          <div
            v-else-if="chatState === 'error'"
            data-testid="contact-card-chat-error"
            class="relative flex flex-1 flex-col items-center justify-center gap-3 px-6 text-center bg-n-surface-1"
          >
            <p class="m-0 text-sm text-n-slate-11">
              {{ t('CONTACTS_LAYOUT.DETAIL.LOAD_CHAT_ERROR') }}
            </p>
            <Button
              size="sm"
              variant="faded"
              color="slate"
              icon="i-lucide-refresh-cw"
              :label="t('CONTACTS_LAYOUT.DETAIL.RETRY')"
              @click="loadContactConversation(contactId)"
            />
            <SidepanelSwitch hide-contact />
          </div>

          <ConversationBox
            v-else-if="chatState === 'active' && hasLiveSelectedChat"
            class="flex-1 min-w-0"
            :inbox-id="currentChat.inbox_id"
            :is-on-expanded-layout="false"
          >
            <SidepanelSwitch hide-contact />
          </ConversationBox>

          <div
            v-else
            data-testid="contact-card-empty-chat"
            class="relative flex flex-1 flex-col items-center justify-center gap-4 px-6 text-center bg-n-surface-1"
          >
            <div
              class="grid size-12 place-items-center rounded-full bg-n-alpha-2 text-n-slate-11"
            >
              <span
                class="i-lucide-message-square-plus size-6"
                aria-hidden="true"
              />
            </div>
            <div class="flex max-w-sm flex-col gap-1">
              <h3 class="m-0 text-base font-semibold text-n-slate-12">
                {{ t('CONTACTS_LAYOUT.DETAIL.EMPTY_CHAT_TITLE') }}
              </h3>
              <p class="m-0 text-sm text-n-slate-11">
                {{ t('CONTACTS_LAYOUT.DETAIL.EMPTY_CHAT_DESC') }}
              </p>
            </div>
            <Button
              data-testid="contact-card-start-dialog"
              size="sm"
              color="blue"
              icon="i-lucide-message-square-plus"
              :label="t('CONTACTS_LAYOUT.DETAIL.START_DIALOG')"
              :is-loading="isStartingDialog"
              @click="startNewDialog"
            />
            <SidepanelSwitch hide-contact />
          </div>

          <ConversationSidebar
            hide-contact
            :current-chat="sidebarChatContext"
          />
        </div>
      </template>
    </ContactsDetailsLayout>

    <Dialog
      ref="editDialogRef"
      width="lg"
      overflow-y-auto
      :title="t('EDIT_CONTACT.TITLE')"
      :description="t('EDIT_CONTACT.DESC')"
      :confirm-button-label="
        t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.UPDATE_BUTTON')
      "
      :is-loading="isUpdatingContact"
      :disable-confirm-button="isEditFormInvalid"
      @confirm="handleUpdateContact"
    >
      <ContactsForm
        v-if="editContactData"
        ref="contactsFormRef"
        :contact-data="editContactData"
        @update="handleEditFormUpdate"
      />
    </Dialog>

    <Dialog
      ref="mergeDialogRef"
      width="lg"
      overflow-y-auto
      :show-cancel-button="false"
      :show-confirm-button="false"
      :title="t('CONTACTS_LAYOUT.DETAIL.MERGE_DUPLICATES')"
    >
      <ContactMerge
        v-if="selectedContact"
        :selected-contact="selectedContact"
        class="!px-0 !py-1"
        @go-to-contacts-list="goToContactsList"
        @reset-tab="closeMergeDialog"
      />
    </Dialog>
  </div>
</template>
