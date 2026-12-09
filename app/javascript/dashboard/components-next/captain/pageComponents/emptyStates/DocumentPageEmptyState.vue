<script setup>
import { ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { usePolicy } from 'dashboard/composables/usePolicy';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import { UPLOAD_FILE_ACCEPT } from 'dashboard/components-next/captain/pageComponents/document/documentUploadTypes';

const emit = defineEmits(['click', 'filesSelected']);

const { t } = useI18n();
const { checkPermissions } = usePolicy();
const canManage = checkPermissions(['administrator']);
const fileInputRef = ref(null);
const isDragOver = ref(false);

const triggerBrowse = () => {
  if (!canManage) return;
  fileInputRef.value?.click();
};

const onFileChange = event => {
  const files = Array.from(event.target?.files || []);
  if (files.length) emit('filesSelected', files);
  if (event.target) event.target.value = '';
};

const onDrop = () => {
  // Let parent Documents Index handle the dropped files once to avoid duplicate uploads.
  isDragOver.value = false;
};
</script>

<template>
  <div
    class="mx-auto flex w-full max-w-2xl flex-col items-center justify-center py-10"
    data-testid="documents-empty-state"
  >
    <div
      class="flex w-full flex-col items-center rounded-xl border-2 border-dashed px-6 py-10 text-center transition-[border-color,background-color] duration-150 ease-out"
      :class="
        isDragOver
          ? 'border-n-brand bg-n-brand/[0.04]'
          : 'border-n-weak bg-n-solid-1 hover:border-n-strong'
      "
      data-testid="documents-empty-dropzone"
      @dragenter.prevent="isDragOver = true"
      @dragover.prevent="isDragOver = true"
      @dragleave.prevent="isDragOver = false"
      @drop="onDrop"
    >
      <input
        ref="fileInputRef"
        type="file"
        multiple
        :accept="UPLOAD_FILE_ACCEPT"
        class="hidden"
        data-testid="documents-empty-file-input"
        @change="onFileChange"
      />

      <div
        class="mb-4 flex size-12 items-center justify-center rounded-xl border border-n-weak bg-n-solid-2 text-n-brand"
      >
        <Icon icon="i-lucide-upload-cloud" class="size-6" />
      </div>

      <h3 class="m-0 text-base font-medium text-n-slate-12">
        {{ t('CAPTAIN.DOCUMENTS.EMPTY_STATE.TITLE') }}
      </h3>
      <p class="mt-1.5 max-w-md text-sm leading-5 text-n-slate-11">
        {{ t('CAPTAIN.DOCUMENTS.EMPTY_STATE.SUBTITLE') }}
      </p>
      <p class="mt-2 text-xs text-n-slate-10">
        {{ t('CAPTAIN.DOCUMENTS.DROPZONE.SUBTITLE') }}
      </p>

      <div
        v-if="canManage"
        class="mt-6 flex flex-wrap items-center justify-center gap-2.5"
      >
        <Button
          solid
          blue
          sm
          icon="i-lucide-upload"
          :label="t('CAPTAIN.DOCUMENTS.DROPZONE.TITLE')"
          data-testid="documents-empty-upload-btn"
          @click="triggerBrowse"
        />
        <Button
          faded
          slate
          sm
          icon="i-lucide-link"
          :label="t('CAPTAIN.DOCUMENTS.DROPZONE.ADD_URL')"
          data-testid="documents-empty-url-btn"
          @click="emit('click')"
        />
      </div>
    </div>
  </div>
</template>
