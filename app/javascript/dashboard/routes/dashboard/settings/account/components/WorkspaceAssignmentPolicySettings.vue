<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import camelcaseKeys from 'camelcase-keys';
import { useAlert } from 'dashboard/composables';
import { useAccount } from 'dashboard/composables/useAccount';
import { usePolicy } from 'dashboard/composables/usePolicy';
import assignmentPoliciesAPI from 'dashboard/api/assignmentPolicies';
import Button from 'dashboard/components-next/button/Button.vue';
import Select from 'dashboard/components-next/select/Select.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import SectionLayout from './SectionLayout.vue';

const { t } = useI18n();
const { currentAccount, accountId, updateAccount } = useAccount();
const { checkPermissions } = usePolicy();

const availablePolicies = ref([]);
const selectedPolicyId = ref('');
const isFetching = ref(false);
const fetchFailed = ref(false);
const isSaving = ref(false);
const autoAssignmentEnabled = ref(true);
const assignOnFirstReplyEnabled = ref(false);
const assignOnNoteOrResolveEnabled = ref(false);
const isWorkspaceAdmin = computed(() => checkPermissions(['administrator']));
const savedPolicyId = computed(
  () => currentAccount.value?.settings?.conversation_assignment_policy_id
);

watch(
  () => currentAccount.value?.settings?.conversation_auto_assignment_enabled,
  value => {
    autoAssignmentEnabled.value = value !== false;
  },
  { immediate: true }
);
watch(
  () =>
    currentAccount.value?.settings?.conversation_assign_on_first_reply_enabled,
  value => {
    assignOnFirstReplyEnabled.value = value === true;
  },
  { immediate: true }
);
watch(
  () =>
    currentAccount.value?.settings
      ?.conversation_assign_on_note_or_resolve_enabled,
  value => {
    assignOnNoteOrResolveEnabled.value = value === true;
  },
  { immediate: true }
);

const enabledPolicies = computed(() =>
  availablePolicies.value.filter(item => item.enabled)
);

const formatPolicyLabel = name => {
  const trimmed = String(name || '').trim();
  if (!trimmed) return '';
  return trimmed.charAt(0).toUpperCase() + trimmed.slice(1);
};

const hasUnavailableSavedPolicy = computed(
  () =>
    !isFetching.value &&
    !fetchFailed.value &&
    savedPolicyId.value !== null &&
    savedPolicyId.value !== undefined &&
    !enabledPolicies.value.some(
      policy => String(policy.id) === String(savedPolicyId.value)
    )
);
const isDirty = computed(
  () => selectedPolicyId.value !== String(savedPolicyId.value ?? '')
);
const statusMessage = computed(() => {
  if (fetchFailed.value) {
    return t(
      'GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UNVERIFIED_NOTICE'
    );
  }

  if (hasUnavailableSavedPolicy.value) {
    return t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UNAVAILABLE');
  }

  return savedPolicyId.value
    ? t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_SELECTED_NOTICE')
    : t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_LEGACY_NOTICE');
});

const loadPolicies = async requestedAccountId => {
  if (!requestedAccountId) return;

  isFetching.value = true;
  fetchFailed.value = false;
  try {
    const response = await assignmentPoliciesAPI.get();
    if (String(accountId.value) !== String(requestedAccountId)) return;

    availablePolicies.value = camelcaseKeys(response.data, { deep: true });
  } catch {
    if (String(accountId.value) === String(requestedAccountId)) {
      availablePolicies.value = [];
      fetchFailed.value = true;
    }
  } finally {
    if (String(accountId.value) === String(requestedAccountId)) {
      isFetching.value = false;
    }
  }
};

const retryLoadPolicies = () => loadPolicies(accountId.value);

watch(
  accountId,
  requestedAccountId => {
    availablePolicies.value = [];
    selectedPolicyId.value = '';
    loadPolicies(requestedAccountId);
  },
  { immediate: true }
);

watch(
  savedPolicyId,
  value => {
    selectedPolicyId.value = String(value ?? '');
  },
  { immediate: true }
);

const savePolicy = async () => {
  if (!isWorkspaceAdmin.value || !isDirty.value || isSaving.value) return;

  const requestAccountId = accountId.value;
  const policyId = selectedPolicyId.value
    ? Number(selectedPolicyId.value)
    : null;
  isSaving.value = true;
  try {
    await updateAccount(
      { conversation_assignment_policy_id: policyId },
      { silent: true }
    );
    if (String(accountId.value) === String(requestAccountId)) {
      useAlert(
        t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UPDATE_SUCCESS')
      );
    }
  } catch {
    if (String(accountId.value) === String(requestAccountId)) {
      useAlert(
        t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UPDATE_ERROR')
      );
    }
  } finally {
    isSaving.value = false;
  }
};

const saveAutoAssignment = async nextValue => {
  if (!isWorkspaceAdmin.value || isSaving.value) return;
  const previous = !nextValue;
  autoAssignmentEnabled.value = nextValue;
  isSaving.value = true;
  try {
    await updateAccount(
      { conversation_auto_assignment_enabled: nextValue },
      { silent: true }
    );
  } catch {
    autoAssignmentEnabled.value = previous;
    useAlert(
      t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UPDATE_ERROR')
    );
  } finally {
    isSaving.value = false;
  }
};

const saveAssignOnFirstReply = async nextValue => {
  if (!isWorkspaceAdmin.value || isSaving.value) return;
  const previous = !nextValue;
  assignOnFirstReplyEnabled.value = nextValue;
  isSaving.value = true;
  try {
    await updateAccount(
      {
        conversation_assign_on_first_reply_enabled: nextValue,
      },
      { silent: true }
    );
  } catch {
    assignOnFirstReplyEnabled.value = previous;
    useAlert(
      t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UPDATE_ERROR')
    );
  } finally {
    isSaving.value = false;
  }
};

const saveAssignOnNoteOrResolve = async nextValue => {
  if (!isWorkspaceAdmin.value || isSaving.value) return;
  const previous = !nextValue;
  assignOnNoteOrResolveEnabled.value = nextValue;
  isSaving.value = true;
  try {
    await updateAccount(
      {
        conversation_assign_on_note_or_resolve_enabled: nextValue,
      },
      { silent: true }
    );
  } catch {
    assignOnNoteOrResolveEnabled.value = previous;
    useAlert(
      t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UPDATE_ERROR')
    );
  } finally {
    isSaving.value = false;
  }
};
</script>

<template>
  <SectionLayout
    :title="t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_TITLE')"
    :description="
      t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_DESCRIPTION')
    "
  >
    <div class="flex flex-col gap-5">
      <div class="divide-y divide-n-weak border-y border-n-weak">
        <div class="flex flex-col gap-1 py-3">
          <div class="flex items-center justify-between gap-3">
            <span class="min-w-0 text-heading-3 text-n-slate-12">
              {{ t('GENERAL_SETTINGS.CONVERSATIONS.AUTO_ASSIGNMENT_ENABLED') }}
            </span>
            <Switch
              data-test="workspace-auto-assignment"
              :model-value="autoAssignmentEnabled"
              :disabled="!isWorkspaceAdmin || isSaving"
              @update:model-value="saveAutoAssignment"
            />
          </div>
        </div>

        <div class="flex flex-col gap-1 py-3">
          <div class="flex items-center justify-between gap-3">
            <span class="min-w-0 text-heading-3 text-n-slate-12">
              {{
                t(
                  'GENERAL_SETTINGS.CONVERSATIONS.ASSIGN_ON_FIRST_REPLY_ENABLED'
                )
              }}
            </span>
            <Switch
              data-test="workspace-assign-on-first-reply"
              :model-value="assignOnFirstReplyEnabled"
              :disabled="!isWorkspaceAdmin || isSaving"
              @update:model-value="saveAssignOnFirstReply"
            />
          </div>
          <p class="mb-0 text-body-main text-n-slate-11">
            {{
              t(
                'GENERAL_SETTINGS.CONVERSATIONS.ASSIGN_ON_FIRST_REPLY_DESCRIPTION'
              )
            }}
          </p>
        </div>

        <div class="flex flex-col gap-1 py-3">
          <div class="flex items-center justify-between gap-3">
            <span class="min-w-0 text-heading-3 text-n-slate-12">
              {{
                t(
                  'GENERAL_SETTINGS.CONVERSATIONS.ASSIGN_ON_NOTE_OR_RESOLVE_ENABLED'
                )
              }}
            </span>
            <Switch
              data-test="workspace-assign-on-note-or-resolve"
              :model-value="assignOnNoteOrResolveEnabled"
              :disabled="!isWorkspaceAdmin || isSaving"
              @update:model-value="saveAssignOnNoteOrResolve"
            />
          </div>
          <p class="mb-0 text-body-main text-n-slate-11">
            {{
              t(
                'GENERAL_SETTINGS.CONVERSATIONS.ASSIGN_ON_NOTE_OR_RESOLVE_DESCRIPTION'
              )
            }}
          </p>
        </div>
      </div>

      <div class="flex flex-col gap-3">
        <div class="flex flex-col gap-1.5">
          <label
            for="workspace-assignment-policy-select"
            class="text-heading-3 text-n-slate-12"
          >
            {{ t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_LABEL') }}
          </label>
          <Select
            id="workspace-assignment-policy-select"
            v-model="selectedPolicyId"
            data-test="workspace-assignment-policy-select"
            :disabled="!isWorkspaceAdmin || isFetching || isSaving"
          >
            <option value="">
              {{
                t(
                  'GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_PLACEHOLDER'
                )
              }}
            </option>
            <option
              v-if="hasUnavailableSavedPolicy || (fetchFailed && savedPolicyId)"
              :value="String(savedPolicyId)"
            >
              {{
                t(
                  'GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_UNAVAILABLE_OPTION'
                )
              }}
            </option>
            <option
              v-for="policy in enabledPolicies"
              :key="policy.id"
              :value="String(policy.id)"
            >
              {{ formatPolicyLabel(policy.name) }}
            </option>
          </Select>
        </div>

        <p class="m-0 text-xs text-n-slate-11" role="status">
          {{ statusMessage }}
          {{
            t(
              'GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_PHONE_LINE_NOTE'
            )
          }}
        </p>

        <div v-if="fetchFailed" class="flex items-center gap-3">
          <p class="m-0 text-sm text-n-ruby-11" role="alert">
            {{
              t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_LOAD_ERROR')
            }}
          </p>
          <Button
            sm
            slate
            faded
            :label="t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_RETRY')"
            @click="retryLoadPolicies"
          />
        </div>

        <div v-if="isWorkspaceAdmin" class="flex justify-end pt-1">
          <Button
            data-test="workspace-assignment-policy-save"
            size="sm"
            :label="t('GENERAL_SETTINGS.CONVERSATIONS.ASSIGNMENT_POLICY_SAVE')"
            :disabled="!isDirty || isFetching || isSaving"
            :is-loading="isSaving"
            @click="savePolicy"
          />
        </div>
      </div>
    </div>
  </SectionLayout>
</template>
