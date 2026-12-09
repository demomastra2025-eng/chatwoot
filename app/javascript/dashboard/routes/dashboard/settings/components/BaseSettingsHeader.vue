<script setup>
import { computed } from 'vue';
import CustomBrandPolicyWrapper from 'dashboard/components/CustomBrandPolicyWrapper.vue';
import { getHelpUrlForFeature } from '../../../../helper/featureHelper';
import BackButton from '../../../../components/widgets/BackButton.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';

const props = defineProps({
  title: {
    type: String,
    required: true,
  },
  description: {
    type: String,
    default: '',
  },
  linkText: {
    type: String,
    default: '',
  },
  featureName: {
    type: String,
    default: '',
  },
  backButtonLabel: {
    type: String,
    default: '',
  },
  backButtonUrl: {
    type: [String, Object],
    default: '',
  },
  searchPlaceholder: {
    type: String,
    default: '',
  },
  fullBleed: {
    type: Boolean,
    default: true,
  },
});

const searchQuery = defineModel('searchQuery', { type: String, default: '' });

const helpURL = computed(() => getHelpUrlForFeature(props.featureName));
</script>

<template>
  <div class="flex flex-col w-full min-w-0">
    <div :class="fullBleed ? '-mx-6 min-w-0' : 'min-w-0'">
      <DsPageHeader
        :title="title"
        :sticky="false"
        :class="fullBleed ? '' : '!px-0'"
      >
        <template v-if="backButtonLabel" #back>
          <BackButton
            compact
            :button-label="backButtonLabel"
            :back-url="backButtonUrl"
          />
        </template>

        <template
          v-if="searchPlaceholder || $slots.count || $slots.actions"
          #actions
        >
          <Input
            v-if="searchPlaceholder"
            v-model="searchQuery"
            :placeholder="searchPlaceholder"
            class="group w-full sm:w-56 min-w-0"
            custom-input-class="ltr:!pr-8 rtl:!pl-8 !rounded-lg"
            size="sm"
            type="search"
          >
            <template #suffix>
              <Icon
                icon="i-lucide-search"
                class="absolute top-1/2 -translate-y-1/2 text-n-slate-11 group-focus-within:text-n-brand size-3.5 ltr:right-2.5 rtl:left-2.5"
              />
            </template>
          </Input>
          <slot name="count" />
          <div
            v-if="$slots.count && $slots.actions"
            class="hidden sm:block w-px h-3 rounded-lg bg-n-weak flex-shrink-0"
          />
          <slot name="actions" />
        </template>
      </DsPageHeader>
    </div>

    <div
      v-if="
        description ||
        $slots.description ||
        (helpURL && linkText) ||
        $slots.tabs
      "
      class="flex flex-col gap-3 pt-4 w-full min-w-0 text-n-slate-11"
    >
      <div
        v-if="description || $slots.description || (helpURL && linkText)"
        class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1.5 w-full min-w-0"
      >
        <p
          v-if="description || $slots.description"
          class="mb-0 line-clamp-5 sm:line-clamp-none text-body-main"
        >
          <slot name="description">{{ description }}</slot>
        </p>
        <CustomBrandPolicyWrapper :show-on-custom-branded-instance="false">
          <a
            v-if="helpURL && linkText"
            :href="helpURL"
            target="_blank"
            rel="noopener noreferrer"
            class="items-center hidden gap-1 text-sm font-medium sm:inline-flex w-fit shrink-0 text-n-blue-11 hover:underline"
          >
            {{ linkText }}
            <Icon
              icon="i-lucide-chevron-right"
              class="flex-shrink-0 text-n-brand size-4"
            />
          </a>
        </CustomBrandPolicyWrapper>
      </div>

      <div v-if="$slots.tabs" class="flex items-center gap-3 overflow-x-auto">
        <slot name="tabs" />
      </div>
    </div>
  </div>
</template>
