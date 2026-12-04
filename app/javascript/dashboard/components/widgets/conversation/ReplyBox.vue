<script>
import { defineAsyncComponent, useTemplateRef } from 'vue';
import { mapGetters } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useTrack } from 'dashboard/composables';
import keyboardEventListenerMixins from 'shared/mixins/keyboardEventListenerMixins';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';

import ReplyToMessage from './ReplyToMessage.vue';
import AttachmentPreview from 'dashboard/components/widgets/AttachmentsPreview.vue';
import ReplyTopPanel from 'dashboard/components/widgets/WootWriter/ReplyTopPanel.vue';
import ReplyEmailHead from './ReplyEmailHead.vue';
import ReplyBottomPanel from 'dashboard/components/widgets/WootWriter/ReplyBottomPanel.vue';
import CopilotReplyBottomPanel from 'dashboard/components/widgets/WootWriter/CopilotReplyBottomPanel.vue';
import CopilotEditorSection from './CopilotEditorSection.vue';
import CopilotSuggestionNotice from './copilot/CopilotSuggestionNotice.vue';
import MessageSignatureMissingAlert from './MessageSignatureMissingAlert.vue';
import ReplyBoxBanner from './ReplyBoxBanner.vue';
import Banner from 'dashboard/components/ui/Banner.vue';
import EditContact from 'dashboard/routes/dashboard/conversation/contact/EditContact.vue';
import PersonDialogApi from 'dashboard/api/personDialog';
import QuotedEmailPreview from './QuotedEmailPreview.vue';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import WootMessageEditor from 'dashboard/components/widgets/WootWriter/Editor.vue';
import AudioRecorder from 'dashboard/components/widgets/WootWriter/AudioRecorder.vue';
import { AUDIO_FORMATS } from 'shared/constants/messages';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { CMD_AI_ASSIST } from 'dashboard/helper/commandbar/events';
import {
  getMessageVariables,
  getUndefinedVariablesInMessage,
} from '@chatwoot/utils';
import WhatsappTemplates from './WhatsappTemplates/Modal.vue';
import SendWhatsAppFlowModal from './WhatsappFlows/SendWhatsAppFlowModal.vue';
import ContentTemplates from './ContentTemplates/ContentTemplatesModal.vue';
import { MESSAGE_MAX_LENGTH } from 'shared/helpers/MessageTypeHelper';
import inboxMixin, { INBOX_FEATURES } from 'shared/mixins/inboxMixin';
import { trimContent, debounce, getRecipients } from '@chatwoot/utils';
import wootConstants from 'dashboard/constants/globals';
import {
  extractQuotedEmailText,
  buildQuotedEmailHeader,
  truncatePreviewText,
  appendQuotedTextToMessage,
} from 'dashboard/helper/quotedEmailHelper';
import {
  CONVERSATION_EVENTS,
  CAPTAIN_EVENTS,
} from '../../../helper/AnalyticsHelper/events';
import fileUploadMixin from 'dashboard/mixins/fileUploadMixin';
import {
  appendSignature,
  removeSignature,
  getEffectiveChannelType,
} from 'dashboard/helper/editorHelper';
import { useCopilotReply } from 'dashboard/composables/useCopilotReply';
import { REPLY_SUGGESTION_PHASE } from 'dashboard/composables/captain/constants';
import TasksAPI from 'dashboard/api/captain/tasks';
import { useKbd } from 'dashboard/composables/utils/useKbd';
import { isFileTypeAllowedForChannel } from 'shared/helpers/FileHelper';
import {
  COMMUNICATION_CHANNEL_ACTIONS,
  decoratePayloadWithCommunicationThread,
  getCommunicationReplyChannel,
  getCommunicationReplyChannels,
  isCommunicationCallChannel,
  isCommunicationChannelReplyable,
  isCommunicationVoiceChannel,
  isDraftDialog,
  isPersonDialogSending,
  isUnlinkedCommunicationChannel,
} from 'dashboard/helper/communicationThreadHelper';
import {
  REPLY_INBOX_QUERY,
  personDialogErrorText,
} from 'dashboard/helper/personDialogHelper';

import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import { emitter } from 'shared/helpers/mitt';
import { STALE_CHUNK_REFRESH_EVENT } from 'dashboard/helper/lazyChunkRecovery';
const EmojiInput = defineAsyncComponent(
  () => import('shared/components/emoji/EmojiInput.vue')
);

export default {
  components: {
    AttachmentPreview,
    AudioRecorder,
    ReplyBoxBanner,
    Banner,
    EditContact,
    EmojiInput,
    MessageSignatureMissingAlert,
    ReplyBottomPanel,
    ReplyEmailHead,
    ReplyToMessage,
    ReplyTopPanel,
    ContentTemplates,
    WhatsappTemplates,
    SendWhatsAppFlowModal,
    WootMessageEditor,
    QuotedEmailPreview,
    CopilotEditorSection,
    CopilotReplyBottomPanel,
    CopilotSuggestionNotice,
  },
  mixins: [inboxMixin, fileUploadMixin, keyboardEventListenerMixins],
  // The screen tells the empty dialog of a person which channel is selected here, see PersonDialogEmptyState.
  inject: { replyChannelState: { default: null } },
  emits: ['toggleEditorSize', 'update:popOutReplyBox'],
  setup() {
    const {
      uiSettings,
      isEditorHotKeyEnabled,
      fetchSignatureFlagFromUISettings,
      setQuotedReplyFlagForInbox,
      fetchQuotedReplyFlagFromUISettings,
    } = useUISettings();

    const replyEditor = useTemplateRef('replyEditor');
    const messageEditor = useTemplateRef('messageEditor');
    // The reply box restores a running or finished suggestion when a
    // conversation opens, so it opts in to syncing with the server.
    const copilot = useCopilotReply({ syncSuggestions: true });
    const shortcutKey = useKbd(['$mod', '+', 'enter']);

    return {
      uiSettings,
      isEditorHotKeyEnabled,
      fetchSignatureFlagFromUISettings,
      setQuotedReplyFlagForInbox,
      fetchQuotedReplyFlagFromUISettings,
      replyEditor,
      messageEditor,
      copilot,
      shortcutKey,
    };
  },
  data() {
    return {
      message: '',
      inReplyTo: {},
      editingMessage: null,
      isFocused: false,
      showEmojiPicker: false,
      attachedFiles: [],
      isRecordingAudio: false,
      recordingAudioState: '',
      recordingAudioDurationText: '',
      replyType: REPLY_EDITOR_MODES.REPLY,
      bccEmails: '',
      ccEmails: '',
      toEmails: '',
      emailSubject: '',
      doAutoSaveDraft: () => {},
      showWhatsAppTemplatesModal: false,
      showWhatsAppFlowsModal: false,
      showContentTemplatesModal: false,
      updateEditorSelectionWith: '',
      undefinedVariableMessage: '',
      showMentions: false,
      showUserMentions: false,
      showCannedMenu: false,
      showVariablesMenu: false,
      newConversationModalActive: false,
      hasRecordedAudio: false,
      copilotAcceptedMessages: {},
      copilotAcceptedMeta: {},
      selectedReplyConversationId: null,
      selectedDirectReplyAction: COMMUNICATION_CHANNEL_ACTIONS.MESSAGE,
      alternativeChannels: [],
      alternativeChatId: null,
      alternativeRequestId: 0,
      alternativeLoading: false,
      showContactEditModal: false,
    };
  },
  computed: {
    ...mapGetters({
      currentChat: 'getSelectedChat',
      messageSignature: 'getMessageSignature',
      currentUser: 'getCurrentUser',
      lastEmail: 'getLastEmailInSelectedChat',
      globalConfig: 'globalConfig/get',
      accountId: 'getCurrentAccountId',
      isFeatureEnabledonAccount: 'accounts/isFeatureEnabledonAccount',
    }),
    currentContact() {
      const senderId = this.currentChat?.meta?.sender?.id;
      if (!senderId) return {};
      return (
        this.$store.getters['contacts/getContact'](senderId) ||
        this.currentChat?.meta?.sender ||
        {}
      );
    },
    voiceCallContactId() {
      return this.currentContact?.id || this.currentChat?.meta?.sender?.id;
    },
    voiceCallPhone() {
      return (
        this.currentContact?.phone_number ||
        this.currentChat?.meta?.sender?.phone_number ||
        ''
      );
    },
    isCommunicationThreadConversation() {
      return Boolean(this.currentChat?.is_communication_thread || this.isDraft);
    },
    // The dialog of a person who has none yet: its first message makes the dialog, and nothing of it exists on the server.
    isDraft() {
      return isDraftDialog(this.currentChat);
    },
    // The first message of a person who has no dialog yet is on its way. A second send now (a double click, the template window
    // opened again) would be a second message of its own, a template sent twice, before the dialog is there to take it.
    isFirstSendInFlight() {
      return this.isDraft && isPersonDialogSending(this.currentChat);
    },
    communicationChannels() {
      const channels = this.isAlternativeReply
        ? this.alternativeChannels
        : this.currentChat?.channels || [];
      const replyChannels = getCommunicationReplyChannels(channels);
      return this.isAlternativeReply
        ? replyChannels.filter(channel => !isCommunicationCallChannel(channel))
        : replyChannels;
    },
    needsAlternativeReply() {
      const sourceInbox = this.$store.getters['inboxes/getInbox'](
        this.currentChat?.inbox_id
      );
      const callOnly =
        sourceInbox?.channel_type === 'Channel::Voice' ||
        Boolean(this.currentChat?.additional_attributes?.telephony_provider);
      const missingInbox = Boolean(
        this.currentChat?.inbox_id && !sourceInbox?.id
      );
      return (
        !this.isDraft &&
        !this.isCommunicationThreadConversation &&
        (this.currentChat?.can_reply === false ||
          this.currentChat?.meta?.channel === null ||
          missingInbox ||
          callOnly) &&
        this.isFeatureEnabledonAccount(
          this.accountId,
          FEATURE_FLAGS.COMMUNICATION_THREADS
        ) &&
        !(
          sourceInbox?.id &&
          (sourceInbox.channel_type === 'Channel::Whatsapp' ||
            (sourceInbox.channel_type === 'Channel::TwilioSms' &&
              sourceInbox.medium === 'whatsapp'))
        )
      );
    },
    isAlternativeReply() {
      return this.needsAlternativeReply;
    },
    isUnavailableThreadReply() {
      return (
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        this.currentChat?.can_reply === false &&
        this.communicationChannels.length === 0
      );
    },
    usesReplyChannels() {
      return this.isCommunicationThreadConversation || this.isAlternativeReply;
    },
    showCommunicationChannelSelector() {
      return (
        this.usesReplyChannels &&
        this.communicationChannels.length > (this.isAlternativeReply ? 0 : 1) &&
        !this.isEditingMessage
      );
    },
    activeReplyChannel() {
      if (this.isAlternativeReply) {
        return getCommunicationReplyChannel(
          { channels: this.communicationChannels },
          this.selectedReplyConversationId
        );
      }
      return (
        getCommunicationReplyChannel(
          this.currentChat,
          this.selectedReplyConversationId
        ) ||
        this.currentChat?.active_reply_channel ||
        null
      );
    },
    isDraftOfficialWhatsApp() {
      return (
        (this.isDraft || this.isAlternativeReply) &&
        this.activeReplyChannel?.channel === 'Channel::Whatsapp' &&
        this.activeReplyChannel?.disabled !== true
      );
    },
    selectedChannelCanReply() {
      if (!(this.usesReplyChannels || this.isCommunicationThreadConversation)) {
        return this.currentChat?.can_reply;
      }
      return isCommunicationChannelReplyable(this.activeReplyChannel);
    },
    selectedChannelCanSendText() {
      if (!(this.usesReplyChannels || this.isCommunicationThreadConversation)) {
        return this.selectedChannelCanReply;
      }

      const channel = this.activeReplyChannel;
      if (!channel) return false;
      if (Object.prototype.hasOwnProperty.call(channel, 'can_send_text')) {
        return Boolean(channel.can_send_text);
      }
      return this.selectedChannelCanReply;
    },
    shouldShowReplyToMessage() {
      return (
        this.inReplyTo?.id &&
        !this.isPrivate &&
        this.inboxHasFeature(INBOX_FEATURES.REPLY_TO) &&
        !this.is360DialogWhatsAppChannel &&
        !this.isCopilotPanelOpen
      );
    },
    showWhatsappTemplates() {
      if (this.isCommunicationCallReplyAction) return false;
      if (this.isPrivate) return false;
      // The window is closed, so a template is the only way to write. The
      // button stays even while no template is approved yet: the picker says
      // why its list is empty. (Twilio WhatsApp has its own templates button.)
      if (this.isWhatsappTemplateOnly && !this.isATwilioWhatsAppChannel) {
        return true;
      }
      // We support templates for API channels if someone updates templates manually via API
      // That's why we don't explicitly check for channel type here.
      // Same list as the picker: templates an admin hid from conversations
      // do not count.
      const templates = this.$store.getters[
        'inboxes/getConversationWhatsAppTemplates'
      ](this.inboxId);
      return !!(templates && templates.length);
    },
    showWhatsappFlows() {
      if (this.isCommunicationCallReplyAction) return false;
      if (this.isPrivate) return false;
      if (this.isEditorDisabled) return false;
      if (!this.isAWhatsAppCloudChannel) return false;

      const flows =
        this.$store.getters['inboxes/getWhatsAppFlows']?.(this.inboxId) || [];
      return (
        Array.isArray(flows) &&
        flows.some(
          flow =>
            flow?.id && String(flow?.status || '').toUpperCase() === 'PUBLISHED'
        )
      );
    },
    showContentTemplates() {
      if (this.isCommunicationCallReplyAction) return false;
      return this.isATwilioWhatsAppChannel && !this.isPrivate;
    },
    isPrivate() {
      if (
        this.selectedChannelCanReply ||
        this.isAlternativeReply ||
        this.isUnavailableThreadReply ||
        this.isAWhatsAppChannel ||
        this.isDraftOfficialWhatsApp ||
        this.isAPIInbox ||
        this.isAVoiceChannel
      ) {
        return this.isOnPrivateNote;
      }
      return true;
    },
    isReplyRestricted() {
      return (
        !this.selectedChannelCanReply &&
        !this.isAlternativeReply &&
        !this.isUnavailableThreadReply &&
        !(
          this.isAWhatsAppChannel ||
          this.isDraftOfficialWhatsApp ||
          this.isAPIInbox ||
          this.isAVoiceChannel
        )
      );
    },
    inboxId() {
      return this.usesReplyChannels || this.isCommunicationThreadConversation
        ? this.activeReplyChannel?.inbox_id ||
            this.currentChat?.active_reply_channel_inbox_id ||
            this.currentChat?.inbox_id
        : this.currentChat.inbox_id;
    },
    inbox() {
      const inbox = this.$store.getters['inboxes/getInbox'](this.inboxId);
      if (inbox?.id) return inbox;
      if (
        (!this.isDraft && !this.isAlternativeReply) ||
        !this.activeReplyChannel
      )
        return {};

      return {
        id: this.activeReplyChannel.inbox_id,
        channel_type: this.activeReplyChannel.channel,
        provider: this.activeReplyChannel.provider,
        medium: this.activeReplyChannel.medium,
      };
    },
    messagePlaceHolder() {
      if (this.isEditorDisabled) {
        if (this.isAWhatsAppChannel) {
          return this.$t('CONVERSATION.FOOTER.MESSAGING_RESTRICTED_WHATSAPP');
        }
        if (this.isAPIInbox) {
          return this.$t('CONVERSATION.FOOTER.MESSAGING_RESTRICTED_API');
        }
        return this.$t('CONVERSATION.FOOTER.MESSAGING_RESTRICTED');
      }
      return this.isPrivate
        ? this.$t('CONVERSATION.FOOTER.PRIVATE_MSG_INPUT')
        : this.$t('CONVERSATION.FOOTER.MSG_INPUT');
    },
    isMessageLengthReachingThreshold() {
      return this.message.length > this.maxLength - 50;
    },
    charactersRemaining() {
      return this.maxLength - this.message.length;
    },
    isReplyButtonDisabled() {
      if (this.isFirstSendInFlight) return true;
      if (this.isCommunicationCallReplyAction) return true;
      if (this.isEditorDisabled) return true;
      if (this.isATwitterInbox) return true;
      if (this.hasAttachments) return false;

      return (
        this.isMessageEmpty ||
        this.isEditingMessageUnchanged ||
        this.message.length === 0 ||
        this.message.length > this.maxLength
      );
    },
    isEditingMessage() {
      return !!this.editingMessage?.id;
    },
    isEditingMessageUnchanged() {
      if (!this.isEditingMessage) return false;

      return (
        trimContent(this.message || '') ===
        trimContent(this.editingMessage.content || '')
      );
    },
    sender() {
      return {
        name: this.currentUser.name,
        thumbnail: this.currentUser.avatar_url,
      };
    },
    conversationType() {
      const { additional_attributes: additionalAttributes } = this.currentChat;
      const type = additionalAttributes ? additionalAttributes.type : '';
      return type || '';
    },
    maxLength() {
      if (this.isPrivate) {
        return MESSAGE_MAX_LENGTH.GENERAL;
      }
      if (this.isAFacebookInbox) {
        return MESSAGE_MAX_LENGTH.FACEBOOK;
      }
      if (this.isAnInstagramChannel) {
        return MESSAGE_MAX_LENGTH.INSTAGRAM;
      }
      if (this.isATelegramChannel) {
        return MESSAGE_MAX_LENGTH.TELEGRAM;
      }
      if (this.isATiktokChannel) {
        return MESSAGE_MAX_LENGTH.TIKTOK;
      }
      if (this.isATwilioWhatsAppChannel) {
        return MESSAGE_MAX_LENGTH.TWILIO_WHATSAPP;
      }
      if (this.isAWhatsAppCloudChannel) {
        return MESSAGE_MAX_LENGTH.WHATSAPP_CLOUD;
      }
      if (this.isASmsInbox) {
        return MESSAGE_MAX_LENGTH.TWILIO_SMS;
      }
      if (this.isAnEmailChannel) {
        return MESSAGE_MAX_LENGTH.EMAIL;
      }
      if (this.isATwilioSMSChannel) {
        return MESSAGE_MAX_LENGTH.TWILIO_SMS;
      }
      if (this.isAWhatsAppChannel) {
        return MESSAGE_MAX_LENGTH.WHATSAPP_CLOUD;
      }
      return MESSAGE_MAX_LENGTH.GENERAL;
    },
    canUploadAttachmentToTiktok() {
      if (!this.isATiktokChannel) return true;

      return (
        this.currentChat?.additional_attributes?.tiktok_capabilities
          ?.image_send !== false
      );
    },
    showFileUpload() {
      if (this.isCommunicationCallReplyAction) return false;
      if (this.isEditingMessage) return false;

      return (
        this.isAWebWidgetInbox ||
        this.isAFacebookInbox ||
        this.isAWhatsAppChannel ||
        this.isAPIInbox ||
        this.isAnEmailChannel ||
        this.isASmsInbox ||
        this.isATelegramChannel ||
        this.isATelegramPersonalChannel ||
        this.isAVkCommunityChannel ||
        this.isALineChannel ||
        this.isAnInstagramChannel ||
        (this.isATiktokChannel && this.canUploadAttachmentToTiktok)
      );
    },
    isCommunicationVoiceReplyAction() {
      return (
        !this.isOnPrivateNote &&
        (this.usesReplyChannels || this.isCommunicationThreadConversation
          ? isCommunicationVoiceChannel(this.activeReplyChannel)
          : this.isAVoiceChannel)
      );
    },
    isTelegramGroupConversation() {
      const attrs = this.currentChat?.additional_attributes || {};
      if (attrs.is_group === true) return true;
      if (['group', 'supergroup', 'channel'].includes(attrs.chat_type)) {
        return true;
      }
      const rawId = attrs.chat_id || attrs.peer_user_id || '';
      return String(rawId).startsWith('-');
    },
    isDirectWhatsappCallReplyAction() {
      return (
        !this.isCommunicationThreadConversation &&
        !this.isOnPrivateNote &&
        this.selectedDirectReplyAction === COMMUNICATION_CHANNEL_ACTIONS.CALL &&
        (this.isAWhatsAppCloudChannel ||
          (this.isATelegramPersonalChannel &&
            !this.isTelegramGroupConversation)) &&
        Boolean(this.inbox?.calling_enabled)
      );
    },
    isCommunicationCallReplyAction() {
      return (
        !this.isOnPrivateNote &&
        (this.usesReplyChannels || this.isCommunicationThreadConversation
          ? isCommunicationCallChannel(this.activeReplyChannel)
          : this.isAVoiceChannel || this.isDirectWhatsappCallReplyAction)
      );
    },
    replyButtonLabel() {
      if (this.isCommunicationCallReplyAction) {
        return this.$t('CONVERSATION.COMMUNICATION_THREAD.CALL_ACTION');
      }

      const keyLabel = this.isEditorHotKeyEnabled('cmd_enter')
        ? `(${this.shortcutKey})`
        : '(↵)';

      let sendMessageText = this.isEditingMessage
        ? this.$t('CONVERSATION.UPDATE_MESSAGE')
        : this.$t('CONVERSATION.REPLYBOX.SEND');
      if (this.isPrivate) {
        sendMessageText = this.$t('CONVERSATION.REPLYBOX.CREATE');
      }
      return `${sendMessageText} ${keyLabel}`;
    },
    replyBoxClass() {
      return {
        'is-private': this.isPrivate,
        'is-focused': this.isFocused || this.hasAttachments,
      };
    },
    hasAttachments() {
      return this.attachedFiles.length;
    },
    showAudioRecorder() {
      return !this.isOnPrivateNote && this.showFileUpload;
    },
    showAudioRecorderEditor() {
      return this.showAudioRecorder && this.isRecordingAudio;
    },
    isOnPrivateNote() {
      return this.replyType === REPLY_EDITOR_MODES.NOTE;
    },
    isOnExpandedLayout() {
      const {
        LAYOUT_TYPES: { CONDENSED },
      } = wootConstants;
      const { conversation_display_type: conversationDisplayType = CONDENSED } =
        this.uiSettings;
      return conversationDisplayType !== CONDENSED;
    },
    isMessageEmpty() {
      if (!this.message) {
        return true;
      }
      return !this.message.trim().replace(/\n/g, '').length;
    },
    showReplyHead() {
      return !this.isOnPrivateNote && this.isAnEmailChannel;
    },
    enableMultipleFileUpload() {
      return (
        this.isAnEmailChannel ||
        this.isAWebWidgetInbox ||
        this.isAPIInbox ||
        this.isAWhatsAppChannel ||
        this.isATelegramChannel
      );
    },
    isSignatureEnabledForInbox() {
      return !this.isPrivate && this.sendWithSignature;
    },
    isSignatureAvailable() {
      return !!this.messageSignature;
    },
    sendWithSignature() {
      return this.isAnEmailChannel
        ? this.fetchSignatureFlagFromUISettings(this.channelType)
        : false;
    },
    conversationId() {
      // A draft has no conversation: no request may carry its screen id.
      if (this.isDraft) return null;
      if (this.isAlternativeReply) {
        return this.activeReplyChannel?.conversation_id || null;
      }
      if (!this.isCommunicationThreadConversation) {
        return this.currentChat.id;
      }
      if (this.activeReplyChannel) {
        return isUnlinkedCommunicationChannel(this.activeReplyChannel)
          ? null
          : this.activeReplyChannel.conversation_id || null;
      }
      return (
        this.currentChat?.active_reply_channel_conversation_id ||
        this.currentChat?.conversation_ids?.[0] ||
        this.currentChat.id
      );
    },
    conversationIdByRoute() {
      return this.currentChat.id;
    },
    editorStateId() {
      return `draft-${this.conversationIdByRoute}-${this.replyType}`;
    },
    audioRecordFormat() {
      if (
        this.isAWhatsAppChannel ||
        this.isATelegramChannel ||
        this.isATelegramPersonalChannel
      ) {
        return AUDIO_FORMATS.MP3;
      }
      if (this.isAPIInbox) {
        return AUDIO_FORMATS.MP3;
      }
      return AUDIO_FORMATS.WAV;
    },
    messageVariables() {
      const variables = getMessageVariables({
        conversation: this.currentChat,
        contact: this.currentContact,
        inbox: this.inbox,
      });
      return variables;
    },
    isQuotedEmailReplyEnabled() {
      return this.isFeatureEnabledonAccount(
        this.accountId,
        FEATURE_FLAGS.QUOTED_EMAIL_REPLY
      );
    },
    quotedReplyPreference() {
      if (!this.isAnEmailChannel || !this.isQuotedEmailReplyEnabled) {
        return false;
      }

      return !!this.fetchQuotedReplyFlagFromUISettings(this.channelType);
    },
    lastEmailWithQuotedContent() {
      if (!this.isAnEmailChannel) {
        return null;
      }

      const lastEmail = this.lastEmail;
      if (!lastEmail || lastEmail.private) {
        return null;
      }

      return lastEmail;
    },
    quotedEmailText() {
      return extractQuotedEmailText(this.lastEmailWithQuotedContent);
    },
    quotedEmailPreviewText() {
      return truncatePreviewText(this.quotedEmailText, 80);
    },
    shouldShowQuotedReplyToggle() {
      return (
        this.isAnEmailChannel &&
        !this.isOnPrivateNote &&
        this.isQuotedEmailReplyEnabled
      );
    },
    shouldShowQuotedPreview() {
      return (
        this.shouldShowQuotedReplyToggle &&
        this.quotedReplyPreference &&
        !!this.quotedEmailText
      );
    },
    isDefaultEditorMode() {
      return !this.showAudioRecorderEditor && !this.isCopilotPanelOpen;
    },
    // The AI panel takes the place of the editor: a suggestion is being
    // prepared or shown as a draft, or the run left only actions (no text for
    // the patient) and they wait for the manager
    isCopilotPanelOpen() {
      return this.copilot.isActive.value || this.copilot.isActionsOnly.value;
    },
    // «ИИ считает, что ответ не нужен» / «Нужен сотрудник» / «ИИ не смог…»:
    // information above the reply box, never text for the editor.
    showSuggestionNotice() {
      return (
        this.copilot.suggestionPhase.value === REPLY_SUGGESTION_PHASE.NOTICE &&
        Boolean(this.copilot.suggestionNotice.value)
      );
    },
    isEditorDisabled() {
      if (this.isCommunicationCallReplyAction) return false;

      if (this.isUnavailableThreadReply && !this.isOnPrivateNote) return true;

      if (
        this.isAlternativeReply &&
        !this.isOnPrivateNote &&
        !this.selectedChannelCanSendText
      )
        return true;

      return (
        (this.isAWhatsAppChannel ||
          this.isDraftOfficialWhatsApp ||
          this.isAPIInbox) &&
        !this.isOnPrivateNote &&
        !this.selectedChannelCanSendText
      );
    },
    // A WhatsApp conversation (Cloud or Twilio) whose 24-hour window is closed:
    // free text is blocked and a conversation can only be started with a
    // template. The reply area then says so instead of showing an empty editor.
    isWhatsappTemplateOnly() {
      return (
        (this.isAWhatsAppChannel || this.isDraftOfficialWhatsApp) &&
        this.isEditorDisabled &&
        !this.isEditingMessage
      );
    },
    blockedReplyReason() {
      if (this.isUnavailableThreadReply) return 'no_channel';
      if (
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        isCommunicationCallChannel(this.activeReplyChannel)
      )
        return 'call';
      if (!this.needsAlternativeReply) return null;
      const sourceInbox = this.$store.getters['inboxes/getInbox'](
        this.currentChat?.inbox_id
      );
      if (
        sourceInbox?.channel_type === 'Channel::Voice' ||
        this.currentChat?.additional_attributes?.telephony_provider ||
        (this.currentChat?.inbox_id && !sourceInbox?.id)
      )
        return 'call';
      return this.communicationChannels.length || this.alternativeLoading
        ? null
        : 'no_channel';
    },
    blockedReplyMessage() {
      return this.$t(
        `CONVERSATION.REPLY_BLOCKED.${this.blockedReplyReason === 'call' ? 'CALL' : 'NO_CHANNEL'}`
      );
    },
  },
  watch: {
    currentChat(conversation, oldConversation) {
      if (
        conversation?.id !== oldConversation?.id ||
        conversation?.can_reply !== oldConversation?.can_reply
      ) {
        this.fetchAlternativeChannels();
      }
      this.syncSelectedReplyChannel(conversation);
      const canReply = this.selectedChannelCanReply;
      if (oldConversation && oldConversation.id !== conversation.id) {
        this.selectedDirectReplyAction = COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
        // Only update email fields when switching to a completely different conversation (by ID)
        // This prevents overwriting user input (e.g., CC/BCC fields) when performing actions
        // like self-assign or other updates that do not actually change the conversation context
        this.setCCAndToEmailsFromLastChat();
        // Forget the previous chat's suggestion locally (a running server
        // suggestion is not cancelled) and bring back this chat's one.
        this.syncCopilotSuggestion();
      }

      if (this.isOnPrivateNote) {
        return;
      }

      if (
        canReply ||
        this.isAlternativeReply ||
        this.isUnavailableThreadReply ||
        this.isAWhatsAppChannel ||
        this.isDraftOfficialWhatsApp ||
        this.isAPIInbox ||
        this.isAVoiceChannel
      ) {
        this.replyType = REPLY_EDITOR_MODES.REPLY;
      } else {
        this.replyType = REPLY_EDITOR_MODES.NOTE;
      }

      this.fetchAndSetReplyTo();
    },
    // When moving from one conversation to another, the store may not have the
    // list of all the messages. A fetch is subsequently made to get the messages.
    // This watcher handles two main cases:
    // 1. When switching conversations and messages are fetched/updated, ensures CC/BCC fields are set from the latest OUTGOING/INCOMING email (not activity/private messages).
    // 2. Fixes and issue where CC/BCC fields could be reset/lost after assignment/activity actions or message mutations that did not represent a true email context change.
    lastEmail: {
      handler(lastEmail) {
        if (!lastEmail) return;
        this.setCCAndToEmailsFromLastChat();
      },
      deep: true,
    },
    conversationIdByRoute(conversationId, oldConversationId) {
      if (conversationId !== oldConversationId) {
        this.selectedDirectReplyAction = COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
        if (this.isPromotedFrom(oldConversationId)) {
          // The first message made the dialog: it is the same screen, so what is typed stays and the draft's stored text goes.
          this.discardStoredDraftOf(oldConversationId);
          return;
        }
        this.setToDraft(oldConversationId, this.replyType);
        this.getFromDraft();
        this.resetRecorderAndClearAttachments();
      }
    },
    selectedReplyConversationId(channelKey) {
      if (this.replyChannelState) this.replyChannelState.key = channelKey;
      this.syncReplyModeWithSelectedChannel();
      this.setCCAndToEmailsFromLastChat();
      this.fetchAndSetReplyTo();
    },
    message() {
      if (this.isEditingMessage) {
        return;
      }

      // Autosave the current message draft.
      this.doAutoSaveDraft();
    },
    replyType(updatedReplyType, oldReplyType) {
      this.setToDraft(this.conversationIdByRoute, oldReplyType);
      this.getFromDraft();
    },
  },

  mounted() {
    this.fetchAlternativeChannels();
    this.syncSelectedReplyChannel();
    this.syncCopilotSuggestion();
    this.getFromDraft();
    // Don't use the keyboard listener mixin here as the events here are supposed to be
    // working even if the editor is focussed.
    document.addEventListener('paste', this.onPaste);
    document.addEventListener('keydown', this.handleKeyEvents);
    this.setCCAndToEmailsFromLastChat();
    window.addEventListener(
      STALE_CHUNK_REFRESH_EVENT,
      this.flushDraftBeforeStaleChunkRefresh
    );
    this.doAutoSaveDraft = debounce(
      () => {
        this.saveDraft(this.conversationIdByRoute, this.replyType);
      },
      500,
      true
    );

    this.fetchAndSetReplyTo();
    emitter.on(BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE, this.onReplyToMessage);
    emitter.on(BUS_EVENTS.TOGGLE_EDIT_MESSAGE, this.onEditMessage);

    // A hacky fix to solve the drag and drop
    // Is showing on top of new conversation modal drag and drop
    // TODO need to find a better solution
    emitter.on(
      BUS_EVENTS.NEW_CONVERSATION_MODAL,
      this.onNewConversationModalActive
    );
    emitter.on(BUS_EVENTS.INSERT_INTO_NORMAL_EDITOR, this.addIntoEditor);
    emitter.on(CMD_AI_ASSIST, this.executeCopilotAction);
  },
  unmounted() {
    window.removeEventListener(
      STALE_CHUNK_REFRESH_EVENT,
      this.flushDraftBeforeStaleChunkRefresh
    );
    document.removeEventListener('paste', this.onPaste);
    document.removeEventListener('keydown', this.handleKeyEvents);
    emitter.off(BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE, this.onReplyToMessage);
    emitter.off(BUS_EVENTS.TOGGLE_EDIT_MESSAGE, this.onEditMessage);
    emitter.off(BUS_EVENTS.INSERT_INTO_NORMAL_EDITOR, this.addIntoEditor);
    emitter.off(
      BUS_EVENTS.NEW_CONVERSATION_MODAL,
      this.onNewConversationModalActive
    );
    emitter.off(CMD_AI_ASSIST, this.executeCopilotAction);
  },
  methods: {
    async fetchAlternativeChannels() {
      const chatId = this.currentChat?.id;
      this.alternativeRequestId += 1;
      const requestId = this.alternativeRequestId;
      const contactId =
        this.currentChat?.contact_id || this.currentChat?.meta?.sender?.id;
      this.alternativeChannels = [];
      this.alternativeChatId = chatId;
      if (!this.needsAlternativeReply || !contactId) return;
      this.alternativeLoading = true;
      try {
        const { data } = await PersonDialogApi.show(contactId, {
          includeReplyChannels: true,
        });
        if (
          this.alternativeChatId !== chatId ||
          this.alternativeRequestId !== requestId
        )
          return;
        this.alternativeChannels = data.channels || [];
        this.syncSelectedReplyChannel();
        this.syncReplyModeWithSelectedChannel();
      } catch {
        // The existing conversation stays visible if the contact dialog cannot be loaded.
      } finally {
        if (
          this.alternativeChatId === chatId &&
          this.alternativeRequestId === requestId
        ) {
          this.alternativeLoading = false;
        }
      }
    },
    syncCopilotSuggestion() {
      this.copilot.detach();
      // A person with no dialog has no conversation to prepare a suggestion for.
      if (this.isDraft) return;
      this.copilot.restoreForConversation();
    },
    isPromotedFrom(previousChatId) {
      return String(previousChatId).startsWith('draft-') && !this.isDraft;
    },
    discardStoredDraftOf(previousChatId) {
      Object.values(REPLY_EDITOR_MODES).forEach(mode => {
        this.$store.dispatch('draftMessages/delete', {
          key: this.getDraftKey(previousChatId, mode),
        });
      });
    },
    syncSelectedReplyChannel(conversation = this.currentChat) {
      if (
        !conversation?.is_communication_thread &&
        !conversation?.is_draft &&
        !this.isAlternativeReply
      ) {
        this.selectedReplyConversationId = null;
        return;
      }

      this.selectedDirectReplyAction = COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
      // Nothing is chosen yet: the channel the dialog was opened from (the card lists the channels of the person), else the
      // channel of the last activity.
      const channelChat = this.isAlternativeReply
        ? { channels: this.communicationChannels }
        : conversation;
      const currentChannel = this.selectedReplyConversationId
        ? getCommunicationReplyChannel(
            channelChat,
            this.selectedReplyConversationId
          )
        : this.requestedReplyChannel(channelChat);
      const nextChannel =
        currentChannel || getCommunicationReplyChannel(channelChat);
      this.selectedReplyConversationId =
        nextChannel?.channel_key || nextChannel?.conversation_id || null;
    },
    requestedReplyChannel(conversation) {
      const inboxId = this.$route?.query?.[REPLY_INBOX_QUERY];
      if (!inboxId) return null;

      return (
        getCommunicationReplyChannels(conversation?.channels || []).find(
          channel => String(channel.inbox_id) === String(inboxId)
        ) || null
      );
    },
    syncReplyModeWithSelectedChannel() {
      if (this.isOnPrivateNote) {
        return;
      }

      if (
        this.selectedChannelCanReply ||
        this.isAlternativeReply ||
        this.isUnavailableThreadReply ||
        this.isAWhatsAppChannel ||
        this.isDraftOfficialWhatsApp ||
        this.isAPIInbox ||
        this.isAVoiceChannel
      ) {
        this.replyType = REPLY_EDITOR_MODES.REPLY;
      } else {
        this.replyType = REPLY_EDITOR_MODES.NOTE;
      }
    },
    selectReplyChannel(channelKey) {
      this.selectedReplyConversationId = channelKey;
    },
    selectDirectReplyAction(action) {
      this.selectedDirectReplyAction =
        action || COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
    },
    decorateMessagePayload(messagePayload) {
      if (this.isAlternativeReply && !this.isOnPrivateNote) {
        return decoratePayloadWithCommunicationThread(
          messagePayload,
          {
            is_communication_thread: true,
            is_draft: true,
            person_contact_id:
              this.currentChat?.contact_id ||
              this.currentChat?.meta?.sender?.id,
            channels: this.communicationChannels,
          },
          this.selectedReplyConversationId
        );
      }
      return decoratePayloadWithCommunicationThread(
        messagePayload,
        this.currentChat,
        this.selectedReplyConversationId
      );
    },
    getDraftKey(
      conversationId = this.conversationIdByRoute,
      replyType = this.replyType
    ) {
      return `draft-${conversationId}-${replyType}`;
    },
    getCopilotAcceptedMessage(replyType = this.replyType) {
      const key = this.getDraftKey(this.conversationIdByRoute, replyType);
      return this.copilotAcceptedMessages[key] || '';
    },
    getCopilotAcceptedMeta(replyType = this.replyType) {
      const key = this.getDraftKey(this.conversationIdByRoute, replyType);
      return this.copilotAcceptedMeta?.[key] || null;
    },
    setCopilotAcceptedMessage(
      message,
      replyType = this.replyType,
      meta = null
    ) {
      const key = this.getDraftKey(this.conversationIdByRoute, replyType);
      this.copilotAcceptedMessages[key] = trimContent(
        message || '',
        this.maxLength
      );
      if (meta) {
        this.copilotAcceptedMeta[key] = meta;
      } else {
        delete this.copilotAcceptedMeta[key];
      }
    },
    clearCopilotAcceptedMessage(replyType = this.replyType) {
      const key = this.getDraftKey(this.conversationIdByRoute, replyType);
      delete this.copilotAcceptedMessages[key];
      delete this.copilotAcceptedMeta[key];
      this.copilot.pruneResolvedActions?.();
    },
    handleInsert(article) {
      const { url, title } = article;
      // Removing empty lines from the title
      const lines = title.split('\n');
      const nonEmptyLines = lines.filter(line => line.trim() !== '');
      const filteredMarkdown = nonEmptyLines.join(' ');
      emitter.emit(
        BUS_EVENTS.INSERT_INTO_RICH_EDITOR,
        `[${filteredMarkdown}](${url})`
      );

      useTrack(CONVERSATION_EVENTS.INSERT_ARTICLE_LINK);
    },
    toggleQuotedReply() {
      if (!this.isAnEmailChannel) {
        return;
      }

      const nextValue = !this.quotedReplyPreference;
      this.setQuotedReplyFlagForInbox(this.channelType, nextValue);
    },
    shouldIncludeQuotedEmail() {
      return (
        this.isQuotedEmailReplyEnabled &&
        this.quotedReplyPreference &&
        this.shouldShowQuotedReplyToggle &&
        !!this.quotedEmailText
      );
    },
    getMessageWithQuotedEmailText(message) {
      if (!this.shouldIncludeQuotedEmail()) {
        return message;
      }

      const quotedText = this.quotedEmailText || '';
      const header = buildQuotedEmailHeader(
        this.lastEmailWithQuotedContent,
        this.currentContact,
        this.inbox
      );

      return appendQuotedTextToMessage(message, quotedText, header);
    },
    resetRecorderAndClearAttachments() {
      // Reset audio recorder UI state
      this.resetAudioRecorderInput();
      // Reset attached files
      this.attachedFiles = [];
    },
    draftContext(
      conversationId = this.conversationIdByRoute,
      replyType = this.replyType
    ) {
      return {
        accountId: this.accountId,
        userId: this.currentUser?.id,
        conversationId,
        replyType,
      };
    },
    ownsDraftContext(context) {
      if (!context) return false;
      const expected = this.draftContext();
      return Object.keys(expected).every(
        key =>
          expected[key] != null &&
          String(context[key]) === String(expected[key])
      );
    },
    saveDraft(conversationId, replyType) {
      if (this.isEditingMessage) return;
      if (this.message || this.message === '') {
        const key = this.getDraftKey(conversationId, replyType);
        const draftToSave = trimContent(this.message || '', this.maxLength);
        const meta = this.copilotAcceptedMeta[key];
        const requestId =
          meta?.action === 'reply_suggestion' && meta?.suggestionRequestId;
        const aiIdentity =
          draftToSave && replyType === REPLY_EDITOR_MODES.REPLY && requestId
            ? { suggestionRequestId: requestId }
            : null;

        this.$store.dispatch('draftMessages/set', {
          key,
          message: draftToSave,
          context: this.draftContext(conversationId, replyType),
          aiIdentity,
        });
      }
    },
    flushDraftBeforeStaleChunkRefresh() {
      if (this.isEditingMessage) return;
      this.saveDraft(this.conversationIdByRoute, this.replyType);
    },
    setToDraft(conversationId, replyType) {
      this.saveDraft(conversationId, replyType);
      this.message = '';
    },
    getFromDraft() {
      if (this.isEditingMessage || !this.conversationIdByRoute) return;
      const key = this.getDraftKey();
      const record = this.$store.getters['draftMessages/getRecord']?.(key) || {
        message: this.$store.getters['draftMessages/get'](key) || '',
      };
      const owned = this.ownsDraftContext(record.context);
      this.clearCopilotAcceptedMessage();
      if (record.context && !owned) {
        this.message = '';
        return;
      }
      this.message = this.toggleSignatureForDraft(record.message || '');
      if (
        owned &&
        this.replyType === REPLY_EDITOR_MODES.REPLY &&
        record.message &&
        typeof record.aiIdentity?.suggestionRequestId === 'string' &&
        record.aiIdentity.suggestionRequestId
      ) {
        this.copilotAcceptedMeta[key] = {
          action: 'reply_suggestion',
          suggestionRequestId: record.aiIdentity.suggestionRequestId,
          conversationId: this.conversationId,
        };
      }
    },
    toggleSignatureForDraft(message) {
      if (this.isPrivate) {
        return message;
      }

      // Even when editor is disabled (e.g. WhatsApp/API can't reply), we must
      // still normalize stale signatures out of drafts when signature is off.
      if (this.isEditorDisabled && this.sendWithSignature) {
        return message;
      }

      const effectiveChannelType = getEffectiveChannelType(
        this.channelType,
        this.inbox?.medium || ''
      );

      return this.sendWithSignature
        ? appendSignature(message, this.messageSignature, effectiveChannelType)
        : removeSignature(message, this.messageSignature, effectiveChannelType);
    },
    removeFromDraft() {
      if (this.conversationIdByRoute) {
        const key = this.getDraftKey();
        this.$store.dispatch('draftMessages/delete', { key });
      }
    },
    getElementToBind() {
      return this.replyEditor;
    },
    getKeyboardEvents() {
      return {
        Escape: {
          action: event => {
            // Esc closes the emoji picker first; only a bare Esc then cancels
            // the AI suggestion
            if (this.showEmojiPicker) {
              this.hideEmojiPicker();
              return;
            }
            this.cancelCopilotOnEscape(event);
          },
          allowOnFocusedInput: true,
        },
        '$mod+KeyK': {
          action: e => {
            e.preventDefault();
            const ninja = document.querySelector('ninja-keys');
            ninja.open();
          },
          allowOnFocusedInput: true,
        },
        Enter: {
          action: e => {
            // While a suggestion is on screen the editor is hidden: a bare
            // Enter (the panel can hold the focus) must not send its old text
            if (!this.isCopilotPanelOpen && this.isAValidEvent('enter')) {
              this.onSendReply();
              e.preventDefault();
            }
          },
          allowOnFocusedInput: true,
        },
        '$mod+Enter': {
          action: () => {
            if (this.copilot.isActive.value && this.isFocused) {
              // Nothing to insert while a suggestion is still generating
              if (this.copilot.canAccept.value) this.onSubmitCopilotReply();
            } else if (
              !this.isCopilotPanelOpen &&
              this.isAValidEvent('cmd_enter')
            ) {
              this.onSendReply();
            }
          },
          allowOnFocusedInput: true,
        },
      };
    },
    isAValidEvent(selectedKey) {
      return (
        !this.isCommunicationCallReplyAction &&
        !this.showUserMentions &&
        !this.showMentions &&
        !this.showCannedMenu &&
        !this.showVariablesMenu &&
        this.isFocused &&
        this.isEditorHotKeyEnabled(selectedKey)
      );
    },
    onPaste(e) {
      // Don't handle paste if compose new conversation modal is open
      if (this.newConversationModalActive) return;

      // Don't handle paste if editor is disabled
      if (this.isEditorDisabled) return;

      // Filter valid files (non-zero size)
      Array.from(e.clipboardData.files)
        .filter(file => file.size > 0)
        .filter(file => {
          const isAllowed = isFileTypeAllowedForChannel(file, {
            channelType: this.channelType || this.inbox?.channel_type,
            medium: this.inbox?.medium,
            conversationType: this.conversationType,
            isInstagramChannel: this.isAnInstagramChannel,
            isOnPrivateNote: this.isOnPrivateNote,
          });

          if (!isAllowed) {
            useAlert(
              this.$t('CONVERSATION.FILE_TYPE_NOT_SUPPORTED', {
                fileName: file.name,
              })
            );
          }

          return isAllowed;
        })
        .forEach(file => {
          const { name, type, size } = file;
          this.onFileUpload({ name, type, size, file });
        });
    },
    toggleUserMention(currentMentionState) {
      this.showUserMentions = currentMentionState;
    },
    toggleCannedMenu(value) {
      this.showCannedMenu = value;
    },
    toggleVariablesMenu(value) {
      this.showVariablesMenu = value;
    },
    openWhatsappTemplateModal() {
      if (this.isFirstSendInFlight) return;
      this.showWhatsAppTemplatesModal = true;
    },
    hideWhatsappTemplatesModal() {
      this.showWhatsAppTemplatesModal = false;
    },
    openWhatsappFlowsModal() {
      if (this.isFirstSendInFlight) return;
      this.showWhatsAppFlowsModal = true;
    },
    hideWhatsappFlowsModal() {
      this.showWhatsAppFlowsModal = false;
    },
    openContentTemplateModal() {
      if (this.isFirstSendInFlight) return;
      this.showContentTemplatesModal = true;
    },
    hideContentTemplatesModal() {
      this.showContentTemplatesModal = false;
    },
    async confirmOnSendReply() {
      if (this.isReplyButtonDisabled) {
        return;
      }
      if (!this.showMentions) {
        if (this.isEditingMessage) {
          await this.updateExistingMessage(this.message);
          return;
        }

        const copilotAcceptedMessage = this.getCopilotAcceptedMessage();
        const copilotAcceptedMeta = this.getCopilotAcceptedMeta();
        const isOnWhatsApp =
          this.isATwilioWhatsAppChannel ||
          this.isAWhatsAppCloudChannel ||
          this.is360DialogWhatsAppChannel;
        // Instagram and TikTok do not support sending text and attachments in the same message.
        // For Instagram, combining them causes duplicate messages due to separate echo events per component.
        // For TikTok, the API rejects messages that mix text and media.
        // To handle both cases, text and attachments are always sent as separate messages.
        const isOnInstagram = this.isAnInstagramChannel;
        const isOnTiktok = this.isATiktokChannel;
        if ((isOnWhatsApp || isOnInstagram || isOnTiktok) && !this.isPrivate) {
          this.sendMessageAsMultipleMessages(
            this.message,
            copilotAcceptedMessage,
            copilotAcceptedMeta
          );
        } else {
          const messagePayload = this.getMessagePayload(this.message);
          this.sendMessage(
            messagePayload,
            this.message,
            copilotAcceptedMessage,
            copilotAcceptedMeta
          );
        }

        if (!this.isPrivate) {
          this.clearEmailField();
        }

        this.clearMessage();
        this.hideEmojiPicker();
      }
    },
    sendMessageAsMultipleMessages(
      message,
      copilotAcceptedMessage = '',
      copilotAcceptedMeta = null
    ) {
      const messages = this.getMultipleMessagesPayload(message);
      let copilotTracked = false;
      messages.forEach(messagePayload => {
        const hasText = Boolean(messagePayload.message);
        const includeCopilot = hasText && !copilotTracked;
        if (includeCopilot) copilotTracked = true;
        this.sendMessage(
          messagePayload,
          messagePayload.message || '',
          includeCopilot ? copilotAcceptedMessage : '',
          includeCopilot ? copilotAcceptedMeta : null
        );
      });
    },
    normalizeMessageForCopilotComparison(message, isPrivate = false) {
      let normalizedMessage = message || '';

      if (this.sendWithSignature && this.messageSignature && !isPrivate) {
        const effectiveChannelType = getEffectiveChannelType(
          this.channelType,
          this.inbox?.medium || ''
        );
        normalizedMessage = removeSignature(
          normalizedMessage,
          this.messageSignature,
          effectiveChannelType
        );
      }

      return trimContent(normalizedMessage);
    },
    sendMessageAnalyticsData(
      isPrivate,
      {
        editorMessage = '',
        copilotAcceptedMessage = '',
        copilotAcceptedMeta = null,
        sentMessage = null,
      } = {}
    ) {
      const normalizedAcceptedMessage =
        this.normalizeMessageForCopilotComparison(
          copilotAcceptedMessage,
          isPrivate
        );
      const normalizedEditorMessage = this.normalizeMessageForCopilotComparison(
        editorMessage,
        isPrivate
      );

      if (
        !isPrivate &&
        !normalizedAcceptedMessage &&
        normalizedEditorMessage &&
        this.showSuggestionNotice
      ) {
        this.copilot.dismissNotice?.({
          messageId: sentMessage?.id || null,
          finalText: normalizedEditorMessage,
        });
      }

      if (
        (normalizedAcceptedMessage ||
          copilotAcceptedMeta?.suggestionRequestId) &&
        normalizedEditorMessage
      ) {
        const editedBeforeSend = normalizedAcceptedMessage
          ? normalizedAcceptedMessage !== normalizedEditorMessage
          : null;
        useTrack(CAPTAIN_EVENTS.AI_ASSISTED_MESSAGE_SENT, {
          conversationId: this.conversationIdByRoute,
          channelType: this.channelType,
          editedBeforeSend,
          isPrivate,
        });
        if (typeof TasksAPI?.feedback === 'function') {
          try {
            const feedbackPromise = TasksAPI.feedback({
              conversationId:
                copilotAcceptedMeta?.conversationId ||
                this.conversationId ||
                this.conversationIdByRoute,
              requestId: copilotAcceptedMeta?.requestId || null,
              suggestionRequestId:
                copilotAcceptedMeta?.suggestionRequestId || undefined,
              copilotAction: copilotAcceptedMeta?.action || 'reply_suggestion',
              outcome: 'sent',
              editedBeforeSend,
              followUpCount: copilotAcceptedMeta?.followUpCount || 0,
              messageId: sentMessage?.id || null,
              generatedText: normalizedAcceptedMessage,
              finalText: normalizedEditorMessage,
            });
            if (
              feedbackPromise &&
              typeof feedbackPromise.catch === 'function'
            ) {
              feedbackPromise.catch(() => {});
            }
          } catch {
            // Non-blocking feedback telemetry
          }
        }
      }

      // Analytics data for message signature is enabled or not in channels
      return isPrivate
        ? useTrack(CONVERSATION_EVENTS.SENT_PRIVATE_NOTE)
        : useTrack(CONVERSATION_EVENTS.SENT_MESSAGE, {
            channelType: this.channelType,
            signatureEnabled: this.sendWithSignature,
            hasReplyTo: !!this.inReplyTo?.id,
          });
    },
    async onSendReply() {
      const undefinedVariables = getUndefinedVariablesInMessage({
        message: this.message,
        variables: this.messageVariables,
      });
      if (undefinedVariables.length > 0) {
        const undefinedVariablesCount =
          undefinedVariables.length > 1 ? undefinedVariables.length : 1;
        this.undefinedVariableMessage = this.$t(
          'CONVERSATION.REPLYBOX.UNDEFINED_VARIABLES.MESSAGE',
          {
            undefinedVariablesCount,
            undefinedVariables: undefinedVariables.join(', '),
          }
        );

        const ok = await this.$refs.confirmDialog.showConfirmation();
        if (ok) {
          this.confirmOnSendReply();
        }
      } else {
        this.confirmOnSendReply();
      }
    },
    async sendMessage(
      messagePayload,
      editorMessage = '',
      copilotAcceptedMessage = '',
      copilotAcceptedMeta = null
    ) {
      const payload = this.decorateMessagePayload(messagePayload);
      const normalizedAcceptedMessage =
        this.normalizeMessageForCopilotComparison(
          copilotAcceptedMessage,
          payload.private
        );
      const normalizedEditorMessage = this.normalizeMessageForCopilotComparison(
        editorMessage,
        payload.private
      );
      if (
        (normalizedAcceptedMessage ||
          copilotAcceptedMeta?.suggestionRequestId) &&
        normalizedEditorMessage
      ) {
        payload.contentAttributes = {
          ...payload.contentAttributes,
          copilot: {
            assisted: true,
            edited_before_send: normalizedAcceptedMessage
              ? normalizedAcceptedMessage !== normalizedEditorMessage
              : null,
            action: copilotAcceptedMeta?.action || 'reply_suggestion',
            request_id: copilotAcceptedMeta?.requestId || null,
            suggestion_request_id:
              copilotAcceptedMeta?.suggestionRequestId || null,
            follow_up_count: copilotAcceptedMeta?.followUpCount || 0,
          },
        };
      }
      try {
        const sentMessage = await this.$store.dispatch(
          'createPendingMessageAndSend',
          payload
        );
        if (this.isAlternativeReply && sentMessage?.communication_thread_id) {
          const thread = await this.$store.dispatch('getCommunicationThread', {
            conversationId: sentMessage.communication_thread_id,
          });
          if (thread)
            await this.$store.dispatch('setActiveChat', { data: thread });
        }
        emitter.emit(BUS_EVENTS.MESSAGE_SENT);
        emitter.emit(BUS_EVENTS.SCROLL_TO_MESSAGE, { force: true });
        this.removeFromDraft();
        this.sendMessageAnalyticsData(payload.private, {
          editorMessage,
          copilotAcceptedMessage,
          copilotAcceptedMeta,
          sentMessage,
        });
      } catch (error) {
        const errorMessage =
          personDialogErrorText(error, (key, params) => this.$t(key, params)) ||
          error?.response?.data?.error ||
          this.$t('CONVERSATION.MESSAGE_ERROR');
        useAlert(errorMessage);
      }
    },
    // A call from the empty dialog of a person made the dialog: the draft becomes it.
    onCallInitiated(response) {
      if (!this.isDraft) return;
      this.$store.dispatch('promotePersonDialog', {
        contactId: this.currentChat.person_contact_id,
        communicationThreadId: response?.communication_thread_id,
      });
    },
    async updateExistingMessage(content) {
      try {
        await this.$store.dispatch('updateMessageContent', {
          conversationId:
            this.editingMessage.conversation_id || this.conversationId,
          messageId: this.editingMessage.id,
          content,
        });
        this.finishEditingMessage();
      } catch (error) {
        const errorMessage =
          error?.response?.data?.error ||
          this.$t('CONVERSATION.FAIL_UPDATE_MESSAGE');
        useAlert(errorMessage);
      }
    },
    async onSendWhatsAppReply(messagePayload) {
      if (this.isFirstSendInFlight) return;
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideWhatsappTemplatesModal();
    },
    async onSendWhatsAppFlow(messagePayload) {
      if (this.isFirstSendInFlight) return;
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideWhatsappFlowsModal();
    },
    async onSendContentTemplateReply(messagePayload) {
      if (this.isFirstSendInFlight) return;
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideContentTemplatesModal();
    },
    setReplyMode(mode = REPLY_EDITOR_MODES.REPLY) {
      if (this.isEditingMessage && mode !== REPLY_EDITOR_MODES.REPLY) {
        return;
      }

      // Clear attachments when switching between private note and reply modes
      // This is to prevent from breaking the upload rules
      if (this.attachedFiles.length > 0) this.attachedFiles = [];

      const canReply = this.selectedChannelCanReply;
      this.$store.dispatch('draftMessages/setReplyEditorMode', {
        mode,
      });
      if (
        canReply ||
        this.isAlternativeReply ||
        this.isUnavailableThreadReply ||
        this.isAWhatsAppChannel ||
        this.isDraftOfficialWhatsApp ||
        this.isAPIInbox
      )
        this.replyType = mode;
      if (this.isRecordingAudio) {
        this.toggleAudioRecorder();
      }
    },
    clearEditorSelection() {
      this.updateEditorSelectionWith = '';
    },
    addIntoEditor(content) {
      this.updateEditorSelectionWith = content;
      this.onFocus();
    },
    executeCopilotAction(action, data) {
      this.copilot.execute(action, data);
    },
    clearMessage() {
      this.message = '';
      this.clearCopilotAcceptedMessage();
      if (this.sendWithSignature && !this.isPrivate) {
        // if signature is enabled, append it to the message
        const effectiveChannelType = getEffectiveChannelType(
          this.channelType,
          this.inbox?.medium || ''
        );
        this.message = appendSignature(
          this.message,
          this.messageSignature,
          effectiveChannelType
        );
      }
      this.attachedFiles = [];
      this.isRecordingAudio = false;
      this.resetReplyToMessage();
      this.resetAudioRecorderInput();
    },
    clearEmailField() {
      this.ccEmails = '';
      this.bccEmails = '';
      this.toEmails = '';
    },

    toggleEmojiPicker() {
      this.showEmojiPicker = !this.showEmojiPicker;
    },
    toggleAudioRecorder() {
      this.isRecordingAudio = !this.isRecordingAudio;
      if (!this.isRecordingAudio) {
        this.resetAudioRecorderInput();
      }
    },
    toggleAudioRecorderPlayPause() {
      if (!this.$refs.audioRecorderInput) return;
      if (!this.recordingAudioState) {
        this.$refs.audioRecorderInput.stopRecording();
      } else {
        this.$refs.audioRecorderInput.playPause();
      }
    },
    hideEmojiPicker() {
      if (this.showEmojiPicker) {
        this.toggleEmojiPicker();
      }
    },
    // Esc stops a suggestion that is being prepared and drops a finished one.
    // The key handler lives on the document, so it sees every Esc of the page
    // and acts only on its own:
    // - only an Esc pressed inside the reply box counts. The panel of a draft
    //   and the glow of a run take the focus when they appear, so the focus is
    //   there; an Esc with the focus on the page (it closes the gallery or a
    //   menu) is not ours and can never lose a draft or a run;
    // - not an Esc pressed in a field (the To/CC/BCC inputs use it to leave
    //   the field);
    // - not an Esc that another handler already took (event.defaultPrevented).
    // A reply box that is gone (no element) must not react.
    cancelCopilotOnEscape(event) {
      const root = this.replyEditor;
      if (!root || !this.copilot.isActive.value || event?.defaultPrevented) {
        return;
      }
      const target = event?.target;
      if (!(target instanceof Element) || !root.contains(target)) return;
      if (target.closest('input,textarea,select,[contenteditable="true"]')) {
        return;
      }

      if (this.copilot.canCancel.value) {
        this.copilot.cancelGeneration();
      } else if (this.copilot.canAccept.value) {
        this.copilot.dismiss();
      }
    },
    onTypingOn() {
      this.toggleTyping('on');
    },
    onTypingOff() {
      this.toggleTyping('off');
    },
    onBlur() {
      this.isFocused = false;
      this.saveDraft(this.conversationIdByRoute, this.replyType);
    },
    onFocus() {
      this.isFocused = true;
    },
    onRecordProgressChanged(duration) {
      this.recordingAudioDurationText = duration;
    },
    onFinishRecorder(file) {
      this.recordingAudioState = 'stopped';
      this.hasRecordedAudio = true;
      // Added a new key isRecordedAudio to the file to find it's and recorded audio
      // Because to filter and show only non recorded audio and other attachments
      const autoRecordedFile = {
        ...file,
        isRecordedAudio: true,
      };
      return file && this.onFileUpload(autoRecordedFile);
    },
    toggleTyping(status) {
      const conversationId = this.conversationId;
      const isPrivate = this.isPrivate;

      if (!conversationId) {
        return;
      }

      this.$store.dispatch('conversationTypingStatus/toggleTyping', {
        status,
        conversationId,
        isPrivate,
      });
    },
    attachFile({ blob, file }) {
      const reader = new FileReader();
      reader.readAsDataURL(file.file);
      reader.onloadend = () => {
        this.attachedFiles.push({
          currentChatId: this.currentChat.id,
          resource: blob || file,
          isPrivate: this.isPrivate,
          thumb: reader.result,
          blobSignedId: blob ? blob.signed_id : undefined,
          isRecordedAudio: file?.isRecordedAudio || false,
        });
      };
    },
    removeAttachment(attachments) {
      this.attachedFiles = attachments;
    },
    setReplyToInPayload(payload) {
      if (this.inReplyTo?.id) {
        return {
          ...payload,
          contentAttributes: {
            ...payload.contentAttributes,
            in_reply_to: this.inReplyTo.id,
          },
        };
      }

      return payload;
    },
    setVoiceNoteInPayload(payload, attachments = this.attachedFiles) {
      const hasRecordedAudio = Array.isArray(attachments)
        ? attachments.some(attachment => attachment?.isRecordedAudio)
        : false;

      if (!hasRecordedAudio) {
        return payload;
      }

      return {
        ...payload,
        contentAttributes: {
          ...payload.contentAttributes,
          voice_note: true,
        },
      };
    },
    getMultipleMessagesPayload(message) {
      const multipleMessagePayload = [];
      const hasMessage = !!trimContent(message || '');

      if (this.attachedFiles && this.attachedFiles.length) {
        let caption =
          this.isAnInstagramChannel || this.isATiktokChannel ? '' : message;
        this.attachedFiles.forEach(attachment => {
          const attachedFile = this.globalConfig.directUploadsEnabled
            ? attachment.blobSignedId
            : attachment.resource.file;
          let attachmentPayload = {
            conversationId: this.conversationId,
            files: [attachedFile],
            private: false,
            message: caption,
            sender: this.sender,
          };

          attachmentPayload = this.setReplyToInPayload(attachmentPayload);
          attachmentPayload = this.setVoiceNoteInPayload(attachmentPayload, [
            attachment,
          ]);
          multipleMessagePayload.push(attachmentPayload);
          // For WhatsApp, only the first attachment gets a caption
          if (!this.isAnInstagramChannel) caption = '';
        });
      }

      const hasNoAttachments =
        !this.attachedFiles || !this.attachedFiles.length;
      // For Instagram and TikTok, text must always be sent as a separate message (no captions on attachments).
      // For WhatsApp, we only need a text message if there are no attachments.
      if (
        ((this.isAnInstagramChannel || this.isATiktokChannel) && hasMessage) ||
        (!(this.isAnInstagramChannel || this.isATiktokChannel) &&
          hasNoAttachments &&
          hasMessage)
      ) {
        let messagePayload = {
          conversationId: this.conversationId,
          message,
          private: false,
          sender: this.sender,
        };

        messagePayload = this.setReplyToInPayload(messagePayload);

        multipleMessagePayload.push(messagePayload);
      }

      return multipleMessagePayload;
    },
    getMessagePayload(message) {
      const messageWithQuote = this.getMessageWithQuotedEmailText(message);

      let messagePayload = {
        conversationId: this.conversationId,
        message: messageWithQuote,
        private: this.isPrivate,
        sender: this.sender,
      };
      messagePayload = this.setReplyToInPayload(messagePayload);
      messagePayload = this.setVoiceNoteInPayload(messagePayload);

      if (this.attachedFiles && this.attachedFiles.length) {
        messagePayload.files = [];
        this.attachedFiles.forEach(attachment => {
          if (this.globalConfig.directUploadsEnabled) {
            messagePayload.files.push(attachment.blobSignedId);
          } else {
            messagePayload.files.push(attachment.resource.file);
          }
        });
      }

      if (this.ccEmails && !this.isOnPrivateNote) {
        messagePayload.ccEmails = this.ccEmails;
      }

      if (this.bccEmails && !this.isOnPrivateNote) {
        messagePayload.bccEmails = this.bccEmails;
      }

      if (this.toEmails && !this.isOnPrivateNote) {
        messagePayload.toEmails = this.toEmails;
      }
      return messagePayload;
    },
    setCcEmails(value) {
      this.bccEmails = value.bccEmails;
      this.ccEmails = value.ccEmails;
    },
    setCCAndToEmailsFromLastChat() {
      if (!this.inbox) return;

      const conversationContact = this.currentChat?.meta?.sender?.email || '';
      const { email: inboxEmail, forward_to_email: forwardToEmail } =
        this.inbox;

      const { cc, bcc, to } = getRecipients(
        this.lastEmail,
        conversationContact,
        inboxEmail,
        forwardToEmail
      );

      this.toEmails = to.join(', ');
      this.ccEmails = cc.join(', ');
      this.bccEmails = bcc.join(', ');
    },
    fetchAndSetReplyTo() {
      const replyStorageKey = LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO;
      const replyToMessageId = LocalStorage.getFromJsonStore(
        replyStorageKey,
        this.conversationId
      );

      this.inReplyTo = this.currentChat?.messages?.find(message => {
        if (message.id === replyToMessageId) {
          return true;
        }
        return false;
      });
    },
    onReplyToMessage() {
      if (this.isEditingMessage) {
        return;
      }

      this.fetchAndSetReplyTo();
      if (this.inReplyTo) {
        this.$nextTick(() => {
          const pos = this.isSignatureEnabledForInbox ? 'start' : 'end';
          this.messageEditor?.focusEditorInputField(pos);
        });
      }
    },
    resetReplyToMessage() {
      const replyStorageKey = LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO;
      LocalStorage.deleteFromJsonStore(replyStorageKey, this.conversationId);
      emitter.emit(BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE);
    },
    onEditMessage(message) {
      if (!message?.id) {
        this.cancelEditMessage();
        return;
      }

      const startEditing = () => {
        this.saveDraft(this.conversationIdByRoute, this.replyType);
        if (this.inReplyTo?.id) {
          this.resetReplyToMessage();
        }

        this.resetAudioRecorderInput();
        this.hideEmojiPicker();
        this.clearCopilotAcceptedMessage();
        this.attachedFiles = [];
        this.editingMessage = message;
        this.message = message.content || '';

        this.$nextTick(() => {
          this.messageEditor?.focusEditorInputField('end');
        });
      };

      if (this.replyType !== REPLY_EDITOR_MODES.REPLY) {
        this.setReplyMode(REPLY_EDITOR_MODES.REPLY);
        this.$nextTick(startEditing);
        return;
      }

      startEditing();
    },
    finishEditingMessage() {
      this.editingMessage = null;
      this.getFromDraft();
      this.hideEmojiPicker();
      this.$emit('update:popOutReplyBox', false);
    },
    cancelEditMessage() {
      if (!this.isEditingMessage) return;

      this.finishEditingMessage();
    },
    onNewConversationModalActive(isActive) {
      // Issue is if the new conversation modal is open and we drag and drop the file
      // then the file is not getting attached to the new conversation modal
      // and it is getting attached to the current conversation reply box
      // so to fix this we are removing the drag and drop event listener from the current conversation reply box
      // When new conversation modal is open
      this.newConversationModalActive = isActive;
    },
    resetAudioRecorderInput() {
      this.recordingAudioDurationText = '00:00';
      this.isRecordingAudio = false;
      this.recordingAudioState = '';
      this.hasRecordedAudio = false;
      // Only clear the recorded audio when we click toggle button.
      this.attachedFiles = this.attachedFiles.filter(
        file => !file?.isRecordedAudio
      );
    },
    toggleEditorSize() {
      this.$emit('toggleEditorSize');
      this.$nextTick(() => this.messageEditor?.focusEditorInputField());
    },
    onSubmitCopilotReply() {
      if (!this.copilot.canAccept.value) return;
      const acceptedMessage = this.copilot.accept();
      const acceptedMeta = this.copilot.lastAcceptedMeta?.value || null;
      this.message = acceptedMessage;
      this.setCopilotAcceptedMessage(
        acceptedMessage,
        this.replyType,
        acceptedMeta
      );
      this.saveDraft(this.conversationIdByRoute, this.replyType);
    },
  },
};
</script>

<template>
  <ReplyBoxBanner :message="message" :is-on-private-note="isOnPrivateNote" />
  <Banner
    v-if="blockedReplyReason"
    color-scheme="alert"
    class="mx-2 mb-2 rounded-lg"
    :banner-message="blockedReplyMessage"
    :has-action-button="blockedReplyReason === 'no_channel'"
    :action-button-label="$t('EDIT_CONTACT.BUTTON_LABEL')"
    @primary-action="showContactEditModal = true"
  />
  <CopilotSuggestionNotice
    v-if="showSuggestionNotice"
    :notice="copilot.suggestionNotice.value"
    :stale="copilot.suggestionStale.value"
    @dismiss="copilot.dismissNotice"
    @retry="copilot.retrySuggestion"
  />
  <div ref="replyEditor" class="reply-box" :class="replyBoxClass">
    <ReplyTopPanel
      :mode="replyType"
      :conversation-id="conversationId"
      :is-reply-restricted="isReplyRestricted"
      :disabled="
        (copilot.isActive.value && copilot.isButtonDisabled.value) ||
        showAudioRecorderEditor
      "
      :is-editor-disabled="isEditorDisabled"
      :show-copilot-actions="!isDraft"
      :is-message-length-reaching-threshold="isMessageLengthReachingThreshold"
      :characters-remaining="charactersRemaining"
      :editor-content="message"
      @set-reply-mode="setReplyMode"
      @toggle-editor-size="toggleEditorSize"
      @toggle-copilot="copilot.toggleEditor"
      @execute-copilot-action="executeCopilotAction"
    />
    <Transition
      mode="out-in"
      enter-active-class="transition-all duration-300 ease-out"
      enter-from-class="opacity-0 translate-y-2 scale-[0.98]"
      enter-to-class="opacity-100 translate-y-0 scale-100"
      leave-active-class="transition-all duration-200 ease-in"
      leave-from-class="opacity-100 translate-y-0 scale-100"
      leave-to-class="opacity-0 translate-y-2 scale-[0.98]"
    >
      <div :key="copilot.editorTransitionKey.value" class="reply-box__top">
        <div
          v-if="isEditingMessage"
          class="mb-2 flex items-center justify-between rounded-lg bg-n-alpha-2 px-3 py-2 text-sm text-n-slate-12"
        >
          <span>{{ $t('CONVERSATION.EDITING_MESSAGE') }}</span>
          <button
            type="button"
            class="text-xs font-medium text-n-slate-11 hover:text-n-slate-12"
            @click="cancelEditMessage"
          >
            {{ $t('CONVERSATION.CANCEL_EDIT_MESSAGE') }}
          </button>
        </div>
        <ReplyToMessage
          v-if="shouldShowReplyToMessage && !isEditingMessage"
          :message="inReplyTo"
          @dismiss="resetReplyToMessage"
        />
        <EmojiInput
          v-if="showEmojiPicker"
          v-on-clickaway="hideEmojiPicker"
          :class="{
            'emoji-dialog--expanded': isOnExpandedLayout,
          }"
          :on-click="addIntoEditor"
        />
        <ReplyEmailHead
          v-if="showReplyHead && isDefaultEditorMode"
          v-model:cc-emails="ccEmails"
          v-model:bcc-emails="bccEmails"
          v-model:to-emails="toEmails"
        />
        <AudioRecorder
          v-if="showAudioRecorderEditor"
          ref="audioRecorderInput"
          :audio-record-format="audioRecordFormat"
          @recorder-progress-changed="onRecordProgressChanged"
          @finish-record="onFinishRecorder"
          @play="recordingAudioState = 'playing'"
          @pause="recordingAudioState = 'paused'"
        />
        <CopilotEditorSection
          v-if="
            (copilot.isActive.value || copilot.visibleActions.value.length) &&
            !showAudioRecorderEditor
          "
          :show-copilot-editor="copilot.showEditor.value"
          :is-generating-content="copilot.isGenerating.value"
          :generated-content="copilot.generatedContent.value"
          :suggestion-meta="copilot.suggestionMeta.value"
          :live-progress="copilot.liveProgress.value"
          :streaming-text="copilot.streamingText.value"
          :pending-actions="copilot.pendingActions.value"
          :action-loading-by-id="copilot.actionLoadingById.value"
          :stale="copilot.suggestionStale.value"
          :engine="copilot.suggestionEngine.value"
          :is-queued="copilot.isQueued.value"
          :actions-only="copilot.isActionsOnly.value"
          @focus="onFocus"
          @blur="onBlur"
          @content-ready="copilot.setContentReady"
          @approve-action="copilot.approveAction"
          @reject-action="copilot.rejectAction"
          @close-action="copilot.closeAction"
        />
        <!-- Closed WhatsApp window: one calm line instead of an empty editor -->
        <div
          v-if="
            isWhatsappTemplateOnly &&
            !isCopilotPanelOpen &&
            !showAudioRecorderEditor
          "
          class="flex items-start gap-2 py-3 text-sm text-n-slate-11"
          data-test-id="whatsapp-template-only-notice"
        >
          <span
            class="i-lucide-clock-3 mt-0.5 size-4 flex-shrink-0"
            aria-hidden="true"
          />
          <p class="mb-0">
            {{ $t('CONVERSATION.FOOTER.WHATSAPP_TEMPLATE_ONLY') }}
          </p>
        </div>
        <WootMessageEditor
          v-else-if="!isCopilotPanelOpen && !showAudioRecorderEditor"
          ref="messageEditor"
          v-model="message"
          :conversation-id="conversationId"
          :editor-id="editorStateId"
          :focus-on-mount="false"
          class="input popover-prosemirror-menu"
          compact
          :is-private="isOnPrivateNote"
          :placeholder="messagePlaceHolder"
          :update-selection-with="updateEditorSelectionWith"
          :min-height="4"
          :disabled="isEditorDisabled"
          enable-copilot-menu
          enable-variables
          :variables="messageVariables"
          :signature="messageSignature"
          :allow-signature="isAnEmailChannel"
          :channel-type="channelType"
          :medium="inbox.medium"
          @typing-off="onTypingOff"
          @typing-on="onTypingOn"
          @focus="onFocus"
          @blur="onBlur"
          @toggle-user-mention="toggleUserMention"
          @toggle-canned-menu="toggleCannedMenu"
          @toggle-variables-menu="toggleVariablesMenu"
          @clear-selection="clearEditorSelection"
          @execute-copilot-action="executeCopilotAction"
        />

        <QuotedEmailPreview
          v-if="shouldShowQuotedPreview && isDefaultEditorMode"
          :quoted-email-text="quotedEmailText"
          :preview-text="quotedEmailPreviewText"
          class="mb-2"
          @toggle="toggleQuotedReply"
        />

        <div
          v-if="hasAttachments && isDefaultEditorMode"
          class="bg-transparent py-0 mb-2"
          @paste="onPaste"
        >
          <AttachmentPreview
            class="mt-2"
            :attachments="attachedFiles"
            @remove-attachment="removeAttachment"
          />
        </div>
        <MessageSignatureMissingAlert
          v-if="
            isSignatureEnabledForInbox &&
            !isSignatureAvailable &&
            isDefaultEditorMode
          "
          class="mb-2"
        />
      </div>
    </Transition>

    <Transition
      mode="out-in"
      enter-active-class="transition-all duration-300 ease-out"
      enter-from-class="opacity-0 translate-y-2 scale-[0.98]"
      enter-to-class="opacity-100 translate-y-0 scale-100"
      leave-active-class="transition-all duration-200 ease-in"
      leave-from-class="opacity-100 translate-y-0 scale-100"
      leave-to-class="opacity-0 translate-y-2 scale-[0.98]"
    >
      <CopilotReplyBottomPanel
        v-if="isCopilotPanelOpen"
        key="copilot-bottom-panel"
        :is-generating-content="copilot.isButtonDisabled.value"
        :is-generating="copilot.isGenerating.value"
        :actions-only="copilot.isActionsOnly.value"
        :can-cancel="
          copilot.isActionsOnly.value
            ? copilot.openActions.value.length > 0
            : copilot.canCancel.value
        "
        @submit="onSubmitCopilotReply"
        @cancel="copilot.cancelGeneration"
        @reject="copilot.dismiss"
      />
      <ReplyBottomPanel
        v-else
        key="reply-bottom-panel"
        :conversation-id="conversationId"
        :enable-multiple-file-upload="enableMultipleFileUpload"
        :enable-whats-app-templates="showWhatsappTemplates && !isEditingMessage"
        :enable-whats-app-flows="showWhatsappFlows && !isEditingMessage"
        :enable-content-templates="showContentTemplates && !isEditingMessage"
        :inbox="inbox"
        :is-on-private-note="isOnPrivateNote"
        :is-recording-audio="isRecordingAudio"
        :is-send-disabled="isReplyButtonDisabled"
        :is-note="isPrivate"
        :is-editor-disabled="isEditorDisabled"
        :is-template-only="isWhatsappTemplateOnly"
        :on-file-upload="onFileUpload"
        :on-send="onSendReply"
        :contact-id="voiceCallContactId"
        :contact-phone="voiceCallPhone"
        :conversation-type="conversationType"
        :recording-audio-duration-text="recordingAudioDurationText"
        :recording-audio-state="recordingAudioState"
        :send-button-text="replyButtonLabel"
        :show-communication-channel-selector="showCommunicationChannelSelector"
        :is-communication-thread="usesReplyChannels"
        :communication-channels="communicationChannels"
        :active-reply-channel="activeReplyChannel"
        :direct-reply-action="selectedDirectReplyAction"
        :show-audio-recorder="showAudioRecorder"
        :show-emoji-picker="showEmojiPicker"
        :show-file-upload="showFileUpload"
        :show-quoted-reply-toggle="shouldShowQuotedReplyToggle"
        :quoted-reply-enabled="quotedReplyPreference"
        :clear-audio-recorder="resetAudioRecorderInput"
        :toggle-audio-recorder-play-pause="toggleAudioRecorderPlayPause"
        :toggle-audio-recorder="toggleAudioRecorder"
        :toggle-emoji-picker="toggleEmojiPicker"
        :message="message"
        :new-conversation-modal-active="newConversationModalActive"
        @call-initiated="onCallInitiated"
        @select-whatsapp-template="openWhatsappTemplateModal"
        @select-whatsapp-flow="openWhatsappFlowsModal"
        @select-content-template="openContentTemplateModal"
        @toggle-quoted-reply="toggleQuotedReply"
        @select-reply-channel="selectReplyChannel"
        @select-direct-reply-action="selectDirectReplyAction"
      />
    </Transition>

    <WhatsappTemplates
      :inbox-id="inbox.id"
      :show="showWhatsAppTemplatesModal"
      @on-send="onSendWhatsAppReply"
      @cancel="hideWhatsappTemplatesModal"
    />

    <SendWhatsAppFlowModal
      :inbox-id="inbox.id"
      :show="showWhatsAppFlowsModal"
      @on-send="onSendWhatsAppFlow"
      @cancel="hideWhatsappFlowsModal"
    />

    <EditContact
      v-if="showContactEditModal"
      v-model:show="showContactEditModal"
      :contact="currentContact"
    />

    <ContentTemplates
      :inbox-id="inbox.id"
      :show="showContentTemplatesModal"
      @on-send="onSendContentTemplateReply"
      @cancel="hideContentTemplatesModal"
    />

    <woot-confirm-modal
      ref="confirmDialog"
      :title="$t('CONVERSATION.REPLYBOX.UNDEFINED_VARIABLES.TITLE')"
      :description="undefinedVariableMessage"
    />
  </div>
</template>

<style lang="scss" scoped>
.send-button {
  @apply mb-0;
}

.reply-box {
  @apply relative mb-2 mx-2 border border-n-weak rounded-xl bg-n-solid-1;

  &.is-private {
    @apply bg-n-solid-amber dark:border-n-amber-3/10 border-n-amber-12/5;
  }
}

.send-button {
  @apply mb-0;
}

.reply-box__top {
  @apply relative py-0 px-3 -mt-px;
}

.emoji-dialog {
  @apply top-[unset] -bottom-10 ltr:-left-80 ltr:right-[unset] rtl:left-[unset] rtl:-right-80;

  &::before {
    filter: drop-shadow(0px 4px 4px rgba(0, 0, 0, 0.08));
    @apply ltr:-right-4 bottom-2 rtl:-left-4 ltr:rotate-[270deg] rtl:rotate-[90deg];
  }
}

.emoji-dialog--expanded {
  @apply left-[unset] bottom-0 absolute z-[100];

  &::before {
    transform: rotate(0deg);
    @apply ltr:left-1 rtl:right-1 -bottom-2;
  }
}
</style>
