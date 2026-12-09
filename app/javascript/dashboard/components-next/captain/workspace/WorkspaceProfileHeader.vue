<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';

import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';

// Compact identity bar for the workspace's one AI agent: avatar and inline
// editable manager name. Power controls live in WorkspaceCommandCenter.
const props = defineProps({
  profile: { type: Object, default: () => ({}) },
  canEdit: { type: Boolean, default: false },
  savingName: { type: Boolean, default: false },
  avatarBusy: { type: Boolean, default: false },
});

const emit = defineEmits(['saveName', 'uploadAvatar', 'deleteAvatar']);

const { t } = useI18n();

const NAME_MAX_LENGTH = 80;

const isEditingName = ref(false);
const nameDraft = ref('');
const avatarPreview = ref('');

const displayName = computed(() => String(props.profile?.display_name || ''));
const avatarSrc = computed(
  () => avatarPreview.value || props.profile?.avatar_url || ''
);
const trimmedDraft = computed(() => nameDraft.value.trim());
const nameError = computed(() => {
  if (!isEditingName.value || trimmedDraft.value) return '';
  return t('CAPTAIN.WORKSPACE.NAME_REQUIRED');
});

const startEditingName = () => {
  if (!props.canEdit) return;
  nameDraft.value = displayName.value;
  isEditingName.value = true;
};

const cancelEditingName = () => {
  isEditingName.value = false;
  nameDraft.value = '';
};

const submitName = () => {
  if (!trimmedDraft.value || props.savingName) return;
  if (trimmedDraft.value === displayName.value) {
    cancelEditingName();
    return;
  }
  emit('saveName', trimmedDraft.value);
};

// The parent closes the editor by saving: the name in the profile changes.
watch([displayName, () => props.savingName], () => {
  if (
    isEditingName.value &&
    !props.savingName &&
    displayName.value === trimmedDraft.value
  ) {
    cancelEditingName();
  }
});

const handleAvatarUpload = ({ file, url }) => {
  if (!props.canEdit || !file || props.avatarBusy) return;
  avatarPreview.value = url || '';
  emit('uploadAvatar', file);
};

const handleAvatarDelete = () => {
  if (!props.canEdit || props.avatarBusy) return;
  avatarPreview.value = '';
  emit('deleteAvatar');
};

watch(
  () => props.avatarBusy,
  (busy, wasBusy) => {
    if (wasBusy && !busy) avatarPreview.value = '';
  }
);
</script>

<template>
  <section
    class="flex items-center rounded-xl bg-n-solid-2 px-5 py-3.5 outline outline-1 -outline-offset-1 outline-n-container"
    data-testid="workspace-profile"
  >
    <div class="flex min-w-0 flex-1 items-center gap-3.5">
      <Avatar
        :src="avatarSrc"
        :name="displayName || t('CAPTAIN.WORKSPACE.TITLE')"
        :size="48"
        icon-name="i-woot-captain"
        rounded-full
        :allow-upload="canEdit && !avatarBusy"
        @upload="handleAvatarUpload"
        @delete="handleAvatarDelete"
      />
      <div class="flex min-w-0 flex-1 items-center">
        <form
          v-if="isEditingName"
          class="flex flex-wrap items-start gap-2"
          data-testid="workspace-name-form"
          @submit.prevent="submitName"
        >
          <div class="w-64 max-w-full">
            <Input
              v-model="nameDraft"
              autofocus
              :placeholder="t('CAPTAIN.WORKSPACE.NAME_PLACEHOLDER')"
              :maxlength="NAME_MAX_LENGTH"
              :message="nameError"
              :message-type="nameError ? 'error' : 'info'"
              :disabled="savingName"
              data-testid="workspace-name-input"
            />
          </div>
          <Button
            type="submit"
            :label="t('CAPTAIN.WORKSPACE.SAVE')"
            size="sm"
            :disabled="!trimmedDraft || savingName"
            :is-loading="savingName"
            data-testid="workspace-name-save"
          />
          <Button
            type="button"
            :label="t('CAPTAIN.WORKSPACE.CANCEL')"
            size="sm"
            variant="ghost"
            color="slate"
            :disabled="savingName"
            @click="cancelEditingName"
          />
        </form>
        <div v-else class="group/name flex min-w-0 items-center gap-1.5">
          <h2
            class="m-0 truncate text-heading-2 text-n-slate-12"
            :class="canEdit ? 'cursor-pointer' : ''"
            :title="displayName"
            data-testid="workspace-name"
            @click="canEdit && startEditingName()"
          >
            {{ displayName || t('CAPTAIN.WORKSPACE.TITLE') }}
          </h2>
          <Button
            v-if="canEdit"
            type="button"
            icon="i-lucide-pencil"
            size="xs"
            variant="ghost"
            color="slate"
            :aria-label="t('CAPTAIN.WORKSPACE.EDIT_NAME')"
            data-testid="workspace-edit-name"
            @click="startEditingName"
          />
        </div>
      </div>
    </div>
  </section>
</template>
