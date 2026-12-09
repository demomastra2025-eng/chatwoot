<script setup>
import { ref, reactive, computed, onMounted } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useStore } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import ContactAPI from 'dashboard/api/contacts';

import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';

const { t } = useI18n();
const route = useRoute();
const router = useRouter();
const store = useStore();

const duplicatePairs = ref([]);
const isLoading = ref(false);
const bulkDialog = ref(null);
const isBulkMerging = ref(false);
const activeFilter = ref(0);
const exactPairs = computed(() =>
  duplicatePairs.value.filter(pair => pair.confidence_score >= 95)
);
const filterTabs = computed(() => [
  {
    label: t('CONTACTS_DUPLICATES.FILTER_ALL'),
    count: duplicatePairs.value.length,
  },
  {
    label: t('CONTACTS_DUPLICATES.FILTER_EXACT'),
    count: exactPairs.value.length,
  },
  {
    label: t('CONTACTS_DUPLICATES.FILTER_REVIEW'),
    count: duplicatePairs.value.length - exactPairs.value.length,
  },
]);
const activePairId = ref(null);
const searchQuery = ref('');
const swappedPairIds = reactive({});

const fetchDuplicates = async () => {
  isLoading.value = true;
  try {
    const { data } = await ContactAPI.getDuplicates();
    duplicatePairs.value = data?.payload || [];
  } catch (error) {
    useAlert(t('CONTACTS_DUPLICATES.ACTIONS.MERGE_ERROR'));
  } finally {
    isLoading.value = false;
  }
};

const matchesContactQuery = (contact, query) => {
  if (!contact) return false;
  const values = [
    contact.name,
    contact.phone_number,
    contact.email,
    contact.identifier_masked,
    contact.patient_code,
    contact.birth_date,
    ...(contact.secondary_phones || []),
  ];
  return values.some(val =>
    String(val || '')
      .toLowerCase()
      .includes(query)
  );
};

const filteredPairs = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();
  return [...duplicatePairs.value]
    .sort((a, b) => (b.confidence_score || 0) - (a.confidence_score || 0))
    .filter(
      pair =>
        activeFilter.value === 0 ||
        (activeFilter.value === 1
          ? pair.confidence_score >= 95
          : !(pair.confidence_score >= 95))
    )
    .filter(
      pair =>
        matchesContactQuery(pair.primary_contact, query) ||
        matchesContactQuery(pair.conflicting_contact, query)
    );
});

const reasonLabel = reason => t(`CONTACTS_DUPLICATES.REASONS.${reason}`);

const contactTitle = contact => {
  if (!contact) return '';
  return contact.name || `#${contact.id}`;
};

const isRightSelected = pairId => Boolean(swappedPairIds[pairId]);

const togglePrimarySide = pairId => {
  swappedPairIds[pairId] = !swappedPairIds[pairId];
};

const resolvePairContacts = pair => {
  if (isRightSelected(pair.id)) {
    return {
      baseContact: pair.conflicting_contact,
      mergeeContact: pair.primary_contact,
    };
  }
  return {
    baseContact: pair.primary_contact,
    mergeeContact: pair.conflicting_contact,
  };
};

const buildActivitySummary = contact => {
  if (!contact) return '';
  const items = [
    {
      count: Number(contact.conversations_count || 0),
      label: t('CONTACTS_DUPLICATES.FIELDS.CONVERSATIONS'),
    },
    {
      count: Number(contact.appointments_count || 0),
      label: t('CONTACTS_DUPLICATES.FIELDS.APPOINTMENTS'),
    },
    {
      count: Number(contact.deals_count || 0),
      label: t('CONTACTS_DUPLICATES.FIELDS.DEALS'),
    },
    {
      count: Number(contact.call_sessions_count || 0),
      label: t('CONTACTS_DUPLICATES.FIELDS.CALLS'),
    },
  ].filter(item => item.count > 0);

  return items.map(item => `${item.label}: ${item.count}`).join(' · ');
};

const buildSecondaryMeta = contact => {
  if (!contact) return [];
  const meta = [];
  if (contact.identifier_masked) {
    meta.push(
      `${t('CONTACTS_DUPLICATES.FIELDS.IIN')}: ${contact.identifier_masked}`
    );
  }
  if (contact.patient_code) {
    meta.push(
      `${t('CONTACTS_DUPLICATES.FIELDS.PATIENT_CODE')}: ${contact.patient_code}`
    );
  }
  if (contact.birth_date) {
    meta.push(contact.birth_date);
  }
  if (contact.email) {
    meta.push(contact.email);
  }
  if (contact.secondary_phones?.length) {
    meta.push(contact.secondary_phones.join(', '));
  }
  return meta;
};

const openContact = contact => {
  if (!contact?.id) return;
  router.push({
    name: 'contacts_edit',
    params: {
      accountId: route.params.accountId,
      contactId: contact.id,
    },
  });
};

const mergePair = async pair => {
  const { baseContact, mergeeContact } = resolvePairContacts(pair);
  if (!baseContact?.id || !mergeeContact?.id) return false;
  activePairId.value = pair.id;
  try {
    await store.dispatch('contacts/merge', {
      parentId: baseContact.id,
      childId: mergeeContact.id,
    });
    duplicatePairs.value = duplicatePairs.value.filter(
      item =>
        item.id !== pair.id &&
        item.primary_contact?.id !== mergeeContact.id &&
        item.conflicting_contact?.id !== mergeeContact.id
    );
    if (!isBulkMerging.value)
      useAlert(t('CONTACTS_DUPLICATES.ACTIONS.MERGE_SUCCESS'));
    return true;
  } catch (error) {
    const message =
      error?.response?.data?.error ||
      error?.message ||
      t('CONTACTS_DUPLICATES.ACTIONS.MERGE_ERROR');
    useAlert(message);
    return false;
  } finally {
    activePairId.value = null;
  }
};

const dismissPair = async pair => {
  const firstId = pair.primary_contact?.id;
  const secondId = pair.conflicting_contact?.id;
  if (!firstId || !secondId) return;

  activePairId.value = pair.id;
  try {
    await ContactAPI.dismissDuplicate(firstId, secondId);
    duplicatePairs.value = duplicatePairs.value.filter(
      item => item.id !== pair.id
    );
    useAlert(t('CONTACTS_DUPLICATES.ACTIONS.DISMISS_SUCCESS'));
  } catch (error) {
    useAlert(t('CONTACTS_DUPLICATES.ACTIONS.DISMISS_ERROR'));
  } finally {
    activePairId.value = null;
  }
};

const mergeExact = async () => {
  if (isBulkMerging.value || activePairId.value) return;
  isBulkMerging.value = true;
  const snapshot = [...exactPairs.value];
  const mergedInto = new Map();
  const survivingId = id => mergedInto.get(id) || id;
  await snapshot.reduce(async (previous, pair) => {
    if (!(await previous)) return false;
    const mappedPair = {
      ...pair,
      primary_contact: {
        ...pair.primary_contact,
        id: survivingId(pair.primary_contact.id),
      },
      conflicting_contact: {
        ...pair.conflicting_contact,
        id: survivingId(pair.conflicting_contact.id),
      },
    };
    const { baseContact, mergeeContact } = resolvePairContacts(mappedPair);
    if (baseContact.id === mergeeContact.id) return true;
    if (!(await mergePair(mappedPair))) return false;
    mergedInto.forEach((target, id) => {
      if (target === mergeeContact.id) mergedInto.set(id, baseContact.id);
    });
    mergedInto.set(mergeeContact.id, baseContact.id);
    return true;
  }, Promise.resolve(true));
  isBulkMerging.value = false;
  bulkDialog.value.close();
  await fetchDuplicates();
};

onMounted(fetchDuplicates);
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-background">
    <header
      class="flex flex-wrap items-center justify-between gap-3 border-b border-n-weak px-6 py-3"
    >
      <div>
        <h1 class="text-base font-semibold text-n-slate-12">
          {{ t('CONTACTS_DUPLICATES.TITLE') }}
        </h1>
      </div>
      <div class="flex items-center gap-2">
        <Input
          v-model="searchQuery"
          type="search"
          size="sm"
          :placeholder="t('CONTACTS_DUPLICATES.SEARCH_PLACEHOLDER')"
        />
        <Button
          type="button"
          variant="ghost"
          color="slate"
          size="sm"
          icon="i-lucide-refresh-cw"
          :aria-label="t('CONTACTS_DUPLICATES.REFRESH')"
          :title="t('CONTACTS_DUPLICATES.REFRESH')"
          :is-loading="isLoading"
          :disabled="isBulkMerging || !!activePairId"
          @click="fetchDuplicates"
        />
      </div>
    </header>
    <div class="flex flex-wrap items-center justify-between gap-3 px-6 py-3">
      <TabBar
        :tabs="filterTabs"
        :initial-active-tab="activeFilter"
        @tab-changed="activeFilter = filterTabs.indexOf($event)"
      />
      <Button
        v-if="exactPairs.length"
        type="button"
        size="sm"
        :label="
          t('CONTACTS_DUPLICATES.BULK_MERGE', { count: exactPairs.length })
        "
        :disabled="isBulkMerging || !!activePairId || isLoading"
        @click="bulkDialog.open()"
      />
    </div>
    <div class="flex-1 overflow-y-auto px-6">
      <Spinner v-if="isLoading" />
      <p
        v-else-if="!filteredPairs.length"
        class="py-12 text-center text-n-slate-11"
      >
        {{ t('CONTACTS_DUPLICATES.EMPTY_TITLE') }}
      </p>
      <article
        v-for="pair in filteredPairs"
        :key="pair.id"
        data-testid="duplicate-pair-row"
        class="flex min-w-0 flex-col gap-3 border-b border-n-weak py-4 lg:flex-row lg:items-center"
      >
        <div
          data-testid="duplicate-contacts"
          class="flex min-w-0 flex-1 flex-col gap-3 sm:flex-row sm:items-start"
        >
          <div
            v-for="(contact, index) in [
              resolvePairContacts(pair).baseContact,
              resolvePairContacts(pair).mergeeContact,
            ]"
            :key="contact.id"
            class="min-w-0 flex-1"
            :data-testid="
              index === 0 ? 'duplicate-contact-left' : 'duplicate-contact-right'
            "
          >
            <div class="text-xs text-n-slate-11">
              {{
                t(
                  index === 0
                    ? 'CONTACTS_DUPLICATES.KEEP_BADGE'
                    : 'CONTACTS_DUPLICATES.MERGE_INTO_BADGE'
                )
              }}
            </div>
            <Button
              type="button"
              variant="link"
              color="slate"
              class="max-w-full"
              :label="contactTitle(contact)"
              @click="openContact(contact)"
            />
            <p class="text-sm text-n-slate-12">
              {{ contact.phone_number || '—' }}
            </p>
            <p class="break-words text-xs text-n-slate-11">
              {{ buildSecondaryMeta(contact).join(' · ') }}
            </p>
            <p
              v-if="buildActivitySummary(contact)"
              data-testid="contact-activity-pill"
              class="break-words text-xs text-n-slate-11"
            >
              {{ buildActivitySummary(contact) }}
            </p>
            <Button
              v-if="index === 0"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-arrow-left-right"
              data-testid="swap-primary-btn"
              :aria-label="t('CONTACTS_DUPLICATES.SWAP_DIRECTION')"
              :title="t('CONTACTS_DUPLICATES.SWAP_DIRECTION')"
              :disabled="isBulkMerging || !!activePairId"
              @click="togglePrimarySide(pair.id)"
            />
          </div>
        </div>
        <span
          class="w-fit shrink-0 rounded px-2 py-1 text-xs"
          :class="
            pair.confidence_score >= 95
              ? 'bg-n-teal-3 text-n-teal-11'
              : pair.confidence_score >= 70
                ? 'bg-n-amber-3 text-n-amber-11'
                : 'bg-n-alpha-2 text-n-slate-11'
          "
          >{{ pair.confidence_score }}% ·
          {{
            reasonLabel(pair.primary_match_reason || pair.match_reasons[0])
          }}</span
        >
        <div
          data-testid="duplicate-pair-actions"
          class="flex shrink-0 items-center gap-2"
        >
          <Button
            type="button"
            data-testid="merge-pair-btn"
            size="sm"
            :is-loading="activePairId === pair.id"
            :disabled="isBulkMerging || !!activePairId"
            :label="t('CONTACTS_DUPLICATES.ACTIONS.MERGE')"
            @click="mergePair(pair)"
          />
          <Button
            type="button"
            data-testid="dismiss-pair-btn"
            variant="ghost"
            color="slate"
            size="sm"
            :disabled="isBulkMerging || !!activePairId"
            :label="t('CONTACTS_DUPLICATES.ACTIONS.DISMISS_SHORT')"
            @click="dismissPair(pair)"
          />
        </div>
      </article>
    </div>
    <Dialog
      ref="bulkDialog"
      type="alert"
      :title="t('CONTACTS_DUPLICATES.BULK_MERGE', { count: exactPairs.length })"
      :description="t('CONTACTS_DUPLICATES.BULK_CONFIRM')"
      :confirm-button-label="t('CONTACTS_DUPLICATES.ACTIONS.MERGE')"
      :is-loading="isBulkMerging"
      :disable-confirm-button="isBulkMerging"
      @confirm="mergeExact"
    />
  </section>
</template>
