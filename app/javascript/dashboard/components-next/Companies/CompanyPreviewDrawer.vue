<script setup>
import { computed, onBeforeUnmount, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useMapGetter } from 'dashboard/composables/store';
import { useCompaniesStore } from 'dashboard/stores/companies';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { dynamicTime } from 'shared/helpers/timeHelper';
import CrmDealsAPI from 'dashboard/api/crm/deals';

import DsPreviewDrawer from 'dashboard/components-next/ds/DsPreviewDrawer.vue';
import DsState from 'dashboard/components-next/ds/DsState.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Policy from 'dashboard/components/policy.vue';

const props = defineProps({
  company: {
    type: Object,
    default: null,
  },
  returnFocusElement: {
    type: Object,
    default: null,
  },
});

const emit = defineEmits(['close', 'openProfile', 'deleteCompany']);

const { t } = useI18n();
const route = useRoute();
const router = useRouter();
const companiesStore = useCompaniesStore();
const crmReferencesStore = useCrmReferencesStore();

const currentAccountId = useMapGetter('getCurrentAccountId');
const isFeatureEnabledOnAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);

const activeTab = ref('contacts');
const companyDeals = ref([]);
const isLoadingDeals = ref(false);
const dealsUnavailable = ref(false);
const stagesDictionaryError = ref(false);
const isRetryingStages = ref(false);
const tabErrors = reactive({
  contacts: false,
  notes: false,
  deals: false,
});

const tabRequestTokens = {
  contacts: 0,
  notes: 0,
  deals: 0,
};

const isOpen = computed(() => Boolean(props.company?.id));
const companyId = computed(() => props.company?.id ?? null);

const displayName = computed(
  () => props.company?.name || t('COMPANIES.UNNAMED')
);

const isCurrentCompanyContext = computed(
  () =>
    companyId.value !== null &&
    Number(companiesStore.activeCompanyId) === Number(companyId.value)
);

const companyContacts = computed(() =>
  isCurrentCompanyContext.value ? companiesStore.companyContacts || [] : []
);
const companyNotes = computed(() =>
  isCurrentCompanyContext.value ? companiesStore.companyNotes || [] : []
);
const uiFlags = computed(() => companiesStore.uiFlags || {});

const isLoadingContacts = computed(
  () =>
    isCurrentCompanyContext.value && Boolean(uiFlags.value?.fetchingContacts)
);
const isLoadingNotes = computed(
  () => isCurrentCompanyContext.value && Boolean(uiFlags.value?.fetchingNotes)
);

const isCrmDealsEnabled = computed(() => {
  if (typeof isFeatureEnabledOnAccount.value !== 'function') return true;
  if (!currentAccountId.value) return true;
  return Boolean(
    isFeatureEnabledOnAccount.value(currentAccountId.value, 'crm_deals')
  );
});

const stageNameById = computed(() => {
  const map = new Map();
  (crmReferencesStore.pipelines || []).forEach(pipeline => {
    (pipeline?.stages || []).forEach(stage => {
      if (stage?.id !== undefined && stage?.id !== null && stage?.name) {
        map.set(Number(stage.id), stage.name);
      }
    });
  });
  return map;
});

const resolveDealStageName = deal => {
  if (deal?.stage?.name) return deal.stage.name;
  const stageId = deal?.stage_id ?? deal?.stageId;
  if (stageId === null || stageId === undefined) return '';
  return stageNameById.value.get(Number(stageId)) || '';
};

const tabs = computed(() => [
  { key: 'contacts', label: t('COMPANIES.DRAWER.TABS.CONTACTS') },
  { key: 'notes', label: t('COMPANIES.DRAWER.TABS.NOTES') },
  { key: 'deals', label: t('COMPANIES.DRAWER.TABS.DEALS') },
]);

const normalizeDomainHref = domain => {
  const trimmed = String(domain || '').trim();
  if (!trimmed) return '';
  return /^https?:\/\//i.test(trimmed) ? trimmed : `https://${trimmed}`;
};

const hasUnresolvedDealStage = deals =>
  deals.some(deal => {
    if (deal?.stage?.name) return false;
    const stageId = deal?.stage_id ?? deal?.stageId;
    return (
      stageId !== null &&
      stageId !== undefined &&
      !stageNameById.value.has(Number(stageId))
    );
  });

const hasUnresolvedLoadedDealStage = computed(() =>
  hasUnresolvedDealStage(companyDeals.value)
);

const showStagesDictionaryError = computed(
  () => stagesDictionaryError.value && hasUnresolvedLoadedDealStage.value
);

watch(hasUnresolvedLoadedDealStage, unresolved => {
  if (!unresolved && stagesDictionaryError.value) {
    stagesDictionaryError.value = false;
  }
});

const resetLocalState = () => {
  tabRequestTokens.contacts += 1;
  tabRequestTokens.notes += 1;
  tabRequestTokens.deals += 1;
  companyDeals.value = [];
  isLoadingDeals.value = false;
  dealsUnavailable.value = false;
  stagesDictionaryError.value = false;
  isRetryingStages.value = false;
  tabErrors.contacts = false;
  tabErrors.notes = false;
  tabErrors.deals = false;
};

const loadDeals = async id => {
  tabRequestTokens.deals += 1;
  const token = tabRequestTokens.deals;
  companyDeals.value = [];
  dealsUnavailable.value = false;
  stagesDictionaryError.value = false;
  isRetryingStages.value = false;
  tabErrors.deals = false;

  if (!id) return;
  if (!isCrmDealsEnabled.value) {
    dealsUnavailable.value = true;
    return;
  }

  isLoadingDeals.value = true;
  try {
    let pipelinesFetchFailed = false;
    const pipelinesPromise = crmReferencesStore.pipelines?.length
      ? Promise.resolve()
      : crmReferencesStore
          .loadPipelines({ include_inactive_stages: true })
          .catch(() => {
            pipelinesFetchFailed = true;
          });

    const [response] = await Promise.all([
      CrmDealsAPI.get({
        company_id: id,
        per_page: 25,
      }),
      pipelinesPromise,
    ]);
    if (
      token !== tabRequestTokens.deals ||
      Number(companyId.value) !== Number(id)
    ) {
      return;
    }
    const payload = response?.data?.payload;
    const deals = Array.isArray(payload) ? payload : [];
    if (hasUnresolvedDealStage(deals)) {
      pipelinesFetchFailed = false;
      await crmReferencesStore
        .loadPipelines({ include_inactive_stages: true })
        .catch(() => {
          pipelinesFetchFailed = true;
        });
      if (
        token !== tabRequestTokens.deals ||
        Number(companyId.value) !== Number(id)
      ) {
        return;
      }
    }
    companyDeals.value = deals;
    stagesDictionaryError.value =
      pipelinesFetchFailed && hasUnresolvedDealStage(deals);
  } catch (error) {
    if (
      token !== tabRequestTokens.deals ||
      Number(companyId.value) !== Number(id)
    ) {
      return;
    }
    const status = error?.response?.status;
    if (status === 403 || status === 404) {
      dealsUnavailable.value = true;
    } else {
      tabErrors.deals = true;
    }
    companyDeals.value = [];
  } finally {
    if (
      token === tabRequestTokens.deals &&
      Number(companyId.value) === Number(id)
    ) {
      isLoadingDeals.value = false;
    }
  }
};

const loadTabData = async (tab, id) => {
  if (!id) return;
  if (tab === 'deals') {
    await loadDeals(id);
    return;
  }

  tabRequestTokens[tab] += 1;
  const token = tabRequestTokens[tab];
  tabErrors[tab] = false;

  try {
    if (tab === 'contacts') {
      await companiesStore.getCompanyContacts(id);
    } else if (tab === 'notes') {
      await companiesStore.getCompanyNotes(id);
    }
  } catch {
    if (
      token === tabRequestTokens[tab] &&
      Number(companyId.value) === Number(id)
    ) {
      tabErrors[tab] = true;
    }
  }
};

watch(
  companyId,
  id => {
    activeTab.value = 'contacts';
    resetLocalState();
    if (!id) {
      companiesStore.resetCompanyDetailState();
      return;
    }
    companiesStore.setActiveCompanyContext(id);
    loadTabData('contacts', id);
  },
  { immediate: true }
);

onBeforeUnmount(() => {
  resetLocalState();
  if (
    companyId.value !== null &&
    Number(companiesStore.activeCompanyId) === Number(companyId.value)
  ) {
    companiesStore.resetCompanyDetailState();
  }
});

const selectTab = tabKey => {
  activeTab.value = tabKey;
  loadTabData(tabKey, companyId.value);
};

const retryActiveTab = () => {
  loadTabData(activeTab.value, companyId.value);
};

const retryStagesDictionary = async () => {
  const id = companyId.value;
  if (!id || isRetryingStages.value) return;
  const token = tabRequestTokens.deals;
  isRetryingStages.value = true;
  try {
    await crmReferencesStore.loadPipelines({ include_inactive_stages: true });
    if (
      token !== tabRequestTokens.deals ||
      Number(companyId.value) !== Number(id)
    ) {
      return;
    }
    stagesDictionaryError.value = false;
  } catch {
    if (
      token !== tabRequestTokens.deals ||
      Number(companyId.value) !== Number(id)
    ) {
      return;
    }
    stagesDictionaryError.value = hasUnresolvedDealStage(companyDeals.value);
  } finally {
    if (
      token === tabRequestTokens.deals &&
      Number(companyId.value) === Number(id)
    ) {
      isRetryingStages.value = false;
    }
  }
};

const openContact = id => {
  if (!id) return;
  router.push({
    name: 'contacts_edit',
    params: {
      accountId: route.params.accountId,
      contactId: id,
    },
  });
};

const openDeal = deal => {
  if (!deal?.id) return;
  router.push({
    name: 'crm_deals_index',
    params: { accountId: route.params.accountId },
    query: { dealId: String(deal.id) },
  });
};

const formatDealAmount = deal => {
  const raw =
    deal?.amount ?? deal?.value ?? deal?.amount_cents ?? deal?.amountCents;
  if (raw === null || raw === undefined || raw === '') return '';
  const num = Number(raw);
  if (!Number.isFinite(num)) return String(raw);
  const currency = deal?.currency || '';
  return currency
    ? `${num.toLocaleString()} ${currency}`
    : num.toLocaleString();
};

const handleOpenProfile = () => {
  if (!companyId.value) return;
  emit('openProfile', companyId.value);
};
</script>

<template>
  <DsPreviewDrawer
    :open="isOpen"
    :title="displayName"
    :subtitle="company?.domain || ''"
    :focus-key="companyId"
    :return-focus-element="returnFocusElement"
    @close="emit('close')"
  >
    <template #header>
      <div class="flex min-w-0 items-center gap-3">
        <Avatar
          :name="displayName"
          :src="company?.avatarUrl || ''"
          :size="40"
          hide-offline-status
          class="shrink-0"
        />
        <div class="min-w-0 flex-1">
          <h2 class="m-0 truncate text-heading-2 text-n-slate-12">
            {{ displayName }}
          </h2>
          <p
            v-if="company?.domain"
            class="mb-0 mt-0.5 truncate text-label-small text-n-slate-11"
          >
            {{ company.domain }}
          </p>
        </div>
      </div>
    </template>

    <template #tabs>
      <div class="flex items-center gap-5" role="tablist">
        <button
          v-for="tab in tabs"
          :key="tab.key"
          type="button"
          role="tab"
          :aria-selected="activeTab === tab.key"
          :data-test-id="`company-drawer-tab-${tab.key}`"
          class="border-b-2 px-0 py-2.5 text-label font-medium transition-colors"
          :class="
            activeTab === tab.key
              ? 'border-n-brand text-n-blue-11'
              : 'border-transparent text-n-slate-11 hover:text-n-slate-12'
          "
          @click="selectTab(tab.key)"
        >
          {{ tab.label }}
        </button>
      </div>
    </template>

    <div class="flex flex-col gap-4">
      <dl
        class="m-0 grid grid-cols-[112px_minmax(0,1fr)] gap-x-3 gap-y-2 border-b border-n-weak pb-4 text-body-main"
      >
        <dt class="text-n-slate-11">
          {{ t('COMPANIES.DRAWER.FIELDS.DOMAIN') }}
        </dt>
        <dd class="m-0 min-w-0 truncate">
          <a
            v-if="company?.domain"
            :href="normalizeDomainHref(company.domain)"
            target="_blank"
            rel="noopener noreferrer"
            class="text-n-blue-11 hover:underline"
          >
            {{ company.domain }}
          </a>
          <span v-else class="text-n-slate-11">—</span>
        </dd>

        <dt class="text-n-slate-11">
          {{ t('COMPANIES.DRAWER.FIELDS.CONTACTS') }}
        </dt>
        <dd class="m-0 min-w-0 tabular-nums text-n-slate-12">
          {{ Number(company?.contactsCount || 0) }}
        </dd>

        <dt class="text-n-slate-11">
          {{ t('COMPANIES.DRAWER.FIELDS.LAST_ACTIVITY') }}
        </dt>
        <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
          {{
            company?.lastActivityAt ? dynamicTime(company.lastActivityAt) : '—'
          }}
        </dd>

        <dt class="text-n-slate-11">
          {{ t('COMPANIES.DRAWER.FIELDS.CREATED_AT') }}
        </dt>
        <dd class="m-0 min-w-0 tabular-nums text-n-slate-11">
          {{ company?.createdAt ? dynamicTime(company.createdAt) : '—' }}
        </dd>

        <template v-if="company?.description">
          <dt class="text-n-slate-11">
            {{ t('COMPANIES.DRAWER.FIELDS.DESCRIPTION') }}
          </dt>
          <dd class="m-0 min-w-0 text-body-para text-n-slate-11">
            {{ company.description }}
          </dd>
        </template>
      </dl>

      <div v-if="activeTab === 'contacts'" class="flex flex-col">
        <div
          v-if="isLoadingContacts"
          class="flex items-center justify-center py-6 text-n-slate-11"
        >
          <Spinner />
        </div>
        <DsState
          v-else-if="tabErrors.contacts"
          data-test-id="company-drawer-error-contacts"
          state="error"
          compact
          @retry="retryActiveTab"
        />
        <div
          v-else-if="companyContacts.length"
          class="flex flex-col divide-y divide-n-weak"
        >
          <button
            v-for="contact in companyContacts"
            :key="contact.id"
            type="button"
            class="flex w-full items-center gap-2.5 px-0 py-2.5 text-start transition-colors hover:text-n-blue-11"
            @click="openContact(contact.id)"
          >
            <Avatar
              :name="
                contact.name || t('COMPANIES.DETAIL.CONTACTS.UNNAMED_CONTACT')
              "
              :src="contact.thumbnail || ''"
              :size="28"
              rounded-full
              hide-offline-status
              class="shrink-0"
            />
            <div class="min-w-0 flex-1">
              <div class="truncate text-heading-3 text-n-slate-12">
                {{
                  contact.name || t('COMPANIES.DETAIL.CONTACTS.UNNAMED_CONTACT')
                }}
              </div>
              <div
                v-if="contact.phoneNumber || contact.email"
                class="truncate text-label-small tabular-nums text-n-slate-11"
              >
                {{ contact.phoneNumber || contact.email }}
              </div>
            </div>
            <span
              class="i-lucide-chevron-right size-4 shrink-0 text-n-slate-11"
              aria-hidden="true"
            />
          </button>
        </div>
        <p v-else class="mb-0 py-6 text-center text-body-main text-n-slate-11">
          {{ t('COMPANIES.DRAWER.EMPTY_CONTACTS') }}
        </p>
      </div>

      <div v-else-if="activeTab === 'notes'" class="flex flex-col">
        <div
          v-if="isLoadingNotes"
          class="flex items-center justify-center py-6 text-n-slate-11"
        >
          <Spinner />
        </div>
        <DsState
          v-else-if="tabErrors.notes"
          data-test-id="company-drawer-error-notes"
          state="error"
          compact
          @retry="retryActiveTab"
        />
        <div
          v-else-if="companyNotes.length"
          class="flex flex-col divide-y divide-n-weak"
        >
          <div
            v-for="note in companyNotes"
            :key="note.id"
            class="flex flex-col gap-1 py-2.5"
          >
            <div class="flex items-center justify-between gap-2">
              <span class="truncate text-heading-3 text-n-slate-12">
                {{ note.contact?.name || note.user?.name || '—' }}
              </span>
              <span
                v-if="note.createdAt"
                class="shrink-0 text-label-small tabular-nums text-n-slate-11"
              >
                {{ dynamicTime(note.createdAt) }}
              </span>
            </div>
            <p class="mb-0 whitespace-pre-wrap text-body-para text-n-slate-11">
              {{ note.content }}
            </p>
          </div>
        </div>
        <p v-else class="mb-0 py-6 text-center text-body-main text-n-slate-11">
          {{ t('COMPANIES.DRAWER.EMPTY_NOTES') }}
        </p>
      </div>

      <div v-else-if="activeTab === 'deals'" class="flex flex-col">
        <div
          v-if="isLoadingDeals"
          class="flex items-center justify-center py-6 text-n-slate-11"
        >
          <Spinner />
        </div>
        <p
          v-else-if="dealsUnavailable"
          class="mb-0 py-6 text-center text-body-main text-n-slate-11"
        >
          {{ t('COMPANIES.DRAWER.DEALS_UNAVAILABLE') }}
        </p>
        <DsState
          v-else-if="tabErrors.deals"
          data-test-id="company-drawer-error-deals"
          state="error"
          compact
          @retry="retryActiveTab"
        />
        <div
          v-else-if="companyDeals.length"
          class="flex flex-col divide-y divide-n-weak"
        >
          <div
            v-if="showStagesDictionaryError"
            data-test-id="company-drawer-stages-error"
            role="alert"
            class="flex items-center justify-between gap-3 pb-2.5 text-label-small text-n-slate-11"
          >
            <span class="flex min-w-0 items-center gap-1.5">
              <span
                class="size-[7px] shrink-0 rounded-full bg-n-status-bad"
                aria-hidden="true"
              />
              <span>{{ t('COMPANIES.DRAWER.STAGES_LOAD_ERROR') }}</span>
            </span>
            <Button
              data-test-id="company-drawer-retry-stages"
              :label="t('DESIGN_SYSTEM.STATE.RETRY')"
              variant="outline"
              color="slate"
              size="xs"
              :is-loading="isRetryingStages"
              class="shrink-0"
              @click="retryStagesDictionary"
            />
          </div>
          <button
            v-for="deal in companyDeals"
            :key="deal.id"
            type="button"
            class="flex w-full items-center justify-between gap-3 px-0 py-2.5 text-start transition-colors hover:text-n-blue-11"
            @click="openDeal(deal)"
          >
            <div class="min-w-0 flex-1">
              <div class="truncate text-heading-3 text-n-slate-12">
                {{ deal.title || deal.name || `#${deal.id}` }}
              </div>
              <div
                v-if="resolveDealStageName(deal)"
                class="truncate text-label-small text-n-slate-11"
              >
                {{ resolveDealStageName(deal) }}
              </div>
            </div>
            <span
              v-if="formatDealAmount(deal)"
              class="shrink-0 font-mono text-xs tabular-nums text-n-slate-12"
            >
              {{ formatDealAmount(deal) }}
            </span>
          </button>
        </div>
        <p v-else class="mb-0 py-6 text-center text-body-main text-n-slate-11">
          {{ t('COMPANIES.DRAWER.EMPTY_DEALS') }}
        </p>
      </div>
    </div>

    <template #footer>
      <div class="flex items-center gap-2">
        <Button
          data-test-id="company-drawer-open-profile"
          :label="t('COMPANIES.DRAWER.OPEN_FULL_PROFILE')"
          icon="i-lucide-arrow-up-right"
          trailing-icon
          variant="faded"
          color="slate"
          size="sm"
          class="flex-1"
          @click="handleOpenProfile"
        />
        <Policy :permissions="['administrator']">
          <Button
            data-test-id="company-drawer-delete"
            icon="i-lucide-trash"
            :aria-label="t('COMPANIES.ACTIONS.DELETE')"
            variant="ghost"
            color="ruby"
            size="sm"
            @click="emit('deleteCompany', company)"
          />
        </Policy>
      </div>
    </template>
  </DsPreviewDrawer>
</template>
