<script>
import { mapGetters } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useFontSize } from 'dashboard/composables/useFontSize';
import { useBranding } from 'shared/composables/useBranding';
import { clearCookiesOnLogout } from 'dashboard/store/utils/api.js';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import { parseAPIErrorResponse } from 'dashboard/store/utils/api';
import { parseBoolean } from '@chatwoot/utils';
import UserProfilePicture from './UserProfilePicture.vue';
import UserBasicDetails from './UserBasicDetails.vue';
import MessageSignature from './MessageSignature.vue';
import ReplySignature from './ReplySignature.vue';
import FontSize from './FontSize.vue';
import UserLanguageSelect from './UserLanguageSelect.vue';
import HotKeyCard from './HotKeyCard.vue';
import ChangePassword from './ChangePassword.vue';
import NotificationPreferences from './NotificationPreferences.vue';
import TelegramSoftphoneCard from './TelegramSoftphoneCard.vue';
import SectionLayout from '../account/components/SectionLayout.vue';
import BaseSettingsHeader from '../components/BaseSettingsHeader.vue';
import AccessToken from './AccessToken.vue';
import McpConfiguration from './McpConfiguration.vue';
import MfaSettingsCard from './MfaSettingsCard.vue';
import Policy from 'dashboard/components/policy.vue';
import { CONVERSATION_ACCESS_PERMISSIONS } from 'dashboard/constants/permissions.js';

export default {
  components: {
    MessageSignature,
    ReplySignature,
    SectionLayout,
    FontSize,
    UserLanguageSelect,
    UserProfilePicture,
    Policy,
    UserBasicDetails,
    HotKeyCard,
    ChangePassword,
    NotificationPreferences,
    TelegramSoftphoneCard,
    AccessToken,
    McpConfiguration,
    MfaSettingsCard,
    BaseSettingsHeader,
  },
  setup() {
    const { isEditorHotKeyEnabled, updateUISettings } = useUISettings();
    const { currentFontSize, updateFontSize } = useFontSize();
    const { replaceInstallationName } = useBranding();

    return {
      currentFontSize,
      updateFontSize,
      isEditorHotKeyEnabled,
      updateUISettings,
      replaceInstallationName,
    };
  },
  data() {
    return {
      avatarFile: '',
      avatarUrl: '',
      name: '',
      displayName: '',
      email: '',
      messageSignature: '',
      replySignature: '',
      hotKeys: [
        {
          key: 'enter',
          title: this.$t(
            'PROFILE_SETTINGS.FORM.SEND_MESSAGE.CARD.ENTER_KEY.HEADING'
          ),
          description: this.$t(
            'PROFILE_SETTINGS.FORM.SEND_MESSAGE.CARD.ENTER_KEY.CONTENT'
          ),
          lightImage: '/assets/images/dashboard/profile/hot-key-enter.svg',
          darkImage: '/assets/images/dashboard/profile/hot-key-enter-dark.svg',
        },
        {
          key: 'cmd_enter',
          title: this.$t(
            'PROFILE_SETTINGS.FORM.SEND_MESSAGE.CARD.CMD_ENTER_KEY.HEADING'
          ),
          description: this.$t(
            'PROFILE_SETTINGS.FORM.SEND_MESSAGE.CARD.CMD_ENTER_KEY.CONTENT'
          ),
          lightImage: '/assets/images/dashboard/profile/hot-key-ctrl-enter.svg',
          darkImage:
            '/assets/images/dashboard/profile/hot-key-ctrl-enter-dark.svg',
        },
      ],
      notificationPermissions: CONVERSATION_ACCESS_PERMISSIONS,
    };
  },
  computed: {
    ...mapGetters({
      currentUser: 'getCurrentUser',
      currentUserId: 'getCurrentUserID',
      globalConfig: 'globalConfig/get',
      isFeatureEnabledonAccount: 'accounts/isFeatureEnabledonAccount',
    }),
    isMfaEnabled() {
      return parseBoolean(window.chatwootConfig?.isMfaEnabled);
    },
    profileAccountId() {
      return Number(this.$route.params.accountId);
    },
    isTelegramCallsBotEnabled() {
      return (
        this.isFeatureEnabledonAccount?.(
          this.profileAccountId,
          'telegram_calls_bot'
        ) === true
      );
    },
    isCaptainMcpServersEnabled() {
      return (
        this.isFeatureEnabledonAccount?.(
          this.profileAccountId,
          'captain_mcp_servers'
        ) === true
      );
    },
  },
  watch: {
    '$route.params.accountId'() {
      this.initializeReplySignature();
    },
  },
  mounted() {
    if (this.currentUserId) {
      this.initializeUser();
    }
  },
  methods: {
    initializeUser() {
      this.name = this.currentUser.name;
      this.email = this.currentUser.email;
      this.avatarUrl = this.currentUser.avatar_url;
      this.displayName = this.currentUser.display_name;
      this.messageSignature = this.currentUser.message_signature;
      this.initializeReplySignature();
    },
    initializeReplySignature() {
      const membership = this.currentUser.accounts?.find(
        account => account.id === this.profileAccountId
      );
      this.replySignature = membership?.reply_signature || '';
    },
    async dispatchUpdate(payload, successMessage, errorMessage) {
      let alertMessage = '';
      try {
        await this.$store.dispatch('updateProfile', payload);
        alertMessage = successMessage;

        return true; // return the value so that the status can be known
      } catch (error) {
        alertMessage = parseAPIErrorResponse(error) || errorMessage;

        return false; // return the value so that the status can be known
      } finally {
        useAlert(alertMessage);
      }
    },
    async updateProfile(userAttributes) {
      const { name, email, displayName } = userAttributes;
      const hasEmailChanged = this.currentUser.email !== email;
      this.name = name || this.name;
      this.email = email || this.email;
      this.displayName = displayName || this.displayName;

      const updatePayload = {
        name: this.name,
        email: this.email,
        displayName: this.displayName,
        avatar: this.avatarFile,
      };

      const success = await this.dispatchUpdate(
        updatePayload,
        hasEmailChanged
          ? this.$t('PROFILE_SETTINGS.AFTER_EMAIL_CHANGED')
          : this.$t('PROFILE_SETTINGS.UPDATE_SUCCESS'),
        this.$t('RESET_PASSWORD.API.ERROR_MESSAGE')
      );

      if (hasEmailChanged && success) clearCookiesOnLogout();
    },
    async updateSignature(signature) {
      const payload = { message_signature: signature };
      let successMessage = this.$t(
        'PROFILE_SETTINGS.FORM.MESSAGE_SIGNATURE_SECTION.API_SUCCESS'
      );
      let errorMessage = this.$t(
        'PROFILE_SETTINGS.FORM.MESSAGE_SIGNATURE_SECTION.API_ERROR'
      );

      await this.dispatchUpdate(payload, successMessage, errorMessage);
    },
    async updateReplySignature(signature) {
      await this.dispatchUpdate(
        {
          account_id: this.profileAccountId,
          reply_signature: signature,
        },
        this.$t('PROFILE_SETTINGS.FORM.REPLY_SIGNATURE.API_SUCCESS'),
        this.$t('PROFILE_SETTINGS.FORM.REPLY_SIGNATURE.API_ERROR')
      );
    },
    updateProfilePicture({ file, url }) {
      this.avatarFile = file;
      this.avatarUrl = url;
    },
    async deleteProfilePicture() {
      try {
        await this.$store.dispatch('deleteAvatar');
        this.avatarUrl = '';
        this.avatarFile = '';
        useAlert(this.$t('PROFILE_SETTINGS.AVATAR_DELETE_SUCCESS'));
      } catch (error) {
        useAlert(this.$t('PROFILE_SETTINGS.AVATAR_DELETE_FAILED'));
      }
    },
    toggleHotKey(key) {
      this.hotKeys = this.hotKeys.map(hotKey =>
        hotKey.key === key ? { ...hotKey, active: !hotKey.active } : hotKey
      );
      this.updateUISettings({ editor_message_key: key });
      useAlert(this.$t('PROFILE_SETTINGS.FORM.SEND_MESSAGE.UPDATE_SUCCESS'));
    },
    async onCopyToken(value) {
      await copyTextToClipboard(value);
      useAlert(this.$t('COMPONENTS.CODE.COPY_SUCCESSFUL'));
    },
    async resetAccessToken() {
      const success = await this.$store.dispatch('resetAccessToken');
      if (success) {
        useAlert(this.$t('PROFILE_SETTINGS.FORM.ACCESS_TOKEN.RESET_SUCCESS'));
      } else {
        useAlert(this.$t('PROFILE_SETTINGS.FORM.ACCESS_TOKEN.RESET_ERROR'));
      }
    },
  },
};
</script>

<template>
  <div class="flex flex-col w-full min-w-0">
    <BaseSettingsHeader :title="$t('PROFILE_SETTINGS.TITLE')" description="" />
    <div
      data-test="profile-settings-grid"
      class="grid grid-cols-1 lg:grid-cols-2 gap-6 items-start min-w-0 mt-2"
    >
      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout title="" description="" class="!pt-0 !pb-0">
          <div class="flex flex-col gap-6">
            <UserProfilePicture
              :src="avatarUrl"
              :name="name"
              @change="updateProfilePicture"
              @delete="deleteProfilePicture"
            />
            <UserBasicDetails
              :name="name"
              :display-name="displayName"
              :email="email"
              :email-enabled="!globalConfig.disableUserProfileUpdate"
              @update-user="updateProfile"
            />
          </div>
        </SectionLayout>
      </div>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.TITLE')"
          :description="
            replaceInstallationName(
              $t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.NOTE')
            )
          "
          class="!pt-0 !pb-0"
        >
          <div class="flex flex-col gap-6 items-start">
            <FontSize
              :value="currentFontSize"
              :label="
                $t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.FONT_SIZE.TITLE')
              "
              :description="
                $t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.FONT_SIZE.NOTE')
              "
              @change="updateFontSize"
            />
            <UserLanguageSelect
              :label="
                $t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.LANGUAGE.TITLE')
              "
              :description="
                $t('PROFILE_SETTINGS.FORM.INTERFACE_SECTION.LANGUAGE.NOTE')
              "
            />
          </div>
        </SectionLayout>
      </div>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.MESSAGE_SIGNATURE_SECTION.TITLE')"
          :description="
            $t('PROFILE_SETTINGS.FORM.MESSAGE_SIGNATURE_SECTION.NOTE')
          "
          class="!pt-0 !pb-0"
        >
          <MessageSignature
            :message-signature="messageSignature"
            @update-signature="updateSignature"
          />
        </SectionLayout>
      </div>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.REPLY_SIGNATURE.TITLE')"
          :description="$t('PROFILE_SETTINGS.FORM.REPLY_SIGNATURE.NOTE')"
          class="!pt-0 !pb-0"
        >
          <ReplySignature
            :model-value="replySignature"
            @save="updateReplySignature"
          />
        </SectionLayout>
      </div>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.SEND_MESSAGE.TITLE')"
          :description="$t('PROFILE_SETTINGS.FORM.SEND_MESSAGE.NOTE')"
          class="!pt-0 !pb-0"
        >
          <div
            class="flex flex-col justify-between w-full gap-5 sm:gap-4 sm:flex-row"
          >
            <button
              v-for="hotKey in hotKeys"
              :key="hotKey.key"
              class="px-0 reset-base w-full sm:flex-1 rounded-xl outline-1 outline"
              :class="
                isEditorHotKeyEnabled(hotKey.key)
                  ? 'outline-n-brand/30'
                  : 'outline-n-weak'
              "
            >
              <HotKeyCard
                :key="hotKey.title"
                :title="hotKey.title"
                :description="hotKey.description"
                :light-image="hotKey.lightImage"
                :dark-image="hotKey.darkImage"
                :active="isEditorHotKeyEnabled(hotKey.key)"
                @click="toggleHotKey(hotKey.key)"
              />
            </button>
          </div>
        </SectionLayout>
      </div>

      <div
        v-if="!globalConfig.disableUserProfileUpdate"
        class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0"
      >
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.PASSWORD_SECTION.TITLE')"
          description=""
          class="!pt-0 !pb-0"
        >
          <ChangePassword />
        </SectionLayout>
      </div>

      <div
        v-if="isMfaEnabled"
        class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0"
      >
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.SECURITY_SECTION.TITLE')"
          :description="$t('PROFILE_SETTINGS.FORM.SECURITY_SECTION.NOTE')"
          class="!pt-0 !pb-0"
        >
          <MfaSettingsCard />
        </SectionLayout>
      </div>

      <div
        v-if="isTelegramCallsBotEnabled"
        class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0"
      >
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.TELEGRAM_SOFTPHONE.TITLE')"
          :description="$t('PROFILE_SETTINGS.FORM.TELEGRAM_SOFTPHONE.NOTE')"
          class="!pt-0 !pb-0"
        >
          <TelegramSoftphoneCard :key="profileAccountId" />
        </SectionLayout>
      </div>

      <Policy
        :permissions="notificationPermissions"
        class="lg:col-span-2 min-w-0"
      >
        <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
          <SectionLayout
            :title="$t('PROFILE_SETTINGS.FORM.NOTIFICATIONS.TITLE')"
            description=""
            class="!pt-0 !pb-0"
          >
            <NotificationPreferences />
          </SectionLayout>
        </div>
      </Policy>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0">
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.ACCESS_TOKEN.TITLE')"
          :description="
            replaceInstallationName(
              $t('PROFILE_SETTINGS.FORM.ACCESS_TOKEN.NOTE')
            )
          "
          class="!pt-0 !pb-0"
        >
          <AccessToken
            :value="currentUser.access_token"
            @on-copy="onCopyToken"
            @on-reset="resetAccessToken"
          />
        </SectionLayout>
      </div>

      <div
        v-if="isCaptainMcpServersEnabled"
        class="rounded-xl border border-n-weak bg-n-solid-2 p-6 min-w-0"
      >
        <SectionLayout
          :title="$t('PROFILE_SETTINGS.FORM.MCP_CONFIGURATION.TITLE')"
          description=""
          class="!pt-0 !pb-0"
        >
          <McpConfiguration :access-token="currentUser.access_token" />
        </SectionLayout>
      </div>
    </div>
  </div>
</template>
