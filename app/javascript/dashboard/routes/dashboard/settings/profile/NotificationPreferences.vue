<script>
import { mapGetters } from 'vuex';
import { useAlert } from 'dashboard/composables';
import TableHeaderCell from 'dashboard/components/widgets/TableHeaderCell.vue';
import CheckBox from 'v3/components/Form/CheckBox.vue';
import NotificationSubscriptions from 'dashboard/api/notificationSubscription';
import {
  getCurrentPushSubscription,
  getPushSupportState,
  hasPushPermissions,
  isIOSBrowserRequiringInstall,
  requestPushPermissions,
  unregisterSubscription,
} from 'dashboard/helper/pushHelper.js';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import ToggleSwitch from 'dashboard/components-next/switch/Switch.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import { NOTIFICATION_CHANNELS, NOTIFICATION_TYPES } from './constants';
import AudioNotifications from './AudioNotifications.vue';

export default {
  components: {
    TableHeaderCell,
    ToggleSwitch,
    CheckBox,
    AudioNotifications,
    NextButton,
  },
  data() {
    return {
      selectedEmailFlags: [],
      selectedInboxFlags: [],
      selectedPushFlags: [],
      selectedTelegramFlags: [],
      telegramPendingFlag: '',
      enableAudioAlerts: false,
      hasEnabledPushPermissions: false,
      pushSupportState: 'ready',
      isUpdatingPush: false,
      isSendingTestPush: false,
      notificationTypes: NOTIFICATION_TYPES,
      notificationChannels: NOTIFICATION_CHANNELS,
    };
  },
  computed: {
    ...mapGetters({
      accountId: 'getCurrentAccountId',
      emailFlags: 'userNotificationSettings/getSelectedEmailFlags',
      inboxFlags: 'userNotificationSettings/getSelectedInboxFlags',
      pushFlags: 'userNotificationSettings/getSelectedPushFlags',
      telegramFlags: 'userNotificationSettings/getSelectedTelegramFlags',
      telegramConnection: 'userNotificationSettings/getTelegramConnection',
      isFeatureEnabledonAccount: 'accounts/isFeatureEnabledonAccount',
    }),
    hasPushAPISupport() {
      return this.pushSupportState !== 'unsupported';
    },
    showIOSInstallHint() {
      return (
        this.pushSupportState === 'ios_install_required' ||
        isIOSBrowserRequiringInstall()
      );
    },
    isPushToggleDisabled() {
      return (
        this.isUpdatingPush ||
        this.pushSupportState === 'unsupported' ||
        this.pushSupportState === 'ios_install_required'
      );
    },
    phonePushStatusText() {
      if (this.hasEnabledPushPermissions) {
        return this.$t(
          'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_ENABLED'
        );
      }
      if (this.pushSupportState === 'ios_install_required') {
        return this.$t(
          'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_IOS_REQUIRED'
        );
      }
      if (this.pushSupportState === 'denied') {
        return this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DENIED');
      }
      if (this.pushSupportState === 'unsupported') {
        return this.$t(
          'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_UNSUPPORTED'
        );
      }
      return this.$t(
        'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DESCRIPTION'
      );
    },
    isSLAEnabled() {
      return this.isFeatureEnabledonAccount(this.accountId, FEATURE_FLAGS.SLA);
    },
    isTelegramConnected() {
      return !!this.telegramConnection?.connected;
    },
    isTelegramPending() {
      return !!this.telegramPendingFlag;
    },
    telegramBotLink() {
      const username = this.telegramConnection?.bot_username;
      if (!username) return '';

      return `https://t.me/${username}`;
    },
    telegramDisplayName() {
      if (this.telegramConnection?.username) {
        return `@${this.telegramConnection.username}`;
      }

      return [
        this.telegramConnection?.first_name,
        this.telegramConnection?.last_name,
      ]
        .filter(Boolean)
        .join(' ');
    },
    filteredNotificationTypes() {
      return this.notificationTypes.filter(notification =>
        this.isSLAEnabled
          ? true
          : ![
              'sla_missed_first_response',
              'sla_missed_next_response',
              'sla_missed_resolution',
            ].includes(notification.value)
      );
    },
  },
  watch: {
    emailFlags(value) {
      this.selectedEmailFlags = value || [];
    },
    inboxFlags(value) {
      this.selectedInboxFlags = value || [];
    },
    pushFlags(value) {
      this.selectedPushFlags = value || [];
    },
    telegramFlags(value) {
      this.selectedTelegramFlags = value || [];
    },
    isTelegramConnected(value) {
      if (value && this.telegramPendingFlag) {
        this.selectedTelegramFlags = this.toggleInput(
          this.selectedTelegramFlags,
          this.telegramPendingFlag
        );
        this.telegramPendingFlag = '';
        this.updateNotificationSettings();
      }
    },
  },
  mounted() {
    this.refreshPushState();
    this.$store.dispatch('userNotificationSettings/get');
  },
  methods: {
    checkFlagStatus(type, flagType) {
      const selectedFlagsByType = {
        email: this.selectedEmailFlags,
        inbox: this.selectedInboxFlags,
        push: this.selectedPushFlags,
        telegram: this.selectedTelegramFlags,
      };
      const selectedFlags = selectedFlagsByType[type] || [];
      return selectedFlags.includes(`${type}_${flagType}`);
    },
    async refreshPushState() {
      this.pushSupportState = getPushSupportState();
      if (this.pushSupportState === 'ready' && hasPushPermissions()) {
        await this.getPushSubscription();
      } else {
        this.hasEnabledPushPermissions = false;
      }
    },
    onRegistrationSuccess() {
      this.hasEnabledPushPermissions = true;
      this.pushSupportState = getPushSupportState();
      this.isUpdatingPush = false;
      useAlert(
        this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_ENABLE_SUCCESS')
      );
    },
    onRegistrationDenied() {
      this.hasEnabledPushPermissions = false;
      this.pushSupportState = getPushSupportState();
      this.isUpdatingPush = false;
      useAlert(
        this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DENIED_ALERT')
      );
    },
    onRegistrationError() {
      this.hasEnabledPushPermissions = false;
      this.pushSupportState = getPushSupportState();
      this.isUpdatingPush = false;
      useAlert(
        this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_ERROR_ALERT')
      );
    },
    async onRequestPermissions(value) {
      if (this.isUpdatingPush) return;

      if (value) {
        this.pushSupportState = getPushSupportState();
        if (this.pushSupportState === 'ios_install_required') {
          this.hasEnabledPushPermissions = false;
          useAlert(
            this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_IOS_HINT')
          );
          return;
        }
        if (this.pushSupportState === 'denied') {
          this.hasEnabledPushPermissions = false;
          useAlert(
            this.$t(
              'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DENIED_ALERT'
            )
          );
          return;
        }
        if (this.pushSupportState === 'unsupported') {
          this.hasEnabledPushPermissions = false;
          useAlert(
            this.$t(
              'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_UNSUPPORTED'
            )
          );
          return;
        }

        this.isUpdatingPush = true;
        await requestPushPermissions({
          onSuccess: this.onRegistrationSuccess,
          onDenied: this.onRegistrationDenied,
          onError: this.onRegistrationError,
        });
      } else {
        await this.disablePushPermissions();
      }
    },
    async disablePushPermissions() {
      this.isUpdatingPush = true;
      try {
        await unregisterSubscription();
        this.hasEnabledPushPermissions = false;
        this.pushSupportState = getPushSupportState();
        useAlert(
          this.$t(
            'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DISABLE_SUCCESS'
          )
        );
      } catch (error) {
        await this.refreshPushState();
        useAlert(
          this.$t(
            'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DISABLE_ERROR'
          )
        );
      } finally {
        this.isUpdatingPush = false;
      }
    },
    async getPushSubscription() {
      const subscription = await getCurrentPushSubscription();
      this.hasEnabledPushPermissions = Boolean(subscription);
    },
    async sendTestPushNotification() {
      if (this.isSendingTestPush || !this.hasEnabledPushPermissions) return;

      this.isSendingTestPush = true;
      try {
        const subscription = await getCurrentPushSubscription();
        if (!subscription?.endpoint) {
          this.hasEnabledPushPermissions = false;
          useAlert(
            this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_ERROR')
          );
          return;
        }
        const response = await NotificationSubscriptions.sendTestPush(
          subscription.endpoint
        );
        if (response?.data?.sent !== true) {
          useAlert(
            this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_ERROR')
          );
          return;
        }
        useAlert(
          this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_SENT')
        );
      } catch (error) {
        useAlert(
          this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_ERROR')
        );
      } finally {
        this.isSendingTestPush = false;
      }
    },
    async updateNotificationSettings() {
      try {
        await this.$store.dispatch('userNotificationSettings/update', {
          selectedEmailFlags: this.selectedEmailFlags,
          selectedInboxFlags: this.selectedInboxFlags,
          selectedPushFlags: this.selectedPushFlags,
          selectedTelegramFlags: this.selectedTelegramFlags,
        });
        useAlert(this.$t('PROFILE_SETTINGS.FORM.API.UPDATE_SUCCESS'));
      } catch (error) {
        useAlert(this.$t('PROFILE_SETTINGS.FORM.API.UPDATE_ERROR'));
      }
    },
    handleInput(type, id) {
      if (type === 'email') {
        this.handleEmailInput(id);
      } else if (type === 'inbox') {
        this.handleInboxInput(id);
      } else if (type === 'telegram') {
        this.handleTelegramInput(id);
      } else {
        this.handlePushInput(id);
      }
    },
    handleInboxInput(id) {
      this.selectedInboxFlags = this.toggleInput(this.selectedInboxFlags, id);
      this.updateNotificationSettings();
    },
    handleEmailInput(id) {
      this.selectedEmailFlags = this.toggleInput(this.selectedEmailFlags, id);
      this.updateNotificationSettings();
    },
    handlePushInput(id) {
      this.selectedPushFlags = this.toggleInput(this.selectedPushFlags, id);
      this.updateNotificationSettings();
    },
    async handleTelegramInput(id) {
      if (!this.isTelegramConnected) {
        this.telegramPendingFlag = id;
        useAlert(
          this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_TOKEN_HELP')
        );
        return;
      }

      this.selectedTelegramFlags = this.toggleInput(
        this.selectedTelegramFlags,
        id
      );
      this.updateNotificationSettings();
    },
    async refreshTelegramConnection() {
      await this.$store.dispatch('userNotificationSettings/get');
      if (this.isTelegramConnected) {
        useAlert(
          this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_CONNECTED')
        );
      }
    },
    async disconnectTelegram() {
      try {
        await this.$store.dispatch(
          'userNotificationSettings/disconnectTelegram'
        );
        this.selectedTelegramFlags = [];
        this.telegramPendingFlag = '';
        useAlert(
          this.$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_DISCONNECTED')
        );
      } catch (error) {
        useAlert(this.$t('PROFILE_SETTINGS.FORM.API.UPDATE_ERROR'));
      }
    },
    toggleInput(selected, current) {
      if (selected.includes(current)) {
        const newSelectedFlags = selected.filter(flag => flag !== current);
        return newSelectedFlags;
      }
      return [...selected, current];
    },
  },
};
</script>

<template>
  <div id="profile-settings-notifications" class="flex flex-col gap-6">
    <AudioNotifications />

    <!-- Layout for desktop devices -->
    <div class="hidden sm:block">
      <div
        class="grid content-center h-12 grid-cols-12 gap-4 py-0 rounded-t-xl"
      >
        <TableHeaderCell
          :span="4"
          :label="$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TYPE_TITLE')"
        >
          <span class="text-heading-3 normal-case text-n-slate-12">
            {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TYPE_TITLE') }}
          </span>
        </TableHeaderCell>
        <TableHeaderCell
          v-for="channel in notificationChannels"
          :key="channel.key"
          :span="2"
          :label="$t(channel.label)"
        >
          <div class="flex items-center justify-center gap-1">
            <span
              class="text-heading-3 normal-case text-n-slate-12 whitespace-nowrap"
            >
              {{ $t(channel.label) }}
            </span>
          </div>
        </TableHeaderCell>
      </div>
      <div
        v-for="(notification, index) in filteredNotificationTypes"
        :key="index"
      >
        <div
          class="grid items-center content-center h-12 grid-cols-12 gap-4 py-0 rounded-t-xl"
        >
          <div
            class="flex flex-row items-start gap-2 col-span-4 px-0 py-2 text-sm tracking-[0.5] rtl:text-right"
          >
            <span class="text-body-main text-n-slate-12">
              {{ $t(notification.label) }}
            </span>
          </div>
          <div
            v-for="channel in notificationChannels"
            :key="channel.key"
            class="col-span-2 flex justify-center items-start gap-2 px-0 text-sm tracking-[0.5] text-left rtl:text-right"
          >
            <CheckBox
              :value="`${channel.key}_${notification.value}`"
              :is-checked="checkFlagStatus(channel.key, notification.value)"
              @update="id => handleInput(channel.key, id)"
            />
          </div>
        </div>
      </div>
    </div>
    <!--  Layout for mobile devices -->
    <div class="flex flex-col gap-6 sm:hidden">
      <span class="text-heading-3 text-n-slate-12">
        {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.INBOX') }}
      </span>
      <div class="flex flex-col gap-4">
        <div
          v-for="(notification, index) in filteredNotificationTypes"
          :key="`inbox-${index}`"
          class="flex flex-row items-start gap-2"
        >
          <CheckBox
            :id="`inbox_${notification.value}`"
            :value="`inbox_${notification.value}`"
            :is-checked="checkFlagStatus('inbox', notification.value)"
            @update="handleInboxInput"
          />
          <span class="text-body-main text-n-slate-12">{{
            $t(notification.label)
          }}</span>
        </div>
      </div>

      <span class="text-heading-3 text-n-slate-12">
        {{ $t('PROFILE_SETTINGS.FORM.EMAIL_NOTIFICATIONS_SECTION.TITLE') }}
      </span>
      <div class="flex flex-col gap-4">
        <div
          v-for="(notification, index) in filteredNotificationTypes"
          :key="index"
          class="flex flex-row items-start gap-2"
        >
          <CheckBox
            :id="`email_${notification.value}`"
            :value="`email_${notification.value}`"
            :is-checked="checkFlagStatus('email', notification.value)"
            @update="handleEmailInput"
          />
          <span class="text-body-main text-n-slate-12">{{
            $t(notification.label)
          }}</span>
        </div>
      </div>

      <div class="flex items-center justify-start gap-2">
        <span class="text-heading-3 text-n-slate-12">
          {{ $t('PROFILE_SETTINGS.FORM.PUSH_NOTIFICATIONS_SECTION.TITLE') }}
        </span>
      </div>

      <div class="flex flex-col gap-4">
        <div
          v-for="(notification, index) in filteredNotificationTypes"
          :key="index"
          class="flex flex-row items-start gap-2"
        >
          <CheckBox
            :id="`push_${notification.value}`"
            :value="`push_${notification.value}`"
            :is-checked="checkFlagStatus('push', notification.value)"
            @update="handlePushInput"
          />
          <span class="text-body-main text-n-slate-12">{{
            $t(notification.label)
          }}</span>
        </div>
      </div>

      <span class="text-heading-3 text-n-slate-12">
        {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM') }}
      </span>
      <div class="flex flex-col gap-4">
        <div
          v-for="(notification, index) in filteredNotificationTypes"
          :key="`telegram-${index}`"
          class="flex flex-row items-start gap-2"
        >
          <CheckBox
            :id="`telegram_${notification.value}`"
            :value="`telegram_${notification.value}`"
            :is-checked="checkFlagStatus('telegram', notification.value)"
            @update="handleTelegramInput"
          />
          <span class="text-body-main text-n-slate-12">{{
            $t(notification.label)
          }}</span>
        </div>
      </div>
    </div>

    <div
      class="flex flex-col gap-3 rounded-xl p-4 outline outline-1 -outline-offset-1 outline-n-weak"
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-col gap-1">
          <span class="text-heading-3 text-n-slate-12">
            {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_SETUP_TITLE') }}
          </span>
          <span class="text-body-main text-n-slate-11">
            <template v-if="isTelegramConnected">
              {{
                $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_CONNECTED_AS')
              }}
              {{ telegramDisplayName }}
            </template>
            <template v-else-if="isTelegramPending">
              {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_PENDING') }}
            </template>
            <template v-else>
              {{
                $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_NOT_CONNECTED')
              }}
            </template>
          </span>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <a
            v-if="!isTelegramConnected && telegramBotLink"
            :href="telegramBotLink"
            target="_blank"
            rel="noopener noreferrer"
            class="text-sm font-medium text-n-brand underline-offset-2 hover:underline"
          >
            {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_OPEN_BOT') }}
          </a>
          <NextButton
            v-if="!isTelegramConnected"
            type="button"
            variant="outline"
            color="slate"
            size="sm"
            :label="
              $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_CHECK_STATUS')
            "
            @click="refreshTelegramConnection"
          />
          <NextButton
            v-if="isTelegramConnected"
            type="button"
            variant="outline"
            color="ruby"
            size="sm"
            :label="
              $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_DISCONNECT')
            "
            @click="disconnectTelegram"
          />
        </div>
      </div>

      <div v-if="!isTelegramConnected" class="flex flex-col gap-2">
        <span class="text-xs leading-4 text-n-slate-11">
          {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TELEGRAM_TOKEN_HELP') }}
        </span>
      </div>
    </div>

    <div
      class="flex w-full flex-col gap-3 rounded-xl p-4 outline outline-1 -outline-offset-1 outline-n-weak"
      data-testid="phone-push-card"
    >
      <div class="flex items-start justify-between gap-3">
        <div class="flex items-start gap-2.5 min-w-0">
          <fluent-icon
            icon="alert"
            class="mt-0.5 flex-shrink-0 text-n-slate-12"
            size="18"
          />
          <div class="flex flex-col gap-1 min-w-0">
            <span class="text-heading-3 text-n-slate-12">
              {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TITLE') }}
            </span>
            <span
              class="text-body-main text-n-slate-11"
              data-testid="phone-push-status"
            >
              {{ phonePushStatusText }}
            </span>
          </div>
        </div>
        <ToggleSwitch
          v-model="hasEnabledPushPermissions"
          :disabled="isPushToggleDisabled"
          :aria-label="
            $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TITLE')
          "
          data-testid="phone-push-toggle"
          @change="onRequestPermissions"
        />
      </div>

      <div
        v-if="showIOSInstallHint"
        class="rounded-lg bg-n-alpha-1 px-3 py-2.5 text-xs leading-5 text-n-slate-12"
        data-testid="phone-push-ios-hint"
      >
        {{ $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_IOS_HINT') }}
      </div>

      <div
        v-if="hasEnabledPushPermissions"
        class="flex flex-wrap items-center gap-2 pt-0.5"
      >
        <NextButton
          type="button"
          variant="outline"
          color="slate"
          size="sm"
          :is-loading="isSendingTestPush"
          :label="
            $t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_BUTTON')
          "
          data-testid="phone-push-test-button"
          @click="sendTestPushNotification"
        />
      </div>
    </div>
  </div>
</template>
