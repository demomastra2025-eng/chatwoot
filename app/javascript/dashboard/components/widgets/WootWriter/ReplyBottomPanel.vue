<script>
import { computed, ref } from 'vue';
import { useAlert } from 'dashboard/composables';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useKeyboardEvents } from 'dashboard/composables/useKeyboardEvents';
import FileUpload from 'vue-upload-component';
import * as ActiveStorage from 'activestorage';
import inboxMixin from 'shared/mixins/inboxMixin';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { getAllowedFileTypesByChannel } from '@chatwoot/utils';
import { ALLOWED_FILE_TYPES } from 'shared/constants/messages';
import { withBusinessCertificateFileTypes } from 'shared/helpers/FileHelper';
import VideoCallButton from '../VideoCallButton.vue';
import KaspiPayComposerButton from 'dashboard/routes/dashboard/conversation/kaspiPay/KaspiPayComposerButton.vue';
import { useWhatsappCallInitiation } from 'dashboard/composables/useWhatsappCallInitiation';

import {
  INBOX_TYPES,
  CHANNEL_ICON_NEUTRAL_CLASS,
  getInboxIconByType,
} from 'dashboard/helper/inbox';
import {
  COMMUNICATION_CHANNEL_ACTIONS,
  getCommunicationChannelLabel,
  getCommunicationReplyChannels,
  isCommunicationCallChannel,
  isCommunicationChannelReplyable,
  isCommunicationMessengerCallChannel,
  isCommunicationVoiceChannel,
} from 'dashboard/helper/communicationThreadHelper';
import { mapGetters } from 'vuex';
import NextButton from 'dashboard/components-next/button/Button.vue';
import VoiceCallButton from 'dashboard/components-next/Contacts/VoiceCallButton.vue';
import wootConstants from 'dashboard/constants/globals';

export default {
  name: 'ReplyBottomPanel',
  components: {
    NextButton,
    FileUpload,

    KaspiPayComposerButton,
    VideoCallButton,
    VoiceCallButton,
  },
  mixins: [inboxMixin],
  props: {
    isNote: {
      type: Boolean,
      default: false,
    },
    onSend: {
      type: Function,
      default: () => {},
    },
    sendButtonText: {
      type: String,
      default: '',
    },
    showCommunicationChannelSelector: {
      type: Boolean,
      default: false,
    },
    reserveReplyChannelSlot: {
      type: Boolean,
      default: false,
    },
    isCommunicationThread: {
      type: Boolean,
      default: false,
    },
    communicationChannels: {
      type: Array,
      default: () => [],
    },
    activeReplyChannel: {
      type: Object,
      default: null,
    },
    directReplyAction: {
      type: String,
      default: COMMUNICATION_CHANNEL_ACTIONS.MESSAGE,
    },
    recordingAudioDurationText: {
      type: String,
      default: '00:00',
    },
    // inbox prop is used in /mixins/inboxMixin,
    // remove this props when refactoring to composable if not needed
    // eslint-disable-next-line vue/no-unused-properties
    inbox: {
      type: Object,
      default: () => ({}),
    },
    showFileUpload: {
      type: Boolean,
      default: false,
    },
    showAudioRecorder: {
      type: Boolean,
      default: false,
    },
    onFileUpload: {
      type: Function,
      default: () => {},
    },
    toggleEmojiPicker: {
      type: Function,
      default: () => {},
    },
    toggleAudioRecorder: {
      type: Function,
      default: () => {},
    },
    clearAudioRecorder: {
      type: Function,
      default: () => {},
    },
    toggleAudioRecorderPlayPause: {
      type: Function,
      default: () => {},
    },
    isRecordingAudio: {
      type: Boolean,
      default: false,
    },
    recordingAudioState: {
      type: String,
      default: '',
    },
    isSendDisabled: {
      type: Boolean,
      default: false,
    },
    isOnPrivateNote: {
      type: Boolean,
      default: false,
    },
    enableMultipleFileUpload: {
      type: Boolean,
      default: true,
    },
    enableWhatsAppTemplates: {
      type: Boolean,
      default: false,
    },
    enableWhatsAppFlows: {
      type: Boolean,
      default: false,
    },
    enableContentTemplates: {
      type: Boolean,
      default: false,
    },
    conversationId: {
      type: Number,
      default: null,
    },
    contactId: {
      type: [Number, String],
      default: null,
    },
    contactPhone: {
      type: String,
      default: '',
    },
    // eslint-disable-next-line vue/no-unused-properties
    message: {
      type: String,
      default: '',
    },
    newConversationModalActive: {
      type: Boolean,
      default: false,
    },
    conversationType: {
      type: String,
      default: '',
    },
    showQuotedReplyToggle: {
      type: Boolean,
      default: false,
    },
    quotedReplyEnabled: {
      type: Boolean,
      default: false,
    },
    isEditorDisabled: {
      type: Boolean,
      default: false,
    },
    // A WhatsApp conversation whose 24-hour window is closed: the only way to
    // write is a template, so the template button takes the place of «Отправить».
    isTemplateOnly: {
      type: Boolean,
      default: false,
    },
    unavailableStateType: {
      type: String,
      default: '',
    },
    sendButtonColor: {
      type: String,
      default: '',
    },
    sendButtonIcon: {
      type: String,
      default: '',
    },
    isSendLoading: {
      type: Boolean,
      default: false,
    },
  },
  emits: [
    'toggleInsertArticle',
    'selectWhatsappTemplate',
    'selectWhatsappFlow',
    'selectContentTemplate',
    'selectReplyChannel',
    'selectDirectReplyAction',
    'toggleQuotedReply',
    'callInitiated',
    'editContact',
    'switchToPrivateNote',
  ],
  setup(props) {
    const { setSignatureFlagForInbox, fetchSignatureFlagFromUISettings } =
      useUISettings();
    const activeWhatsappCallChannel = computed(() =>
      isCommunicationMessengerCallChannel(props.activeReplyChannel)
        ? props.activeReplyChannel
        : null
    );
    const {
      canInitiateWhatsappCall,
      initiateWhatsappCall,
      isInitiatingWhatsappCall,
    } = useWhatsappCallInitiation({
      conversationId: computed(
        () =>
          activeWhatsappCallChannel.value?.conversation_id ||
          props.conversationId
      ),
      inboxId: computed(
        () => activeWhatsappCallChannel.value?.inbox_id || props.inbox?.id
      ),
      channel: activeWhatsappCallChannel,
      callingEnabled: computed(() => activeWhatsappCallChannel.value?.can_call),
      mediaServerEnabled: computed(
        () => activeWhatsappCallChannel.value?.media_server_enabled
      ),
    });

    const uploadRef = ref(false);

    const keyboardEvents = {
      '$mod+Alt+KeyA': {
        action: () => {
          // Skip if editor is disabled (e.g., WhatsApp 24-hour window expired)
          if (props.isEditorDisabled) return;

          // TODO: This is really hacky, we need to replace the file picker component with
          // a custom one, where the logic and the component markup is isolated.
          // Once we have the custom component, we can remove the hacky logic below.

          const uploadTriggerButton = document.querySelector(
            '#conversationAttachment'
          );
          if (uploadTriggerButton) uploadTriggerButton.click();
        },
        allowOnFocusedInput: true,
      },
    };

    useKeyboardEvents(keyboardEvents);

    return {
      setSignatureFlagForInbox,
      fetchSignatureFlagFromUISettings,
      uploadRef,
      canInitiateWhatsappCall,
      initiateWhatsappCall,
      isInitiatingWhatsappCall,
    };
  },
  data() {
    return {
      ALLOWED_FILE_TYPES,
      isTogglingCaptain: false,
      showReplyChannelDropdown: false,
    };
  },
  computed: {
    ...mapGetters({
      accountId: 'getCurrentAccountId',
      isFeatureEnabledonAccount: 'accounts/isFeatureEnabledonAccount',
      uiFlags: 'integrations/getUIFlags',
    }),
    currentConversation() {
      return this.$store.getters.getConversationById(this.conversationId) || {};
    },
    captainConversationId() {
      return this.isCommunicationThread
        ? this.activeReplyChannel?.conversation_id || null
        : this.conversationId;
    },
    captainInbox() {
      if (!this.isCommunicationThread) return this.inbox;

      const inboxId = this.activeReplyChannel?.inbox_id;
      return inboxId ? this.$store.getters['inboxes/getInbox'](inboxId) : null;
    },
    captainConversation() {
      if (!this.isCommunicationThread) return this.currentConversation;
      if (!this.captainConversationId) return {};

      // Communication threads keep child conversations as channel summaries;
      // the selected channel owns the current status while the native record
      // provides richer metadata such as the assignee.
      const nativeConversation = this.$store.getters.getConversationById(
        this.captainConversationId,
        'conversation'
      );
      if (!nativeConversation) return this.activeReplyChannel || {};

      return {
        ...nativeConversation,
        status: this.activeReplyChannel?.status ?? nativeConversation.status,
      };
    },
    replyableCommunicationChannels() {
      return getCommunicationReplyChannels(this.communicationChannels, {
        includeRestricted: true,
      });
    },
    isTelegramGroupConversation() {
      const attrs = this.currentConversation?.additional_attributes || {};
      if (attrs.is_group === true) return true;
      if (['group', 'supergroup', 'channel'].includes(attrs.chat_type)) {
        return true;
      }
      const rawId = attrs.chat_id || attrs.peer_user_id || '';
      return String(rawId).startsWith('-');
    },
    showDirectWhatsappActionMenu() {
      return (
        !this.isCommunicationThread &&
        !this.isNote &&
        !this.isOnPrivateNote &&
        (this.isAWhatsAppCloudChannel ||
          (this.isATelegramPersonalChannel &&
            !this.isTelegramGroupConversation)) &&
        Boolean(this.inbox?.calling_enabled)
      );
    },
    directWhatsappReplyChannels() {
      if (!this.showDirectWhatsappActionMenu) return [];

      const isTelegramPersonal = this.isATelegramPersonalChannel;
      const keyPrefix = isTelegramPersonal
        ? 'direct-telegram-personal'
        : 'direct-whatsapp';
      const baseChannel = {
        channel: isTelegramPersonal
          ? 'Channel::TelegramPersonal'
          : INBOX_TYPES.WHATSAPP,
        inbox_id: this.inbox?.id,
        inbox_name:
          this.inbox?.name || (isTelegramPersonal ? 'Telegram' : 'WhatsApp'),
        medium: this.inbox?.medium,
        can_call: true,
        can_reply: true,
      };

      return [
        {
          ...baseChannel,
          direct_reply_action: COMMUNICATION_CHANNEL_ACTIONS.MESSAGE,
          communication_action: COMMUNICATION_CHANNEL_ACTIONS.MESSAGE,
          channel_key: `${keyPrefix}:${COMMUNICATION_CHANNEL_ACTIONS.MESSAGE}`,
        },
        {
          ...baseChannel,
          direct_reply_action: COMMUNICATION_CHANNEL_ACTIONS.CALL,
          communication_action: COMMUNICATION_CHANNEL_ACTIONS.CALL,
          channel_key: `${keyPrefix}:${COMMUNICATION_CHANNEL_ACTIONS.CALL}`,
          can_send_text: false,
          can_send_attachments: false,
          requires_template: false,
        },
      ];
    },
    replyActionMenuItems() {
      return this.showDirectWhatsappActionMenu
        ? this.directWhatsappReplyChannels
        : this.replyableCommunicationChannels;
    },
    activeReplyActionItem() {
      if (!this.showDirectWhatsappActionMenu) return this.activeReplyChannel;

      return (
        this.directWhatsappReplyChannels.find(
          channel => channel.direct_reply_action === this.directReplyAction
        ) || this.directWhatsappReplyChannels[0]
      );
    },
    showReplyChannelMenu() {
      if (this.isNote || this.isOnPrivateNote) return false;

      const hasCommunicationChannelMenu =
        this.showCommunicationChannelSelector &&
        this.replyableCommunicationChannels.length > 0;

      return this.showDirectWhatsappActionMenu || hasCommunicationChannelMenu;
    },
    hasAlternativeReplyChannel() {
      if (this.showDirectWhatsappActionMenu) return true;
      if (!this.showReplyChannelMenu) return false;
      const activeChannel = this.activeReplyActionItem;
      if (!activeChannel) {
        return this.replyActionMenuItems.length > 0;
      }
      return this.replyActionMenuItems.some(item => {
        if (!isCommunicationChannelReplyable(item)) return false;
        if (item.channel_key && activeChannel.channel_key) {
          return item.channel_key !== activeChannel.channel_key;
        }
        if (item.conversation_id && activeChannel.conversation_id) {
          return (
            String(item.conversation_id) !==
            String(activeChannel.conversation_id)
          );
        }
        return String(item.inbox_id) !== String(activeChannel.inbox_id);
      });
    },
    replyChannelTriggerItem() {
      return this.reserveReplyChannelSlot &&
        this.isCommunicationVoiceReplyAction
        ? this.replyableCommunicationChannels[0]
        : this.activeReplyActionItem;
    },
    activeReplyChannelIcon() {
      return this.replyChannelIcon(this.replyChannelTriggerItem);
    },
    activeReplyChannelLabel() {
      return this.replyChannelLabel(this.replyChannelTriggerItem);
    },
    activeReplyChannelTooltip() {
      if (!this.showReplyChannelMenu || !this.activeReplyChannelLabel)
        return '';

      return this.$t('CONVERSATION.COMMUNICATION_THREAD.ACTIVE_CHANNEL', {
        channel: this.activeReplyChannelLabel,
      });
    },
    isVoiceInbox() {
      return this.inbox?.channel_type === INBOX_TYPES.VOICE;
    },
    voiceReplyInboxId() {
      return this.isCommunicationThread
        ? this.activeReplyChannel?.inbox_id
        : this.inbox?.id;
    },
    isCommunicationVoiceReplyAction() {
      return (
        !this.isNote &&
        !this.isOnPrivateNote &&
        ((this.isCommunicationThread &&
          isCommunicationVoiceChannel(this.activeReplyChannel)) ||
          (!this.isCommunicationThread && this.isVoiceInbox))
      );
    },
    isCommunicationWhatsappCallReplyAction() {
      return (
        !this.isNote &&
        !this.isOnPrivateNote &&
        this.isCommunicationThread &&
        isCommunicationMessengerCallChannel(this.activeReplyChannel)
      );
    },
    isDirectWhatsappCallReplyAction() {
      return (
        this.showDirectWhatsappActionMenu &&
        this.directReplyAction === COMMUNICATION_CHANNEL_ACTIONS.CALL
      );
    },
    isWhatsappCallReplyAction() {
      return (
        this.isCommunicationWhatsappCallReplyAction ||
        this.isDirectWhatsappCallReplyAction
      );
    },
    isCallReplyAction() {
      return (
        this.isCommunicationVoiceReplyAction || this.isWhatsappCallReplyAction
      );
    },
    wrapClass() {
      return {
        'is-note-mode': this.isNote,
      };
    },
    showEmojiButton() {
      return !this.isEditorDisabled && !this.isCallReplyAction;
    },
    showAttachButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      return this.showFileUpload || this.isNote;
    },
    showAudioRecorderButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      if (this.isALineChannel || this.isATiktokChannel) {
        return false;
      }
      // Disable audio recorder for safari browser as recording is not supported
      // const isSafari = /^((?!chrome|android|crios|fxios).)*safari/i.test(
      //   navigator.userAgent
      // );

      return (
        this.isFeatureEnabledonAccount(
          this.accountId,
          FEATURE_FLAGS.VOICE_RECORDER
        ) && this.showAudioRecorder
        // !isSafari
      );
    },
    showAudioPlayStopButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      return this.showAudioRecorder && this.isRecordingAudio;
    },
    showAudioClearButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      return this.showAudioRecorder && this.isRecordingAudio;
    },
    isInstagramDM() {
      return this.conversationType === 'instagram_direct_message';
    },
    allowedFileTypes() {
      // Use default file types for private notes
      if (this.isOnPrivateNote) {
        return this.ALLOWED_FILE_TYPES;
      }

      let channelType = this.channelType || this.inbox?.channel_type;

      if (this.isAnInstagramChannel || this.isInstagramDM) {
        channelType = INBOX_TYPES.INSTAGRAM;
      }

      return withBusinessCertificateFileTypes(
        getAllowedFileTypesByChannel({
          channelType,
          medium: this.inbox?.medium,
        })
      );
    },
    enableDragAndDrop() {
      return !this.newConversationModalActive;
    },
    audioRecorderPlayStopIcon() {
      switch (this.recordingAudioState) {
        // playing paused recording stopped inactive destroyed
        case 'playing':
          return 'i-ph-pause';
        case 'paused':
          return 'i-ph-play';
        case 'stopped':
          return 'i-ph-play';
        default:
          return 'i-ph-stop';
      }
    },
    showMessageSignatureButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      return !this.isOnPrivateNote && this.isAnEmailChannel;
    },
    sendWithSignature() {
      // channelType is sourced from inboxMixin
      return this.isAnEmailChannel
        ? this.fetchSignatureFlagFromUISettings(this.channelType)
        : false;
    },
    signatureToggleTooltip() {
      return this.sendWithSignature
        ? this.$t('CONVERSATION.FOOTER.DISABLE_SIGN_TOOLTIP')
        : this.$t('CONVERSATION.FOOTER.ENABLE_SIGN_TOOLTIP');
    },
    enableInsertArticleInReply() {
      return false;
    },
    showInsertArticleButton() {
      return this.enableInsertArticleInReply && !this.isCallReplyAction;
    },
    isFetchingAppIntegrations() {
      return this.uiFlags.isFetching;
    },
    quotedReplyToggleTooltip() {
      return this.quotedReplyEnabled
        ? this.$t('CONVERSATION.REPLYBOX.QUOTED_REPLY.DISABLE_TOOLTIP')
        : this.$t('CONVERSATION.REPLYBOX.QUOTED_REPLY.ENABLE_TOOLTIP');
    },
    showCaptainToggleButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      if (this.isNote || this.isOnPrivateNote) return false;

      const isCaptainEnabledOnAccount = this.isFeatureEnabledonAccount(
        this.accountId,
        FEATURE_FLAGS.CAPTAIN
      );
      if (!isCaptainEnabledOnAccount) return false;

      return Boolean(
        this.captainConversationId && this.captainInbox?.captain_ai_enabled
      );
    },
    showVoiceCallButton() {
      if (this.isCallReplyAction) return false;
      if (this.isEditorDisabled) return false;
      if (this.isNote || this.isOnPrivateNote) return false;

      return Boolean(this.contactId && this.contactPhone);
    },

    showKaspiPayButton() {
      return (
        !this.isNote &&
        !this.isOnPrivateNote &&
        !this.isEditorDisabled &&
        !this.isCallReplyAction &&
        !this.isTemplateOnly
      );
    },
    showVideoCallButton() {
      return (
        (this.isAWebWidgetInbox || this.isAPIInbox) &&
        !this.isOnPrivateNote &&
        !this.isEditorDisabled &&
        !this.isCallReplyAction
      );
    },
    isCaptainEnabledForConversation() {
      return (
        this.captainConversation?.status === wootConstants.STATUS_TYPE.PENDING
      );
    },
    captainToggleTooltip() {
      return this.isCaptainEnabledForConversation
        ? this.$t('CONVERSATION.FOOTER.CAPTAIN_DISABLE_TOOLTIP')
        : this.$t('CONVERSATION.FOOTER.CAPTAIN_ENABLE_TOOLTIP');
    },
  },
  mounted() {
    ActiveStorage.start();
  },
  methods: {
    neutralChannelIcon(channelType, medium) {
      if (!channelType) return '';
      const icon = getInboxIconByType(channelType, medium, 'line');
      if (!icon) return '';
      const neutralIcon = icon.replace(CHANNEL_ICON_NEUTRAL_CLASS, '').trim();
      return `${neutralIcon} ${CHANNEL_ICON_NEUTRAL_CLASS}`;
    },
    replyChannelIcon(channel) {
      if (!channel?.channel) return '';
      if (isCommunicationMessengerCallChannel(channel)) {
        return 'i-ph-phone channel-icon-neutral';
      }
      return this.neutralChannelIcon(channel.channel, channel.medium);
    },
    replyChannelLabel(channel) {
      const label = getCommunicationChannelLabel(channel);
      if (
        channel?.can_call &&
        ['Channel::Whatsapp', 'Channel::TelegramPersonal'].includes(
          channel.channel
        )
      ) {
        const actionLabel = isCommunicationMessengerCallChannel(channel)
          ? this.$t('CONVERSATION.COMMUNICATION_THREAD.CALL_ACTION')
          : this.$t('CONVERSATION.COMMUNICATION_THREAD.WRITE_ACTION');
        return `${label} - ${actionLabel}`;
      }

      if (channel?.target_contact_name) {
        return `${label} · ${channel.target_contact_name}`;
      }

      return label;
    },
    isChannelReplyRestricted(channel) {
      if (channel?.direct_reply_action) return false;
      return !isCommunicationChannelReplyable(channel);
    },
    isSelectedReplyChannel(channel) {
      if (channel?.direct_reply_action) {
        return channel.direct_reply_action === this.directReplyAction;
      }

      if (
        isCommunicationCallChannel(channel) ||
        isCommunicationCallChannel(this.activeReplyChannel)
      ) {
        return channel?.channel_key === this.activeReplyChannel?.channel_key;
      }

      const selectedKey =
        this.activeReplyChannel?.channel_key ||
        this.activeReplyChannel?.conversation_id;
      const channelKey = channel?.channel_key || channel?.conversation_id;
      const sameSelectedKey = String(channelKey) === String(selectedKey);
      const sameInbox =
        channel?.inbox_id &&
        this.activeReplyChannel?.inbox_id &&
        String(channel.inbox_id) === String(this.activeReplyChannel.inbox_id);

      return sameSelectedKey || sameInbox;
    },
    closeReplyChannelDropdown() {
      this.showReplyChannelDropdown = false;
    },
    toggleReplyChannelDropdown() {
      this.showReplyChannelDropdown = !this.showReplyChannelDropdown;
    },
    selectReplyChannel(channel) {
      if (channel?.direct_reply_action) {
        this.$emit('selectDirectReplyAction', channel.direct_reply_action);
        this.closeReplyChannelDropdown();
        return;
      }

      this.$emit(
        'selectReplyChannel',
        channel.channel_key || channel.conversation_id
      );
      this.closeReplyChannelDropdown();
    },
    toggleMessageSignature() {
      this.setSignatureFlagForInbox(this.channelType, !this.sendWithSignature);
    },
    toggleInsertArticle() {
      this.$emit('toggleInsertArticle');
    },
    openTemplates() {
      // Twilio WhatsApp keeps its templates apart from the other WhatsApp ones
      this.$emit(
        this.enableContentTemplates
          ? 'selectContentTemplate'
          : 'selectWhatsappTemplate'
      );
    },

    async toggleCaptainForConversation() {
      if (this.isTogglingCaptain) return;
      if (!this.showCaptainToggleButton) return;

      this.isTogglingCaptain = true;
      const currentUser = this.$store.getters.getCurrentUser;
      const conversationId = this.captainConversationId;
      const captainConversation = this.captainConversation;
      const captainWasEnabled =
        captainConversation?.status === wootConstants.STATUS_TYPE.PENDING;
      const assignee = captainConversation?.meta?.assignee;
      const conversationType = this.isCommunicationThread
        ? 'conversation'
        : undefined;

      try {
        if (captainWasEnabled) {
          await this.$store.dispatch('toggleStatus', {
            conversationId,
            status: wootConstants.STATUS_TYPE.OPEN,
            ...(conversationType ? { conversationType } : {}),
          });

          const needsAssignmentToCurrentUser =
            !assignee || assignee.id !== currentUser?.id;

          if (needsAssignmentToCurrentUser && currentUser?.id) {
            await this.$store.dispatch('assignAgent', {
              conversationId,
              agentId: currentUser.id,
              throwOnError: true,
              ...(conversationType ? { conversationType } : {}),
            });
          }
        } else {
          await this.$store.dispatch('toggleStatus', {
            conversationId,
            status: wootConstants.STATUS_TYPE.PENDING,
            ...(conversationType ? { conversationType } : {}),
          });
        }
      } catch {
        useAlert(this.$t('CONVERSATION.REPLYBOX.BOT_HANDOFF_ERROR'));
      } finally {
        this.isTogglingCaptain = false;
      }
    },
  },
};
</script>

<template>
  <div class="flex justify-between px-3 py-2.5" :class="wrapClass">
    <div class="left-wrap">
      <NextButton
        v-if="showEmojiButton"
        v-tooltip.top-end="$t('CONVERSATION.REPLYBOX.TIP_EMOJI_ICON')"
        icon="i-ph-smiley-sticker"
        slate
        faded
        sm
        @click="toggleEmojiPicker"
      />
      <FileUpload
        v-if="showAttachButton"
        ref="uploadRef"
        v-tooltip.top-end="$t('CONVERSATION.REPLYBOX.TIP_ATTACH_ICON')"
        input-id="conversationAttachment"
        :size="4096 * 4096"
        :accept="allowedFileTypes"
        :multiple="enableMultipleFileUpload"
        :drop="enableDragAndDrop"
        :drop-directory="false"
        :data="{
          direct_upload_url: '/rails/active_storage/direct_uploads',
          direct_upload: true,
        }"
        @input-file="onFileUpload"
      >
        <NextButton
          v-if="showAttachButton"
          v-tooltip.top-end="$t('CONVERSATION.REPLYBOX.TIP_ATTACH_ICON')"
          icon="i-ph-paperclip"
          slate
          faded
          sm
        />
      </FileUpload>
      <NextButton
        v-if="showAudioRecorderButton"
        v-tooltip.top-end="$t('CONVERSATION.REPLYBOX.TIP_AUDIORECORDER_ICON')"
        :icon="!isRecordingAudio ? 'i-ph-microphone' : 'i-ph-microphone-slash'"
        slate
        faded
        sm
        @click="toggleAudioRecorder"
      />
      <NextButton
        v-if="showAudioPlayStopButton"
        :icon="audioRecorderPlayStopIcon"
        slate
        faded
        sm
        :label="recordingAudioDurationText"
        @click="toggleAudioRecorderPlayPause"
      />
      <NextButton
        v-if="showAudioClearButton"
        v-tooltip.top-end="$t('CONVERSATION.REPLYBOX.TIP_AUDIORECORDER_CLEAR')"
        icon="i-lucide-x"
        slate
        faded
        sm
        @click="clearAudioRecorder"
      />
      <NextButton
        v-if="showMessageSignatureButton"
        v-tooltip.top-end="signatureToggleTooltip"
        icon="i-ph-signature"
        slate
        faded
        sm
        @click="toggleMessageSignature"
      />
      <NextButton
        v-if="showCaptainToggleButton"
        v-tooltip.top-end="captainToggleTooltip"
        icon="i-woot-captain"
        :variant="isCaptainEnabledForConversation ? 'solid' : 'faded'"
        color="slate"
        sm
        :aria-pressed="isCaptainEnabledForConversation"
        :disabled="isTogglingCaptain"
        :class="
          isCaptainEnabledForConversation
            ? '!bg-n-violet-3 !text-n-violet-9 hover:enabled:!bg-n-violet-4 focus-visible:!bg-n-violet-4 !outline-transparent'
            : ''
        "
        @click="toggleCaptainForConversation"
      />
      <VoiceCallButton
        v-if="showVoiceCallButton"
        v-tooltip.top-end="$t('CONTACT_PANEL.CALL')"
        :contact-id="contactId"
        :phone="contactPhone"
        icon="i-ph-phone"
        slate
        faded
        sm
        @call-initiated="$emit('callInitiated', $event)"
      />
      <NextButton
        v-if="showQuotedReplyToggle"
        v-tooltip.top-end="quotedReplyToggleTooltip"
        icon="i-ph-quotes"
        :variant="quotedReplyEnabled ? 'solid' : 'faded'"
        color="slate"
        sm
        :aria-pressed="quotedReplyEnabled"
        @click="$emit('toggleQuotedReply')"
      />

      <KaspiPayComposerButton
        v-if="showKaspiPayButton"
        :conversation-id="conversationId"
        :contact-id="contactId"
        :contact-phone="contactPhone"
      />
      <NextButton
        v-if="enableWhatsAppTemplates && !isTemplateOnly"
        v-tooltip.top-end="$t('CONVERSATION.FOOTER.WHATSAPP_TEMPLATES')"
        icon="i-ph-whatsapp-logo"
        slate
        faded
        sm
        @click="$emit('selectWhatsappTemplate')"
      />
      <NextButton
        v-if="enableWhatsAppFlows && !isTemplateOnly"
        v-tooltip.top-end="$t('CONVERSATION.FOOTER.WHATSAPP_FLOWS')"
        icon="i-lucide-workflow"
        slate
        faded
        sm
        data-test-id="reply-whatsapp-flow-button"
        @click="$emit('selectWhatsappFlow')"
      />
      <NextButton
        v-if="enableContentTemplates && !isTemplateOnly"
        v-tooltip.top-end="'Content Templates'"
        icon="i-ph-whatsapp-logo"
        slate
        faded
        sm
        @click="$emit('selectContentTemplate')"
      />
      <VideoCallButton
        v-if="showVideoCallButton"
        :conversation-id="conversationId"
      />
      <transition name="modal-fade">
        <div
          v-show="uploadRef && uploadRef.dropActive"
          class="flex fixed top-0 right-0 bottom-0 left-0 z-20 flex-col gap-2 justify-center items-center w-full h-full text-n-slate-12 bg-modal-backdrop-light dark:bg-modal-backdrop-dark"
        >
          <fluent-icon icon="cloud-backup" size="40" />
          <h4 class="text-2xl break-words text-n-slate-12">
            {{ $t('CONVERSATION.REPLYBOX.DRAG_DROP') }}
          </h4>
        </div>
      </transition>
      <NextButton
        v-if="showInsertArticleButton"
        v-tooltip.top-end="$t('HELP_CENTER.ARTICLE_SEARCH.OPEN_ARTICLE_SEARCH')"
        icon="i-ph-article-ny-times"
        slate
        faded
        sm
        @click="toggleInsertArticle"
      />
    </div>
    <div class="right-wrap">
      <div v-on-clickaway="closeReplyChannelDropdown" class="reply-send-group">
        <VoiceCallButton
          v-if="isCommunicationVoiceReplyAction && contactPhone"
          :label="sendButtonText"
          :contact-id="contactId"
          :phone="contactPhone"
          :inbox-id="voiceReplyInboxId"
          :disabled="false"
          size="sm"
          color="blue"
          class="reply-send-button flex-shrink-0"
          :class="
            showReplyChannelMenu ? 'ltr:rounded-r-none rtl:rounded-l-none' : ''
          "
          @call-initiated="$emit('callInitiated', $event)"
        />
        <NextButton
          v-else-if="isWhatsappCallReplyAction"
          :label="sendButtonText"
          type="button"
          sm
          color="blue"
          :is-loading="isInitiatingWhatsappCall"
          :disabled="!canInitiateWhatsappCall || isInitiatingWhatsappCall"
          class="reply-send-button flex-shrink-0"
          :class="
            showReplyChannelMenu ? 'ltr:rounded-r-none rtl:rounded-l-none' : ''
          "
          @click="initiateWhatsappCall"
        />
        <NextButton
          v-else-if="
            isTemplateOnly &&
            !isNote &&
            !isOnPrivateNote &&
            unavailableStateType !== 'reauthorization_required'
          "
          :label="$t('CONVERSATION.FOOTER.TEMPLATE_BUTTON')"
          icon="i-ph-whatsapp-logo"
          type="button"
          sm
          color="blue"
          class="reply-send-button flex-shrink-0"
          data-test-id="reply-template-button"
          :class="
            showReplyChannelMenu ? 'ltr:rounded-r-none rtl:rounded-l-none' : ''
          "
          @click="openTemplates"
        />
        <NextButton
          v-else-if="
            !isNote && !isOnPrivateNote && unavailableStateType === 'no_channel'
          "
          :label="$t('EDIT_CONTACT.BUTTON_LABEL')"
          icon="i-lucide-user-pen"
          type="button"
          sm
          variant="faded"
          color="slate"
          class="reply-send-button flex-shrink-0 whitespace-nowrap"
          data-testid="composer-edit-contact-action"
          @click="$emit('editContact')"
        />
        <NextButton
          v-else-if="
            !isNote &&
            !isOnPrivateNote &&
            unavailableStateType &&
            showReplyChannelMenu &&
            hasAlternativeReplyChannel
          "
          :label="$t('CONVERSATION.COMPOSER_STATE.SWITCH_CHANNEL')"
          type="button"
          sm
          color="blue"
          class="reply-send-button flex-shrink-0 whitespace-nowrap ltr:rounded-r-none rtl:rounded-l-none"
          data-testid="composer-switch-channel-action"
          @click="toggleReplyChannelDropdown"
        />
        <NextButton
          v-else-if="
            !isNote &&
            !isOnPrivateNote &&
            unavailableStateType === 'voice_call' &&
            !contactPhone
          "
          :label="$t('EDIT_CONTACT.BUTTON_LABEL')"
          icon="i-lucide-user-pen"
          type="button"
          sm
          variant="faded"
          color="slate"
          class="reply-send-button flex-shrink-0 whitespace-nowrap"
          data-testid="composer-edit-contact-action"
          @click="$emit('editContact')"
        />
        <NextButton
          v-else-if="!isNote && !isOnPrivateNote && unavailableStateType"
          :label="$t('CONVERSATION.REPLYBOX.PRIVATE_NOTE')"
          icon="i-lucide-lock"
          type="button"
          sm
          variant="faded"
          color="slate"
          class="reply-send-button flex-shrink-0 whitespace-nowrap"
          data-testid="composer-private-note-action"
          @click="$emit('switchToPrivateNote')"
        />
        <NextButton
          v-else
          :label="sendButtonText"
          :icon="sendButtonIcon || undefined"
          :is-loading="isSendLoading"
          type="submit"
          sm
          :color="sendButtonColor || (isNote ? 'amber' : 'blue')"
          :disabled="isSendDisabled"
          class="reply-send-button flex-shrink-0 whitespace-nowrap"
          :class="
            showReplyChannelMenu ? 'ltr:rounded-r-none rtl:rounded-l-none' : ''
          "
          @click="onSend"
        />
        <NextButton
          v-if="
            !isNote &&
            !isOnPrivateNote &&
            (showReplyChannelMenu || reserveReplyChannelSlot)
          "
          v-tooltip.top-end="activeReplyChannelTooltip"
          class="reply-channel-menu__toggle flex-shrink-0 ltr:rounded-l-none rtl:rounded-r-none"
          :aria-label="$t('CONVERSATION.COMMUNICATION_THREAD.REPLY_VIA')"
          :class="{ invisible: !showReplyChannelMenu }"
          :aria-hidden="!showReplyChannelMenu"
          :aria-expanded="showReplyChannelMenu && showReplyChannelDropdown"
          :disabled="!showReplyChannelMenu"
          type="button"
          :icon="activeReplyChannelIcon || 'i-lucide-chevron-down'"
          sm
          :color="isNote ? 'amber' : 'blue'"
          @click="toggleReplyChannelDropdown"
        />
        <div
          v-if="showReplyChannelMenu && showReplyChannelDropdown"
          class="reply-channel-menu"
        >
          <button
            v-for="channel in replyActionMenuItems"
            :key="
              channel.channel_key ||
              `${channel.inbox_id}-${channel.conversation_id}`
            "
            type="button"
            class="reply-channel-menu__item"
            :class="{
              'reply-channel-menu__item--active':
                isSelectedReplyChannel(channel),
              'reply-channel-menu__item--restricted':
                isChannelReplyRestricted(channel),
            }"
            @click="selectReplyChannel(channel)"
          >
            <span
              v-if="replyChannelIcon(channel)"
              :class="replyChannelIcon(channel)"
              class="reply-channel-menu__icon"
            />
            <span class="min-w-0 flex-1 truncate text-left">
              {{ replyChannelLabel(channel) }}
              <span
                v-if="isChannelReplyRestricted(channel)"
                class="text-n-slate-10"
              >
                {{
                  $t(
                    'CONVERSATION.COMMUNICATION_THREAD.REPLY_RESTRICTED_SUFFIX'
                  )
                }}
              </span>
            </span>
            <span
              v-if="isSelectedReplyChannel(channel)"
              class="i-lucide-check flex-shrink-0 text-n-brand"
            />
          </button>
        </div>
      </div>
    </div>
  </div>
</template>

<style lang="scss" scoped>
.left-wrap {
  @apply items-center flex gap-2;
}

.right-wrap {
  @apply flex gap-2;
}

.reply-send-group {
  @apply relative flex;
}

.reply-channel-menu {
  @apply absolute bottom-full right-0 z-20 mb-1 min-w-56 rounded-lg border border-n-strong bg-n-alpha-3 p-1 shadow-lg backdrop-blur-[100px];
}

.reply-channel-menu__item {
  @apply flex w-full items-center gap-2 rounded-md px-2 py-1.5 text-sm text-n-slate-12 hover:bg-n-alpha-2 focus-visible:bg-n-alpha-2 focus-visible:outline-none;
}

.reply-channel-menu__item--active {
  @apply bg-n-alpha-2;
}

.reply-channel-menu__item--restricted {
  @apply text-n-slate-11;
}

.reply-channel-menu__icon {
  @apply flex-shrink-0;
}

.reply-channel-menu__toggle {
  @apply relative;

  &::before {
    content: '';
    @apply absolute bottom-1 top-1 w-px bg-white/30 ltr:left-0 rtl:right-0;
  }
}

::v-deep .file-uploads {
  label {
    @apply cursor-pointer;
  }

  &:hover button {
    @apply enabled:bg-n-slate-9/20;
  }
}
</style>
