<script setup>
import { computed, useSlots, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { vOnClickOutside } from '@vueuse/components';

import Button from 'dashboard/components-next/button/Button.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import PersonDialogActions from 'dashboard/components-next/Contacts/PersonDialogActions.vue';

const props = defineProps({
  selectedContact: {
    type: Object,
    default: () => ({}),
  },
  isUpdating: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['goToContactsList', 'toggleBlock']);

const { t } = useI18n();
const slots = useSlots();
const route = useRoute();

const isContactSidebarOpen = ref(false);
const activeMobilePane = ref('profile');

const contactId = computed(() => route.params.contactId);
const hasChatPane = computed(() => Boolean(slots.chat));

const selectedContactName = computed(
  () =>
    props.selectedContact?.name ||
    t('CONTACTS_LAYOUT.HEADER.BREADCRUMB.CONTACTS')
);

const isContactBlocked = computed(() => props.selectedContact?.blocked);

const effectiveContactPhone = computed(() => {
  if (props.selectedContact?.phoneNumber) {
    return props.selectedContact.phoneNumber;
  }
  if (props.selectedContact?.phone_number) {
    return props.selectedContact.phone_number;
  }
  const list =
    props.selectedContact?.phoneNumbers ||
    props.selectedContact?.phone_numbers ||
    [];
  return list[0]?.phoneNumber || list[0]?.phone_number || '';
});

const handleBackToContacts = () => {
  emit('goToContactsList');
};

const toggleBlock = () => {
  emit('toggleBlock', isContactBlocked.value);
};

const handleConversationSidebarToggle = () => {
  isContactSidebarOpen.value = !isContactSidebarOpen.value;
};

const closeMobileSidebar = () => {
  if (!isContactSidebarOpen.value) return;
  isContactSidebarOpen.value = false;
};
</script>

<template>
  <section class="flex w-full h-full min-w-0 overflow-hidden bg-n-surface-1">
    <div class="flex flex-col flex-1 min-w-0 h-full overflow-hidden">
      <DsPageHeader :title="selectedContactName" :sticky="false">
        <template #back>
          <Button
            size="sm"
            variant="faded"
            color="slate"
            icon="i-lucide-chevron-left"
            data-testid="contact-detail-back"
            :label="t('CONTACTS_LAYOUT.HEADER.BREADCRUMB.CONTACTS')"
            @click="handleBackToContacts"
          />
        </template>

        <template #actions>
          <div
            v-if="hasChatPane"
            class="flex items-center rounded-lg border border-n-weak bg-n-alpha-1 p-0.5 lg:hidden"
            role="tablist"
          >
            <button
              type="button"
              role="tab"
              data-testid="contact-mobile-tab-profile"
              :aria-selected="activeMobilePane === 'profile'"
              class="rounded-md px-2.5 py-1 text-xs font-medium transition-colors"
              :class="
                activeMobilePane === 'profile'
                  ? 'bg-n-solid-2 text-n-slate-12 shadow-sm'
                  : 'text-n-slate-11 hover:text-n-slate-12'
              "
              @click="activeMobilePane = 'profile'"
            >
              {{ t('CONTACTS_LAYOUT.DETAIL.PROFILE_TAB') }}
            </button>
            <button
              type="button"
              role="tab"
              data-testid="contact-mobile-tab-chat"
              :aria-selected="activeMobilePane === 'chat'"
              class="rounded-md px-2.5 py-1 text-xs font-medium transition-colors"
              :class="
                activeMobilePane === 'chat'
                  ? 'bg-n-solid-2 text-n-slate-12 shadow-sm'
                  : 'text-n-slate-11 hover:text-n-slate-12'
              "
              @click="activeMobilePane = 'chat'"
            >
              {{ t('CONTACTS_LAYOUT.DETAIL.CHAT_TAB') }}
            </button>
          </div>
          <Button
            :label="
              !isContactBlocked
                ? $t('CONTACTS_LAYOUT.HEADER.BLOCK_CONTACT')
                : $t('CONTACTS_LAYOUT.HEADER.UNBLOCK_CONTACT')
            "
            size="sm"
            slate
            :is-loading="isUpdating"
            :disabled="isUpdating"
            @click="toggleBlock"
          />
          <PersonDialogActions
            v-if="!hasChatPane"
            :contact-id="contactId"
            :phone="effectiveContactPhone"
          />
          <Button
            v-if="slots.sidebar && !hasChatPane"
            class="lg:hidden"
            variant="faded"
            color="slate"
            size="sm"
            :icon="
              isContactSidebarOpen
                ? 'i-lucide-panel-right-close'
                : 'i-lucide-panel-right-open'
            "
            data-contact-sidebar-toggle
            @click="handleConversationSidebarToggle"
          />
        </template>
      </DsPageHeader>

      <div
        v-if="hasChatPane"
        data-testid="contact-two-column-layout"
        class="flex flex-1 min-h-0 min-w-0 overflow-hidden"
      >
        <aside
          data-testid="contact-dossier-column"
          class="min-h-0 overflow-y-auto px-5 py-5 bg-n-surface-1 onelink-scrollbar lg:block lg:w-[34%] lg:min-w-[340px] lg:max-w-[440px] lg:shrink-0 lg:ltr:border-r lg:rtl:border-l border-n-weak"
          :class="activeMobilePane === 'profile' ? 'block w-full' : 'hidden'"
        >
          <slot name="default" />
        </aside>

        <main
          data-testid="contact-chat-column"
          class="relative min-h-0 min-w-0 flex-1 overflow-hidden bg-n-surface-1 lg:flex"
          :class="activeMobilePane === 'chat' ? 'flex w-full' : 'hidden'"
        >
          <slot name="chat" />
        </main>
      </div>

      <main v-else class="flex-1 min-w-0 overflow-y-auto px-6 py-6">
        <div class="w-full min-w-0">
          <slot name="default" />
        </div>
      </main>
    </div>

    <!-- Legacy desktop sidebar when no #chat slot is provided -->
    <aside
      v-if="slots.sidebar && !hasChatPane"
      class="hidden lg:block shrink-0 overflow-y-auto w-[24rem] xl:w-[26rem] py-6 ltr:border-l rtl:border-r border-n-weak bg-n-solid-2"
    >
      <slot name="sidebar" />
    </aside>

    <!-- Legacy mobile sidebar drawer -->
    <Transition
      enter-active-class="transition-opacity duration-200 ease-out"
      leave-active-class="transition-opacity duration-150 ease-in"
      enter-from-class="opacity-0"
      leave-to-class="opacity-0"
    >
      <div
        v-if="slots.sidebar && !hasChatPane && isContactSidebarOpen"
        class="lg:hidden fixed inset-0 z-50 flex justify-end bg-n-alpha-black1 backdrop-blur-[2px]"
      >
        <div
          id="contact-sidebar-content"
          v-on-click-outside="closeMobileSidebar"
          class="flex h-full w-[88%] max-w-md flex-col bg-n-solid-2 ltr:border-l rtl:border-r border-n-weak overflow-y-auto py-4 shadow-lg"
        >
          <div class="flex justify-end px-4 pb-2">
            <Button
              ghost
              slate
              sm
              icon="i-lucide-x"
              @click="closeMobileSidebar"
            />
          </div>
          <slot name="sidebar" />
        </div>
      </div>
    </Transition>
  </section>
</template>
