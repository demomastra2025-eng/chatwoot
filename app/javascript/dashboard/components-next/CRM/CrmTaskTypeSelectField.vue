<script setup>
import { computed, nextTick, reactive, ref } from 'vue';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import { useAlert } from 'dashboard/composables';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import {
  extractCrmError,
  formatCrmErrorMessage,
} from 'dashboard/stores/crm/shared';
import { isSystemTaskType, taskTypeLabel } from './taskCatalogLabels';
import { CRM_TASK_TYPE_ICONS, normalizeCrmTaskTypeIcon } from './taskTypeIcons';
import {
  CRM_TASK_TYPE_COLORS,
  DEFAULT_CRM_TASK_TYPE_COLOR,
  normalizeCrmTaskTypeColor,
} from './taskTypeMetadata';

const props = defineProps({
  modelValue: { type: String, default: '' },
  options: { type: Array, required: true },
  label: { type: String, default: '' },
  disabled: { type: Boolean, default: false },
});
const emit = defineEmits(['update:modelValue']);

defineOptions({ inheritAttrs: false });

const { t } = useI18n();
const { checkPermissions } = usePolicy();
const referencesStore = useCrmReferencesStore();

const canManage = computed(
  () =>
    !props.disabled &&
    checkPermissions(['administrator', 'crm_settings_manage'])
);
const search = ref('');
const editor = reactive({
  open: false,
  id: null,
  code: '',
  name: '',
  icon: CRM_TASK_TYPE_ICONS[0],
  color: DEFAULT_CRM_TASK_TYPE_COLOR,
});
const isSaving = computed(() => referencesStore.ui.isSavingTaskCatalog);

const normalize = value =>
  String(value || '')
    .trim()
    .toLowerCase();
const searchText = computed(() => search.value.trim());
const createLabel = computed(() => {
  if (!canManage.value) return '';
  if (!searchText.value) return t('CRM.TASKS.TYPE_MANAGER.CREATE');
  const exists = props.options.some(
    option => normalize(option.label) === normalize(searchText.value)
  );
  return exists ? '' : t('CRM.TASKS.TYPE_MANAGER.CREATE_NAMED');
});
const typeByCode = code =>
  referencesStore.taskTypes.find(type => type.code === code);
const canDelete = computed(
  () => editor.id && !isSystemTaskType({ code: editor.code })
);

const decoratedOptions = computed(() =>
  props.options.map(option => {
    const stored = typeByCode(option.value);
    const color = normalizeCrmTaskTypeColor(
      option.iconColor || stored?.color,
      option.value
    );
    const icon =
      option.icon ||
      (stored?.icon ? normalizeCrmTaskTypeIcon(stored.icon) : undefined);
    return {
      ...option,
      ...(icon ? { icon } : {}),
      iconColor: color,
      accentColor: color,
    };
  })
);

const nextPaletteColor = () => {
  const used = new Set(
    referencesStore.taskTypes.map(type =>
      normalizeCrmTaskTypeColor(type.color, type.code)
    )
  );
  return (
    CRM_TASK_TYPE_COLORS.find(color => !used.has(color)) ||
    DEFAULT_CRM_TASK_TYPE_COLOR
  );
};

const openEditor = (type = null, name = '') => {
  Object.assign(editor, {
    open: true,
    id: type?.id || null,
    code: type?.code || '',
    name: type ? taskTypeLabel(type, t) : name,
    icon: normalizeCrmTaskTypeIcon(type?.icon),
    color: type
      ? normalizeCrmTaskTypeColor(type.color, type.code)
      : nextPaletteColor(),
  });
};
const closeEditor = () => {
  editor.open = false;
};

const fallbackCode = () => {
  const active = referencesStore.taskTypes.filter(
    type => type.active !== false
  );
  return (active.find(type => type.default) || active[0])?.code || 'task';
};

const save = async () => {
  const name = editor.name.trim();
  if (!canManage.value || !name || isSaving.value) return;
  try {
    const saved = await referencesStore.saveTaskType({
      ...(editor.id ? { id: editor.id } : { active: true }),
      color: editor.color,
      icon: editor.icon,
      name,
    });
    if (!saved) return;
    closeEditor();
    // Parents build the options from the store; let them re-render first.
    await nextTick();
    emit('update:modelValue', saved.code);
    useAlert(t('CRM.TASKS.TYPE_MANAGER.SAVED'));
  } catch (error) {
    useAlert(formatCrmErrorMessage(error, t));
  }
};

const editFromDropdown = (option, closeDropdown) => {
  const type = typeByCode(option.value);
  if (!type) return;
  closeDropdown?.();
  openEditor(type);
};

// A type used by tasks cannot be deleted; the backend allows to archive it.
const deleteOrHide = async id => {
  try {
    await referencesStore.deleteTaskType({ id });
    return t('CRM.TASKS.TYPE_MANAGER.DELETED');
  } catch (error) {
    if (extractCrmError(error).code !== 'TASK_TYPE_IN_USE') throw error;
    await referencesStore.saveTaskType({ id, active: false });
    return t('CRM.TASKS.TYPE_MANAGER.HIDDEN');
  }
};

const remove = async () => {
  if (!canManage.value || !canDelete.value || isSaving.value) return;
  const wasSelected = editor.code === props.modelValue;
  try {
    const message = await deleteOrHide(editor.id);
    closeEditor();
    await nextTick();
    if (wasSelected) emit('update:modelValue', fallbackCode());
    useAlert(message);
  } catch (error) {
    useAlert(formatCrmErrorMessage(error, t));
  }
};
</script>

<template>
  <div class="grid min-w-0 gap-2">
    <SchedulingSelectField
      v-bind="$attrs"
      :label="label"
      :model-value="modelValue"
      :options="decoratedOptions"
      :disabled="disabled"
      :create-option-label="createLabel"
      :show-create-always="canManage && !searchText"
      @open="search = ''"
      @search="search = $event"
      @create="openEditor(null, $event)"
      @update:model-value="emit('update:modelValue', $event)"
    >
      <template v-if="canManage" #option-action="{ option, close }">
        <Button
          v-if="typeByCode(option.value)"
          type="button"
          size="xs"
          variant="ghost"
          color="slate"
          icon="i-lucide-pencil"
          class="shrink-0"
          :aria-label="
            $t('CRM.TASKS.TYPE_MANAGER.EDIT', { name: option.label })
          "
          data-testid="crm-task-type-edit"
          @click.stop="editFromDropdown(option, close)"
        />
      </template>
    </SchedulingSelectField>

    <Teleport to="body">
      <div
        v-if="editor.open"
        data-modal-safe-interaction
        data-testid="crm-task-type-editor-backdrop"
        class="fixed inset-0 z-[130] flex items-center justify-center bg-modal-backdrop-light p-4 backdrop-blur-[2px] dark:bg-modal-backdrop-dark"
        @click.self="closeEditor"
        @keydown.esc.prevent.stop="closeEditor"
      >
        <div
          data-modal-safe-interaction
          role="dialog"
          aria-modal="true"
          class="grid w-full max-w-sm gap-3 rounded-xl border border-n-weak bg-n-solid-2 p-4 shadow-[0_12px_32px_rgba(15,23,42,0.14)] outline-none focus:outline-none"
          data-testid="crm-task-type-editor"
          @keydown.esc.prevent.stop="closeEditor"
        >
          <p class="mb-0 text-sm font-medium text-n-slate-12">
            {{
              editor.id
                ? $t('CRM.TASKS.TYPE_MANAGER.EDIT_TITLE')
                : $t('CRM.TASKS.TYPE_MANAGER.NEW_TITLE')
            }}
          </p>
          <div @keydown.enter.prevent.stop="save">
            <Input
              v-model="editor.name"
              size="sm"
              autofocus
              :aria-label="$t('CRM.TASKS.TYPE_MANAGER.NAME')"
              :placeholder="$t('CRM.TASKS.TYPE_MANAGER.NAME')"
              data-testid="crm-task-type-name"
            />
          </div>
          <div
            class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-start"
          >
            <fieldset class="m-0 min-w-0 border-0 p-0">
              <legend class="mb-1.5 p-0 text-xs text-n-slate-11">
                {{ $t('CRM.TASKS.TYPE_MANAGER.ICON') }}
              </legend>
              <div
                class="flex flex-wrap gap-0.5"
                data-testid="crm-task-type-icons"
              >
                <Button
                  v-for="(icon, index) in CRM_TASK_TYPE_ICONS"
                  :key="icon"
                  type="button"
                  size="sm"
                  :variant="editor.icon === icon ? 'faded' : 'ghost'"
                  color="slate"
                  :icon="icon"
                  :style="
                    editor.icon === icon
                      ? {
                          color: editor.color,
                          backgroundColor: `${editor.color}18`,
                        }
                      : undefined
                  "
                  :aria-label="
                    $t('CRM.TASKS.TYPE_MANAGER.ICON_OPTION', {
                      number: index + 1,
                    })
                  "
                  :aria-pressed="editor.icon === icon ? 'true' : 'false'"
                  @click="editor.icon = icon"
                />
              </div>
            </fieldset>

            <fieldset class="m-0 min-w-0 border-0 p-0">
              <legend class="mb-1.5 p-0 text-xs text-n-slate-11">
                {{ $t('CRM.TASKS.TYPE_MANAGER.COLOR') }}
              </legend>
              <div
                class="grid grid-cols-5 gap-1.5"
                data-testid="crm-task-type-colors"
              >
                <button
                  v-for="(color, index) in CRM_TASK_TYPE_COLORS"
                  :key="color"
                  type="button"
                  class="size-5 shrink-0 rounded-full p-0 outline outline-1 outline-n-weak transition-transform duration-150 ease-out hover:scale-110 active:scale-[0.97] focus-visible:outline-2 focus-visible:outline-n-brand"
                  :class="
                    editor.color === color
                      ? 'ring-2 ring-n-slate-9 ring-offset-2 ring-offset-n-solid-2'
                      : ''
                  "
                  :style="{ backgroundColor: color }"
                  :aria-label="
                    $t('CRM.TASKS.TYPE_MANAGER.COLOR_OPTION', {
                      number: index + 1,
                    })
                  "
                  :aria-pressed="editor.color === color ? 'true' : 'false'"
                  :data-color="color"
                  @click="editor.color = color"
                />
              </div>
            </fieldset>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <Button
              v-if="canDelete"
              type="button"
              size="xs"
              variant="ghost"
              color="ruby"
              icon="i-lucide-trash-2"
              :label="$t('CRM.TASKS.TYPE_MANAGER.DELETE')"
              :disabled="isSaving"
              data-testid="crm-task-type-delete"
              @click="remove"
            />
            <div class="ms-auto flex items-center gap-2">
              <Button
                type="button"
                size="xs"
                variant="faded"
                color="slate"
                :label="$t('CRM.GENERAL.CANCEL')"
                @click="closeEditor"
              />
              <Button
                type="button"
                size="xs"
                :label="$t('CRM.GENERAL.SAVE')"
                :disabled="!editor.name.trim() || isSaving"
                :is-loading="isSaving"
                data-testid="crm-task-type-save"
                @click="save"
              />
            </div>
          </div>
        </div>
      </div>
    </Teleport>
  </div>
</template>
