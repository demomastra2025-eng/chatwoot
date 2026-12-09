<script>
import {
  defineAsyncComponent,
  ref,
  shallowReactive,
  useTemplateRef,
} from 'vue';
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
import NextButton from 'dashboard/components-next/button/Button.vue';
import EditContact from 'dashboard/routes/dashboard/conversation/contact/EditContact.vue';
import PersonDialogApi from 'dashboard/api/personDialog';

import QuotedEmailPreview from './QuotedEmailPreview.vue';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import WootMessageEditor from 'dashboard/components/widgets/WootWriter/Editor.vue';
import AudioRecorder from 'dashboard/components/widgets/WootWriter/AudioRecorder.vue';
import { AUDIO_FORMATS } from 'shared/constants/messages';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { REPLY_POLICY } from 'shared/constants/links';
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
  getCommunicationChannelLabel,
  getCommunicationReplyChannel,
  getCommunicationReplyChannels,
  isCommunicationCallChannel,
  isCommunicationChannelReplyable,
  isCommunicationVoiceChannel,
  isDelegatedChannelForChat,
  isDraftDialog,
  isPersonDialogSending,
  isUnlinkedCommunicationChannel,
  personDialogChatId,
} from 'dashboard/helper/communicationThreadHelper';
import {
  REPLY_INBOX_QUERY,
  getStoredPersonReplyChannels,
  needsAlternativeReply,
  personDialogErrorText,
} from 'dashboard/helper/personDialogHelper';
import {
  buildDraftContext,
  buildDraftKey,
  isMatchingComposerChatContext,
  isMatchingCopilotContext,
  ownsDraftContext as isOwnedDraftContext,
  readOwnedDraft,
  resolveDraftContactId,
  resolveDraftEntityKind,
} from 'dashboard/helper/draftHelper';

import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import { emitter } from 'shared/helpers/mitt';
import { STALE_CHUNK_REFRESH_EVENT } from 'dashboard/helper/lazyChunkRecovery';
const EmojiInput = defineAsyncComponent(
  () => import('shared/components/emoji/EmojiInput.vue')
);

// Keep recently opened contacts warm when the composer is remounted.
const alternativeChannelCache = shallowReactive(new Map());
const ALTERNATIVE_CHANNEL_CACHE_LIMIT = 100;
const LINKED_CHANNEL_OPTIONS = { includeRestricted: true };

const filterEligibleAttachments = (
  attachments,
  { isPrivate, conversationId, draftKey } = {}
) =>
  (attachments || []).filter(attachment => {
    if (
      attachment?.currentChatId != null &&
      conversationId != null &&
      String(attachment.currentChatId) !== String(conversationId)
    ) {
      return false;
    }
    if (
      attachment?.draftKey &&
      draftKey &&
      String(attachment.draftKey) !== String(draftKey)
    ) {
      return false;
    }
    if (
      typeof attachment?.isPrivate === 'boolean' &&
      typeof isPrivate === 'boolean' &&
      attachment.isPrivate !== isPrivate
    ) {
      return false;
    }
    return true;
  });

export default {
  components: {
    AttachmentPreview,
    AudioRecorder,
    ReplyBoxBanner,
    EditContact,
    EmojiInput,
    MessageSignatureMissingAlert,
    NextButton,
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
    const copilotComposerContext = ref(null);
    // The reply box restores a running or finished suggestion when a
    // conversation opens, so it opts in to syncing with the server.
    const copilot = useCopilotReply({
      syncSuggestions: true,
      composerContext: copilotComposerContext,
    });
    const shortcutKey = useKbd(['$mod', '+', 'enter']);

    return {
      uiSettings,
      isEditorHotKeyEnabled,
      fetchSignatureFlagFromUISettings,
      setQuotedReplyFlagForInbox,
      fetchQuotedReplyFlagFromUISettings,
      replyEditor,
      messageEditor,
      copilotComposerContext,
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
      draftAttachments: {},
      audioUploadGeneration: 0,
      isUnmounted: false,
      isRecordingAudio: false,
      recordingAudioState: '',
      recordingAudioDurationText: '',
      replyType: REPLY_EDITOR_MODES.REPLY,
      bccEmails: '',
      ccEmails: '',
      toEmails: '',
      emailSubject: '',
      emailFieldsDirty: {
        to: false,
        cc: false,
        bcc: false,
        subject: false,
      },
      isEmailReplyCollapsed: false,
      preserveExpandedOnChannelSwitch: false,
      doAutoSaveDraft: () => {},
      showWhatsAppTemplatesModal: false,
      showWhatsAppFlowsModal: false,
      showContentTemplatesModal: false,
      templateModalSessionSeq: 0,
      whatsappTemplatesSession: null,
      whatsappFlowsSession: null,
      contentTemplatesSession: null,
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
      const senderId = this.currentContactId;
      if (!senderId) return {};
      return (
        this.$store.getters['contacts/getContact'](senderId) ||
        this.currentChat?.meta?.sender ||
        {}
      );
    },
    voiceCallContactId() {
      return this.currentContact?.id || this.currentContactId;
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
    currentContactId() {
      return resolveDraftContactId(this.currentChat);
    },
    canSwitchDirectReplyChannel() {
      return (
        !this.isCommunicationThreadConversation &&
        !this.isDraft &&
        !this.needsAlternativeReply &&
        Boolean(this.currentChat?.id) &&
        Boolean(this.sourceInbox?.id) &&
        Boolean(this.accountId && this.currentContactId) &&
        !this.currentContact?.blocked &&
        !this.currentChat?.meta?.sender?.blocked &&
        this.isFeatureEnabledonAccount(
          this.accountId,
          FEATURE_FLAGS.COMMUNICATION_THREADS
        )
      );
    },
    currentDirectChannel() {
      if (!this.canSwitchDirectReplyChannel || !this.sourceInbox?.id)
        return null;
      return {
        channel_key: `conversation:${this.currentChat.id}`,
        conversation_id: this.currentChat.id,
        inbox_id: this.sourceInbox.id,
        inbox_name: this.sourceInbox.name,
        channel: this.sourceInbox.channel_type,
        medium: this.sourceInbox.medium,
        provider: this.sourceInbox.provider,
        can_reply: this.currentChat.can_reply !== false,
        can_send_text: this.currentChat.can_reply !== false,
        can_send_attachments: this.currentChat.can_reply !== false,
        reauthorization_required: Boolean(
          this.sourceInbox?.reauthorization_required
        ),
        requires_template:
          this.currentChat.can_reply === false &&
          !this.sourceInbox?.reauthorization_required &&
          (this.sourceInbox.channel_type === 'Channel::Whatsapp' ||
            (this.sourceInbox.channel_type === 'Channel::TwilioSms' &&
              this.sourceInbox.medium === 'whatsapp')),
        is_current_direct_conversation: true,
        instagram_reply_window_state:
          this.currentChat.instagram_reply_window_state,
        instagram_reply_window_closes_at:
          this.currentChat.instagram_reply_window_closes_at,
        instagram_human_agent_enabled:
          this.currentChat.instagram_human_agent_enabled,
      };
    },
    directSwitchableChannels() {
      if (!this.canSwitchDirectReplyChannel || !this.currentDirectChannel)
        return [];
      const otherChannels = getCommunicationReplyChannels(
        this.alternativeChannels
      ).filter(
        channel =>
          isCommunicationChannelReplyable(channel) &&
          !isCommunicationCallChannel(channel) &&
          !channel.disabled &&
          String(channel.inbox_id) !== String(this.currentChat.inbox_id)
      );
      if (!otherChannels.length) return [];
      return [this.currentDirectChannel, ...otherChannels];
    },
    isDirectChannelSwitched() {
      if (
        !this.canSwitchDirectReplyChannel ||
        this.directSwitchableChannels.length <= 1 ||
        !this.selectedReplyConversationId
      )
        return false;
      return (
        String(this.selectedReplyConversationId) !==
          String(this.currentDirectChannel?.channel_key) &&
        String(this.selectedReplyConversationId) !==
          String(this.currentDirectChannel?.conversation_id)
      );
    },
    alternativeContactKey() {
      if (
        (!this.needsAlternativeReply && !this.canSwitchDirectReplyChannel) ||
        !this.accountId ||
        !this.currentContactId ||
        (this.currentChat.account_id &&
          String(this.currentChat.account_id) !== String(this.accountId))
      )
        return null;
      return `${this.accountId}:${this.currentContactId}`;
    },
    alternativeRequestContext() {
      if (!this.alternativeContactKey) return null;
      const {
        id,
        can_reply: canReply,
        updated_at: updatedAt,
      } = this.currentChat;
      return JSON.stringify([
        this.alternativeContactKey,
        id,
        canReply,
        updatedAt,
        this.currentChat.additional_attributes?.call_status,
      ]);
    },
    sourceInbox() {
      return this.$store.getters['inboxes/getInbox'](
        this.currentChat?.inbox_id
      );
    },
    alternativeVoiceChannel() {
      if (
        !this.isAlternativeReply ||
        this.sourceInbox?.channel_type !== 'Channel::Voice' ||
        this.sourceInbox.channel_missing ||
        this.sourceInbox.deleting ||
        this.currentContact?.blocked
      )
        return null;

      return {
        channel: this.sourceInbox.channel_type,
        inbox_id: this.sourceInbox.id,
        conversation_id: this.currentChat.id,
        can_reply: true,
        can_send_text: false,
      };
    },
    alternativeChannels() {
      if (
        !this.alternativeContactKey ||
        this.currentContact?.blocked ||
        this.currentChat?.meta?.sender?.blocked
      )
        return [];
      if (Array.isArray(this.currentChat.channels))
        return this.currentChat.channels;

      const cached =
        alternativeChannelCache.get(this.alternativeContactKey) || [];
      const stored = getStoredPersonReplyChannels({
        accountId: this.accountId,
        contactId: this.currentContactId,
        contact: this.currentContact,
        currentChat: this.currentChat,
        conversations: this.$store.getters.getAllConversations,
        inboxes: this.$store.getters['inboxes/getInboxes'],
      });
      // The API supplies delivery capabilities when both sources know the inbox.
      const byInbox = new Map();
      [...stored, ...cached].forEach(channel => {
        byInbox.set(String(channel.inbox_id), channel);
      });
      return [...byInbox.values()];
    },
    communicationChannels() {
      if (
        this.canSwitchDirectReplyChannel &&
        this.directSwitchableChannels.length > 1
      ) {
        return this.directSwitchableChannels;
      }
      const channels = this.isAlternativeReply
        ? this.alternativeChannels
        : this.currentChat?.channels || [];
      const replyChannels = getCommunicationReplyChannels(
        channels,
        LINKED_CHANNEL_OPTIONS
      );
      return this.isAlternativeReply
        ? replyChannels.filter(
            channel =>
              isCommunicationChannelReplyable(channel) &&
              !isCommunicationCallChannel(channel) &&
              !channel.disabled &&
              String(channel.inbox_id) !== String(this.currentChat.inbox_id)
          )
        : replyChannels;
    },
    needsAlternativeReply() {
      return (
        needsAlternativeReply(this.currentChat, this.sourceInbox, {
          sourceInboxUnavailable: Boolean(
            this.currentChat?.inbox_id && !this.sourceInbox?.id
          ),
        }) &&
        this.isFeatureEnabledonAccount(
          this.accountId,
          FEATURE_FLAGS.COMMUNICATION_THREADS
        )
      );
    },
    isAlternativeReply() {
      return this.needsAlternativeReply;
    },
    hasNoThreadChannels() {
      return (
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        this.currentChat?.channels?.length === 0
      );
    },
    isUnavailableThreadReply() {
      return (
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        this.currentChat?.can_reply === false &&
        !this.communicationChannels.some(isCommunicationChannelReplyable)
      );
    },
    usesReplyChannels() {
      return (
        this.isCommunicationThreadConversation ||
        this.isAlternativeReply ||
        this.directSwitchableChannels.length > 1
      );
    },
    reserveReplyChannelSlot() {
      return (
        this.isAlternativeReply &&
        !this.isEditingMessage &&
        Boolean(
          this.alternativeVoiceChannel ||
            this.currentChat?.additional_attributes?.telephony_provider ||
            this.currentChat?.meta?.channel === 'Channel::Voice'
        )
      );
    },
    showCommunicationChannelSelector() {
      return (
        this.usesReplyChannels &&
        this.communicationChannels.length > (this.isAlternativeReply ? 0 : 1) &&
        !this.isEditingMessage
      );
    },
    activeReplyChannel() {
      if (this.hasNoThreadChannels) return null;

      if (
        this.canSwitchDirectReplyChannel &&
        this.directSwitchableChannels.length > 1
      ) {
        if (this.selectedReplyConversationId) {
          const matched = getCommunicationReplyChannel(
            { channels: this.directSwitchableChannels },
            this.selectedReplyConversationId,
            LINKED_CHANNEL_OPTIONS
          );
          if (matched) return matched;
        }
        return this.currentDirectChannel;
      }

      if (this.isAlternativeReply) {
        if (!this.selectedReplyConversationId && this.alternativeVoiceChannel) {
          return (
            this.requestedReplyChannel({
              channels: this.communicationChannels,
            }) || this.alternativeVoiceChannel
          );
        }
        return getCommunicationReplyChannel(
          { channels: this.communicationChannels },
          this.selectedReplyConversationId,
          LINKED_CHANNEL_OPTIONS
        );
      }
      return (
        getCommunicationReplyChannel(
          this.currentChat,
          this.selectedReplyConversationId,
          LINKED_CHANNEL_OPTIONS
        ) ||
        this.currentChat?.active_reply_channel ||
        null
      );
    },
    isDraftOfficialWhatsApp() {
      return (
        (this.isDraft ||
          this.isAlternativeReply ||
          this.isDirectChannelSwitched) &&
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
        (this.isAnEmailChannel ||
          this.inboxHasFeature(INBOX_FEATURES.REPLY_TO)) &&
        !this.is360DialogWhatsAppChannel &&
        !this.isCopilotPanelOpen
      );
    },
    showWhatsappTemplates() {
      if (this.isCommunicationCallReplyAction) return false;
      if (this.isPrivate) return false;
      if (this.isSelectedChannelReauthorizationRequired) return false;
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
      if (this.isSelectedChannelReauthorizationRequired) return false;
      return this.isATwilioWhatsAppChannel && !this.isPrivate;
    },
    isPrivate() {
      return this.isOnPrivateNote;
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
      const channel = this.activeReplyChannel;
      return {
        id: this.inboxId,
        channel_type:
          channel?.channel_type ||
          channel?.channel ||
          this.currentChat?.meta?.channel ||
          this.currentChat?.channel_type,
        email: channel?.email,
        provider: channel?.provider,
        medium: channel?.medium,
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
      if (this.isPrivate) {
        return this.$t('CONVERSATION.FOOTER.PRIVATE_MSG_INPUT');
      }

      if (this.isEmailComposerMode) {
        return this.$t(
          'CONVERSATION.REPLYBOX.EMAIL_COMPOSER.COLLAPSED_PLACEHOLDER'
        );
      }
      return this.$t('CONVERSATION.FOOTER.MSG_INPUT');
    },
    isMessageLengthReachingThreshold() {
      return this.message.length > this.maxLength - 50;
    },
    charactersRemaining() {
      return this.maxLength - this.message.length;
    },
    isReplyButtonDisabled() {
      if (this.isFirstSendInFlight) return true;
      if (this.isPrivateNoteUnavailable) return true;
      if (
        this.hasNoThreadChannels &&
        !(this.isOnPrivateNote && this.privateNoteTargetConversationId)
      )
        return true;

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
    isEmailComposerMode() {
      return this.isAnEmailChannel && !this.isOnPrivateNote;
    },
    canCollapseEmailComposer() {
      return (
        this.isEmailComposerMode &&
        !this.isEditingMessage &&
        !this.showAudioRecorderEditor &&
        !this.isCopilotPanelOpen &&
        !this.composerUnavailableState
      );
    },
    isEmailComposerCollapsed() {
      return this.canCollapseEmailComposer && this.isEmailReplyCollapsed;
    },
    emailCollapsedPreview() {
      if (!this.message) return '';
      const normalized = this.normalizeMessageForCopilotComparison(
        this.message,
        false
      );
      return normalized.replace(/\s+/g, ' ').trim();
    },
    hasUnsentEmailDraft() {
      return Boolean(
        this.emailCollapsedPreview ||
          this.hasAttachments ||
          this.inReplyTo?.id ||
          this.isEditingMessage ||
          this.showAudioRecorderEditor ||
          this.isCopilotPanelOpen
      );
    },
    replyBoxClass() {
      return {
        'is-private': this.isPrivate,
        'is-focused': this.isFocused || this.hasAttachments,
        'is-email-composer': this.isEmailComposerMode,
        'is-email-collapsed': this.isEmailComposerCollapsed,
      };
    },
    hasAttachments() {
      return filterEligibleAttachments(this.attachedFiles, {
        isPrivate: Boolean(this.isPrivate),
        conversationId: this.conversationIdByRoute,
        draftKey: this.getDraftKey?.(),
      }).length;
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
    privateNoteTargetConversationId() {
      if (this.isDraft) return null;
      if (!this.isCommunicationThreadConversation) {
        return this.currentChat?.id ?? null;
      }
      const isOwnedLinkedChannel = channel => {
        if (!channel || isDelegatedChannelForChat(channel, this.currentChat)) {
          return false;
        }
        const channelKey = channel.message_channel_key || channel.channel_key;
        if (String(channelKey || '').startsWith('inbox:')) {
          return false;
        }
        return Boolean(channel.conversation_id);
      };

      if (isOwnedLinkedChannel(this.activeReplyChannel)) {
        return this.activeReplyChannel.conversation_id;
      }
      const channels = this.currentChat?.channels || [];
      const ownedChannelConversationId =
        channels.find(isOwnedLinkedChannel)?.conversation_id;
      if (ownedChannelConversationId) {
        return ownedChannelConversationId;
      }
      const delegatedConversationIds = new Set(
        channels
          .filter(
            channel =>
              channel?.conversation_id &&
              isDelegatedChannelForChat(channel, this.currentChat)
          )
          .map(channel => String(channel.conversation_id))
      );
      const isAllowedConversationId = id =>
        Boolean(id) && !delegatedConversationIds.has(String(id));

      if (
        isAllowedConversationId(
          this.currentChat?.active_reply_channel_conversation_id
        )
      ) {
        return this.currentChat.active_reply_channel_conversation_id;
      }
      const linkedConversationId = (
        this.currentChat?.conversation_ids || []
      ).find(isAllowedConversationId);
      if (linkedConversationId) {
        return linkedConversationId;
      }
      const messages = this.currentChat?.messages || [];
      for (let i = messages.length - 1; i >= 0; i -= 1) {
        if (isAllowedConversationId(messages[i]?.conversation_id)) {
          return messages[i].conversation_id;
        }
      }
      return null;
    },
    isPrivateNoteUnavailable() {
      return (
        this.isOnPrivateNote &&
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        !this.privateNoteTargetConversationId
      );
    },
    conversationId() {
      // A draft has no conversation: no request may carry its screen id.
      if (this.isDraft) return null;
      if (this.isOnPrivateNote) {
        return this.privateNoteTargetConversationId;
      }
      if (this.hasNoThreadChannels) return null;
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
    copilotConversationId() {
      if (this.isDraft) return null;
      return this.copilot.conversationId?.value ?? this.conversationId;
    },
    conversationIdByRoute() {
      return this.currentChat.id;
    },
    draftEntityKind() {
      return resolveDraftEntityKind(this.currentChat);
    },
    currentComposerChatContext() {
      if (
        this.conversationIdByRoute == null ||
        this.conversationIdByRoute === ''
      ) {
        return null;
      }
      return {
        chatId: this.conversationIdByRoute,
        entityKind: this.draftEntityKind,
        contactId: this.currentContactId ?? null,
      };
    },
    draftEditorContext() {
      return [
        this.conversationIdByRoute,
        this.replyType,
        this.draftEntityKind,
        this.currentContactId ?? null,
      ];
    },

    activeComposerTargetConversationId() {
      if (this.isDraft) return null;
      return this.conversationId;
    },
    activeDraftContext() {
      if (!this.currentComposerChatContext) {
        return null;
      }
      return {
        chatId: this.currentComposerChatContext.chatId,
        targetConversationId: this.activeComposerTargetConversationId,

        entityKind: this.currentComposerChatContext.entityKind,
        contactId: this.currentComposerChatContext.contactId,
        replyType: this.replyType,
      };
    },

    currentCopilotComposerContext() {
      if (!this.currentComposerChatContext) {
        return null;
      }
      return {
        chatId: this.currentComposerChatContext.chatId,
        entityKind: this.currentComposerChatContext.entityKind,
        contactId: this.currentComposerChatContext.contactId,
        targetConversationId: this.activeComposerTargetConversationId,

        replyType: this.replyType,
        draftKey: this.getDraftKey(),
      };
    },
    editorStateId() {
      return this.getDraftKey();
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
    isSelectedChannelReauthorizationRequired() {
      if (
        (this.usesReplyChannels || this.isCommunicationThreadConversation) &&
        (this.activeReplyChannel?.reauthorization_required === true ||
          this.activeReplyChannel?.disabled_reason ===
            'reauthorization_required')
      ) {
        return true;
      }
      return Boolean(this.inbox?.reauthorization_required);
    },
    isWhatsappTemplatesModalValid() {
      return this.isTemplateModalSessionValid(
        this.whatsappTemplatesSession,
        'whatsappTemplates'
      );
    },
    isWhatsappFlowsModalValid() {
      return this.isTemplateModalSessionValid(
        this.whatsappFlowsSession,
        'whatsappFlows'
      );
    },
    isContentTemplatesModalValid() {
      return this.isTemplateModalSessionValid(
        this.contentTemplatesSession,
        'contentTemplates'
      );
    },
    isWhatsappTemplatesModalVisible() {
      return (
        this.showWhatsAppTemplatesModal && this.isWhatsappTemplatesModalValid
      );
    },
    isWhatsappFlowsModalVisible() {
      return this.showWhatsAppFlowsModal && this.isWhatsappFlowsModalValid;
    },
    isContentTemplatesModalVisible() {
      return (
        this.showContentTemplatesModal && this.isContentTemplatesModalValid
      );
    },
    whatsappTemplatesModalInboxId() {
      return this.whatsappTemplatesSession?.active
        ? this.whatsappTemplatesSession.inboxId
        : this.inbox.id;
    },
    whatsappFlowsModalInboxId() {
      return this.whatsappFlowsSession?.active
        ? this.whatsappFlowsSession.inboxId
        : this.inbox.id;
    },
    contentTemplatesModalInboxId() {
      return this.contentTemplatesSession?.active
        ? this.contentTemplatesSession.inboxId
        : this.inbox.id;
    },
    whatsappTemplatesModalSessionToken() {
      return this.whatsappTemplatesSession?.active
        ? this.whatsappTemplatesSession.token
        : null;
    },
    whatsappFlowsModalSessionToken() {
      return this.whatsappFlowsSession?.active
        ? this.whatsappFlowsSession.token
        : null;
    },
    contentTemplatesModalSessionToken() {
      return this.contentTemplatesSession?.active
        ? this.contentTemplatesSession.token
        : null;
    },
    whatsappTemplatesModalKey() {
      return `whatsapp-templates-${this.whatsappTemplatesSession?.token ?? 'idle'}`;
    },
    whatsappFlowsModalKey() {
      return `whatsapp-flows-${this.whatsappFlowsSession?.token ?? 'idle'}`;
    },
    contentTemplatesModalKey() {
      return `content-templates-${this.contentTemplatesSession?.token ?? 'idle'}`;
    },
    hasAlternativeReplyChannel() {
      if (this.isDirectWhatsappCallReplyAction) return true;
      if (!this.usesReplyChannels) return false;
      const replyable = this.communicationChannels.filter(
        isCommunicationChannelReplyable
      );
      if (this.isAlternativeReply) {
        return replyable.length > 0;
      }
      if (!this.activeReplyChannel) {
        return replyable.length > 0;
      }
      const activeKey = this.activeReplyChannel.channel_key;
      const activeConversationId = this.activeReplyChannel.conversation_id;
      const activeInboxId = this.activeReplyChannel.inbox_id;
      return replyable.some(channel => {
        if (activeKey && channel.channel_key) {
          return channel.channel_key !== activeKey;
        }
        if (activeConversationId && channel.conversation_id) {
          return (
            String(channel.conversation_id) !== String(activeConversationId)
          );
        }
        return String(channel.inbox_id) !== String(activeInboxId);
      });
    },
    isEditorDisabled() {
      if (this.isOnPrivateNote) return Boolean(this.isPrivateNoteUnavailable);

      if (this.isEditingMessage) return false;

      if (this.isSelectedChannelReauthorizationRequired) return true;
      if (this.isCommunicationCallReplyAction) return true;
      if (this.blockedReplyReason) return true;
      if (this.isUnavailableThreadReply) return true;
      if (!this.selectedChannelCanSendText) return true;

      return false;
    },
    // A WhatsApp conversation (Cloud or Twilio) whose 24-hour window is closed:
    // free text is blocked and a conversation can only be started with a
    // template. The reply area then says so instead of showing an empty editor.
    // Real integration breakage (reauthorization_required) or a thread channel
    // with requires_template: false must never be misclassified as template-only.
    isWhatsappTemplateOnly() {
      if (
        !(this.isAWhatsAppChannel || this.isDraftOfficialWhatsApp) ||
        this.isCommunicationCallReplyAction ||
        this.isOnPrivateNote ||
        this.selectedChannelCanSendText ||
        this.isEditingMessage ||
        this.isSelectedChannelReauthorizationRequired
      ) {
        return false;
      }

      if (this.usesReplyChannels || this.isCommunicationThreadConversation) {
        const channel = this.activeReplyChannel;
        if (!channel) return false;
        if (
          Object.prototype.hasOwnProperty.call(channel, 'requires_template')
        ) {
          return Boolean(channel.requires_template);
        }
        if (channel.disabled_reason) {
          return channel.disabled_reason === 'template_required';
        }
        if (channel.channel === 'Channel::WhatsappWeb') {
          return false;
        }
      }

      return true;
    },
    blockedReplyReason() {
      if (this.hasNoThreadChannels) return 'no_channel';
      if (this.isUnavailableThreadReply && !this.activeReplyChannel) {
        return 'no_channel';
      }
      if (
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        isCommunicationCallChannel(this.activeReplyChannel)
      )
        return 'call';
      if (!this.needsAlternativeReply) return null;
      if (
        this.selectedReplyConversationId &&
        this.activeReplyChannel &&
        !isCommunicationCallChannel(this.activeReplyChannel)
      ) {
        return null;
      }
      const sourceInbox = this.sourceInbox;
      if (
        sourceInbox?.channel_type === 'Channel::Voice' ||
        this.currentChat?.additional_attributes?.telephony_provider ||
        (this.currentChat?.inbox_id && !sourceInbox?.id)
      )
        return 'call';
      if (!this.currentChat?.inbox_id || !sourceInbox?.id) {
        return this.communicationChannels.length || this.alternativeLoading
          ? null
          : 'no_channel';
      }
      return null;
    },
    isInstagramHumanAgentExpired() {
      const context = this.instagramReplyWindowContext;
      return Boolean(
        context &&
          context.state === 'expired' &&
          context.humanAgentEnabled &&
          (this.isAnInstagramChannel || this.isAFacebookInbox)
      );
    },
    voiceCallUnavailableMessage() {
      const phone = String(this.voiceCallPhone || '').trim();
      const canSwitch = this.hasAlternativeReplyChannel;

      if (!this.isCommunicationCallReplyAction) {
        if (phone && canSwitch) {
          return this.$t(
            'CONVERSATION.COMPOSER_STATE.VOICE_CALL_UNAVAILABLE_WITH_PHONE',
            { phone }
          );
        }
        if (phone) {
          return this.$t(
            'CONVERSATION.COMPOSER_STATE.VOICE_CALL_UNAVAILABLE_WITH_PHONE_NO_ALTERNATIVE',
            { phone }
          );
        }
        if (canSwitch) {
          return this.$t('CONVERSATION.COMPOSER_STATE.VOICE_CALL_UNAVAILABLE');
        }
        return this.$t(
          'CONVERSATION.COMPOSER_STATE.VOICE_CALL_UNAVAILABLE_NO_ALTERNATIVE'
        );
      }

      if (phone && canSwitch) {
        return this.$t('CONVERSATION.COMPOSER_STATE.VOICE_CALL_WITH_PHONE', {
          phone,
        });
      }
      if (phone) {
        return this.$t(
          'CONVERSATION.COMPOSER_STATE.VOICE_CALL_WITH_PHONE_NO_ALTERNATIVE',
          { phone }
        );
      }
      if (canSwitch) {
        return this.$t('CONVERSATION.COMPOSER_STATE.VOICE_CALL_NO_PHONE');
      }
      return this.$t(
        'CONVERSATION.COMPOSER_STATE.VOICE_CALL_NO_PHONE_NO_ALTERNATIVE'
      );
    },
    selectedChannelPolicyLink() {
      if (this.isAFacebookInbox || this.isAnInstagramChannel) {
        return {
          url: REPLY_POLICY.FACEBOOK,
          text: this.$t('CONVERSATION.24_HOURS_WINDOW'),
        };
      }
      if (this.isATiktokChannel) {
        return {
          url: REPLY_POLICY.TIKTOK,
          text: this.$t('CONVERSATION.48_HOURS_WINDOW'),
        };
      }
      return null;
    },
    composerUnavailableState() {
      if (this.isPrivateNoteUnavailable) {
        return {
          type: 'private_note_unavailable',
          icon: 'i-lucide-lock',
          tone: 'neutral',
          message: this.$t(
            'CONVERSATION.COMPOSER_STATE.PRIVATE_NOTE_UNAVAILABLE'
          ),
          linkUrl: '',
          linkText: '',
        };
      }

      if (this.isOnPrivateNote || this.isEditingMessage) {
        return null;
      }

      if (
        this.isCommunicationCallReplyAction ||
        this.blockedReplyReason === 'call'
      ) {
        return {
          type: 'voice_call',
          icon: 'i-lucide-phone',
          tone: 'neutral',
          message: this.voiceCallUnavailableMessage,
          linkUrl: '',
          linkText: '',
        };
      }

      if (this.blockedReplyReason === 'no_channel') {
        return {
          type: 'no_channel',
          icon: 'i-lucide-message-square-off',
          tone: 'neutral',
          message: this.$t('CONVERSATION.REPLY_BLOCKED.NO_CHANNEL'),
          linkUrl: '',
          linkText: '',
        };
      }

      if (this.isSelectedChannelReauthorizationRequired) {
        const channelName =
          getCommunicationChannelLabel(this.activeReplyChannel) ||
          this.inbox?.name ||
          '';
        return {
          type: 'reauthorization_required',
          icon: 'i-lucide-alert-triangle',
          tone: 'danger',
          message: channelName
            ? this.$t(
                'CONVERSATION.COMPOSER_STATE.REAUTHORIZATION_REQUIRED_CHANNEL',
                { channel: channelName }
              )
            : this.$t('CONVERSATION.COMPOSER_STATE.REAUTHORIZATION_REQUIRED'),
          linkUrl: '',
          linkText: '',
        };
      }

      if (this.isWhatsappTemplateOnly) {
        return {
          type: 'whatsapp_template',
          icon: 'i-lucide-clock-3',
          tone: 'neutral',
          message: this.$t('CONVERSATION.FOOTER.WHATSAPP_TEMPLATE_ONLY'),
          linkUrl: '',
          linkText: '',
        };
      }

      if (
        !this.isDraft &&
        !this.selectedChannelCanSendText &&
        this.isInstagramHumanAgentExpired
      ) {
        return {
          type: 'instagram_human_agent_expired',
          icon: 'i-lucide-clock-3',
          tone: 'neutral',
          message: this.$t('CONVERSATION.INSTAGRAM_HUMAN_AGENT_EXPIRED_BANNER'),
          linkUrl: '',
          linkText: '',
        };
      }

      if (!this.isDraft && !this.selectedChannelCanSendText) {
        if (this.isAPIInbox) {
          const { additional_attributes: additionalAttributes = {} } =
            this.inbox || {};
          const {
            agent_reply_time_window_message: agentReplyTimeWindowMessage,
            agent_reply_time_window: agentReplyTimeWindow,
          } = additionalAttributes;
          const channelName =
            getCommunicationChannelLabel(this.activeReplyChannel) ||
            this.inbox?.name ||
            'API';
          const restrictedFallbackMessage = this.hasAlternativeReplyChannel
            ? this.$t(
                'CONVERSATION.COMMUNICATION_THREAD.CHANNEL_REPLY_RESTRICTED_BANNER',
                { channel: channelName }
              )
            : this.$t(
                'CONVERSATION.COMPOSER_STATE.CHANNEL_UNAVAILABLE_NO_ALTERNATIVE',
                { channel: channelName }
              );
          const apiMessage =
            agentReplyTimeWindowMessage ||
            (agentReplyTimeWindow
              ? this.$t('CONVERSATION.API_HOURS_WINDOW', {
                  hours: agentReplyTimeWindow,
                })
              : restrictedFallbackMessage);
          return {
            type: 'window_closed',
            icon: 'i-lucide-clock-3',
            tone: 'neutral',
            message: apiMessage,
            linkUrl: '',
            linkText: '',
          };
        }

        const policyLink = this.selectedChannelPolicyLink;
        if (
          this.isCommunicationThreadConversation &&
          this.activeReplyChannel &&
          this.hasAlternativeReplyChannel
        ) {
          const channelName =
            getCommunicationChannelLabel(this.activeReplyChannel) ||
            this.inbox?.name ||
            '';
          return {
            type: 'restricted',
            icon: 'i-lucide-clock-3',
            tone: 'neutral',
            message: this.$t(
              'CONVERSATION.COMMUNICATION_THREAD.CHANNEL_REPLY_RESTRICTED_BANNER',
              { channel: channelName }
            ),
            linkUrl: policyLink?.url || '',
            linkText: policyLink?.text || '',
          };
        }

        if (policyLink) {
          return {
            type: 'window_closed',
            icon: 'i-lucide-clock-3',
            tone: 'neutral',
            message: this.$t('CONVERSATION.CANNOT_REPLY'),
            linkUrl: policyLink.url,
            linkText: policyLink.text,
          };
        }

        const channelName =
          getCommunicationChannelLabel(this.activeReplyChannel) ||
          this.inbox?.name ||
          '';
        const channelUnavailableMessage = this.hasAlternativeReplyChannel
          ? this.$t(
              'CONVERSATION.COMMUNICATION_THREAD.CHANNEL_REPLY_RESTRICTED_BANNER',
              { channel: channelName }
            )
          : this.$t(
              'CONVERSATION.COMPOSER_STATE.CHANNEL_UNAVAILABLE_NO_ALTERNATIVE',
              { channel: channelName }
            );
        return {
          type: 'window_closed',
          icon: 'i-lucide-clock-3',
          tone: 'neutral',
          message: channelName
            ? channelUnavailableMessage
            : this.$t('CONVERSATION.CANNOT_REPLY'),
          linkUrl: '',
          linkText: '',
        };
      }

      return null;
    },
    instagramReplyWindowContext() {
      if (this.usesReplyChannels || this.isCommunicationThreadConversation) {
        const channel = this.activeReplyChannel;
        if (channel?.instagram_reply_window_state) {
          return {
            state: channel.instagram_reply_window_state,
            closesAt: channel.instagram_reply_window_closes_at,
            humanAgentEnabled: Boolean(channel.instagram_human_agent_enabled),
          };
        }
        if (this.isCommunicationThreadConversation || channel) {
          return null;
        }
      }

      if (this.currentChat?.instagram_reply_window_state) {
        return {
          state: this.currentChat.instagram_reply_window_state,
          closesAt: this.currentChat.instagram_reply_window_closes_at,
          humanAgentEnabled: Boolean(
            this.currentChat.instagram_human_agent_enabled
          ),
        };
      }
      return null;
    },
  },
  watch: {
    alternativeRequestContext: {
      immediate: true,
      handler() {
        this.fetchAlternativeChannels();
      },
    },
    currentChat(conversation, oldConversation) {
      const switchedChat =
        oldConversation?.id !== conversation?.id ||
        oldConversation?.is_communication_thread !==
          conversation?.is_communication_thread ||
        oldConversation?.account_id !== conversation?.account_id ||
        (oldConversation?.person_contact_id ||
          oldConversation?.contact_id ||
          oldConversation?.meta?.sender?.id) !== this.currentContactId;
      if (switchedChat && !this.isPromotedFrom(oldConversation?.id)) {
        this.selectedReplyConversationId = null;
        this.selectedDirectReplyAction = COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
        this.replyType = REPLY_EDITOR_MODES.REPLY;
      }
      this.syncSelectedReplyChannel(conversation);
      if (switchedChat) {
        this.resetEmailFieldsDirty();
        this.setCCAndToEmailsFromLastChat();
        this.syncCopilotSuggestion();
      }

      this.syncReplyModeWithSelectedChannel();
      if (!this.isOnPrivateNote) this.fetchAndSetReplyTo();
      if (switchedChat) {
        this.preserveExpandedOnChannelSwitch = false;
        this.syncEmailComposerCollapsedState();
      }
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
    draftEditorContext: {
      // Move the buffer before another reactive mutation or user input can reuse it.
      flush: 'sync',
      handler(nextContext, prevContext) {
        this.handleDraftEditorContextChange(nextContext, prevContext);
      },
    },
    selectedReplyConversationId(channelKey) {
      if (this.replyChannelState) this.replyChannelState.key = channelKey;
      this.hideWhatsappTemplatesModal();
      this.hideWhatsappFlowsModal();
      this.hideContentTemplatesModal();
      this.syncReplyModeWithSelectedChannel();
      this.resetEmailFieldsDirty();
      this.setCCAndToEmailsFromLastChat();
      this.fetchAndSetReplyTo();
    },
    isSelectedChannelReauthorizationRequired(requiresReauth) {
      if (requiresReauth) {
        this.hideWhatsappTemplatesModal();
        this.hideWhatsappFlowsModal();
        this.hideContentTemplatesModal();
      }
    },
    showWhatsappTemplates(canShow) {
      if (!canShow && this.showWhatsAppTemplatesModal) {
        this.hideWhatsappTemplatesModal();
      }
    },
    showWhatsappFlows(canShow) {
      if (!canShow && this.showWhatsAppFlowsModal) {
        this.hideWhatsappFlowsModal();
      }
    },
    showContentTemplates(canShow) {
      if (!canShow && this.showContentTemplatesModal) {
        this.hideContentTemplatesModal();
      }
    },
    isWhatsappTemplatesModalValid: {
      flush: 'sync',
      handler(isValid) {
        if (!isValid && this.showWhatsAppTemplatesModal) {
          this.hideWhatsappTemplatesModal();
        }
      },
    },
    isWhatsappFlowsModalValid: {
      flush: 'sync',
      handler(isValid) {
        if (!isValid && this.showWhatsAppFlowsModal) {
          this.hideWhatsappFlowsModal();
        }
      },
    },
    isContentTemplatesModalValid: {
      flush: 'sync',
      handler(isValid) {
        if (!isValid && this.showContentTemplatesModal) {
          this.hideContentTemplatesModal();
        }
      },
    },
    inReplyTo() {
      if (this.isAnEmailChannel) this.setCCAndToEmailsFromLastChat();
    },
    message() {
      if (this.isEditingMessage) {
        return;
      }

      // Autosave the current message draft.
      this.doAutoSaveDraft();
    },
    hasAttachments(count) {
      if (count > 0 && this.isEmailReplyCollapsed) {
        this.isEmailReplyCollapsed = false;
      }
    },
    isAnEmailChannel(isEmail) {
      if (!isEmail) {
        this.isEmailReplyCollapsed = false;
      } else if (this.preserveExpandedOnChannelSwitch) {
        this.isEmailReplyCollapsed = false;
        this.preserveExpandedOnChannelSwitch = false;
      } else if (!this.isFocused) {
        this.syncEmailComposerCollapsedState();
      }
    },
    isPrivate: {
      immediate: true,
      flush: 'sync',
      handler(isPrivate) {
        const mode = isPrivate
          ? REPLY_EDITOR_MODES.NOTE
          : REPLY_EDITOR_MODES.REPLY;
        this.$store.dispatch('draftMessages/setReplyEditorMode', { mode });
      },
    },
    activeDraftContext: {
      immediate: true,
      flush: 'sync',
      handler(context) {
        this.syncActiveDraftContext(context);
      },
    },

    currentCopilotComposerContext: {
      immediate: true,
      flush: 'sync',
      handler(nextContext, prevContext) {
        this.copilotComposerContext = nextContext ? { ...nextContext } : null;
        if (
          prevContext &&
          !isMatchingCopilotContext(prevContext, nextContext)
        ) {
          const chatContextChanged = !isMatchingComposerChatContext(
            prevContext,
            nextContext
          );
          if (
            chatContextChanged ||
            (this.copilot.trackedComposerContext?.value &&
              !isMatchingCopilotContext(
                this.copilot.trackedComposerContext.value,
                nextContext
              ))
          ) {
            this.copilot.detach();
          }
        }
      },
    },
  },

  mounted() {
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
        if (this.isUnmounted) return;
        this.saveDraft(this.conversationIdByRoute, this.replyType);
      },
      500,
      true
    );

    this.fetchAndSetReplyTo();
    this.syncEmailComposerCollapsedState();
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
    this.isUnmounted = true;
    const storedContext =
      this.$store?.getters?.['draftMessages/getActiveDraftContext'];
    if (
      !storedContext ||
      (String(storedContext.chatId ?? '') ===
        String(this.conversationIdByRoute ?? '') &&
        storedContext.entityKind === this.draftEntityKind &&
        String(storedContext.contactId ?? '') ===
          String(this.currentContactId ?? ''))
    ) {
      this.syncActiveDraftContext(null);
    }
    this.audioUploadGeneration += 1;
    this.alternativeRequestId += 1;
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
      const key = this.alternativeContactKey;
      const context = this.alternativeRequestContext;
      const serverChannels = this.currentChat?.channels;
      this.alternativeRequestId += 1;
      const requestId = this.alternativeRequestId;
      this.alternativeLoading = Boolean(key);
      if (!key) return;

      const isCurrentRequest = () =>
        this.alternativeRequestContext === context &&
        this.alternativeRequestId === requestId;
      try {
        const { data } = await PersonDialogApi.show(this.currentContactId, {
          includeReplyChannels: true,
        });
        if (
          !isCurrentRequest() ||
          this.currentChat?.channels !== serverChannels
        )
          return;

        const channels = data.channels || [];
        const selectedInboxId = this.selectedReplyConversationId
          ? this.activeReplyChannel?.inbox_id
          : null;
        alternativeChannelCache.delete(key);
        alternativeChannelCache.set(key, channels);
        if (alternativeChannelCache.size > ALTERNATIVE_CHANNEL_CACHE_LIMIT) {
          alternativeChannelCache.delete(
            alternativeChannelCache.keys().next().value
          );
        }
        if (
          selectedInboxId &&
          !this.communicationChannels.some(
            channel => channel.channel_key === this.selectedReplyConversationId
          )
        ) {
          const channel = this.communicationChannels.find(
            candidate => candidate.inbox_id === selectedInboxId
          );
          if (channel) this.selectedReplyConversationId = channel.channel_key;
        }
        this.syncSelectedReplyChannel();
        this.syncReplyModeWithSelectedChannel();
      } catch {
        // Keep the last available channels if the contact dialog cannot be loaded.
      } finally {
        if (isCurrentRequest()) this.alternativeLoading = false;
      }
    },
    syncCopilotSuggestion() {
      this.copilot.detach();
      // A person with no dialog has no conversation to prepare a suggestion for.
      if (this.isDraft) return;
      this.copilot.restoreForConversation();
    },
    isPromotedFrom(previousChatId) {
      return (
        !this.isDraft &&
        this.isCommunicationThreadConversation &&
        previousChatId === personDialogChatId(this.currentContactId)
      );
    },
    discardStoredDraftOf(
      previousChatId,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      Object.values(REPLY_EDITOR_MODES).forEach(mode => {
        this.$store.dispatch('draftMessages/delete', {
          key: this.getDraftKey(previousChatId, mode, entityKind, contactId),
        });
      });
    },
    syncSelectedReplyChannel(conversation = this.currentChat) {
      if (
        this.canSwitchDirectReplyChannel &&
        this.directSwitchableChannels.length > 1
      ) {
        const matched = this.selectedReplyConversationId
          ? getCommunicationReplyChannel(
              { channels: this.directSwitchableChannels },
              this.selectedReplyConversationId,
              LINKED_CHANNEL_OPTIONS
            )
          : null;
        this.selectedReplyConversationId =
          matched?.channel_key ||
          this.currentDirectChannel?.channel_key ||
          null;
        return;
      }
      if (
        !conversation?.is_communication_thread &&
        !conversation?.is_draft &&
        !this.isAlternativeReply
      ) {
        this.selectedReplyConversationId = null;
        return;
      }

      // Nothing is chosen yet: the channel the dialog was opened from (the card lists the channels of the person), else the
      // channel of the last activity. A native call keeps its call action until a text channel is chosen.
      const channelChat = this.isAlternativeReply
        ? { channels: this.communicationChannels }
        : conversation;
      const currentChannel = this.selectedReplyConversationId
        ? getCommunicationReplyChannel(
            channelChat,
            this.selectedReplyConversationId,
            LINKED_CHANNEL_OPTIONS
          )
        : this.requestedReplyChannel(channelChat);
      const nextChannel =
        currentChannel ||
        (!this.alternativeVoiceChannel &&
          getCommunicationReplyChannel(
            channelChat,
            null,
            LINKED_CHANNEL_OPTIONS
          ));
      this.selectedReplyConversationId =
        nextChannel?.channel_key || nextChannel?.conversation_id || null;
    },
    requestedReplyChannel(conversation) {
      const inboxId = this.$route?.query?.[REPLY_INBOX_QUERY];
      if (!inboxId) return null;

      return (
        getCommunicationReplyChannels(
          conversation?.channels || [],
          LINKED_CHANNEL_OPTIONS
        ).find(channel => String(channel.inbox_id) === String(inboxId)) || null
      );
    },
    syncReplyModeWithSelectedChannel() {
      if (this.isOnPrivateNote) {
        return;
      }

      this.replyType = REPLY_EDITOR_MODES.REPLY;
    },
    selectReplyChannel(channelKey) {
      this.preserveExpandedOnChannelSwitch = true;
      this.isEmailReplyCollapsed = false;
      this.selectedReplyConversationId = channelKey;
      this.$nextTick(() => {
        this.preserveExpandedOnChannelSwitch = false;
      });
    },
    selectDirectReplyAction(action) {
      this.selectedDirectReplyAction =
        action || COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
    },
    decorateMessagePayload(messagePayload) {
      if (messagePayload.private && !this.isDraft) {
        if (!this.isCommunicationThreadConversation) {
          return {
            ...messagePayload,
            conversationId:
              this.currentChat?.id ?? messagePayload.conversationId,
          };
        }
        const targetConversationId = this.privateNoteTargetConversationId;
        if (!targetConversationId) {
          return {
            ...messagePayload,
            conversationId: null,
          };
        }
        const ownedChannel = (this.currentChat?.channels || []).find(
          channel =>
            !isDelegatedChannelForChat(channel, this.currentChat) &&
            !String(
              channel?.message_channel_key || channel?.channel_key || ''
            ).startsWith('inbox:') &&
            String(channel?.conversation_id) === String(targetConversationId)
        );
        if (ownedChannel) {
          return decoratePayloadWithCommunicationThread(
            {
              ...messagePayload,
              conversationId: targetConversationId,
            },
            this.currentChat,
            ownedChannel.channel_key || ownedChannel.conversation_id
          );
        }
        return {
          ...messagePayload,
          conversationId: targetConversationId,
        };
      }

      if (
        (this.isAlternativeReply || this.isDirectChannelSwitched) &&
        !this.isOnPrivateNote &&
        !messagePayload.private
      ) {
        return decoratePayloadWithCommunicationThread(
          messagePayload,
          {
            is_communication_thread: true,
            is_draft: true,
            person_contact_id:
              this.activeReplyChannel?.target_contact_id ||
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
      replyType = this.replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      return buildDraftKey({
        conversationId,
        replyType,
        entityKind,
        contactId,
      });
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
    captureAttachmentUploadContext() {
      return {
        conversationId: this.conversationIdByRoute,
        entityKind: this.draftEntityKind,
        contactId: this.currentContactId ?? null,
        replyType: this.replyType,

        isPrivate: this.isPrivate,
        draftKey: this.getDraftKey(),
        audioUploadGeneration: this.audioUploadGeneration,
      };
    },
    resolveDirectUploadConversationId(uploadContext = null) {
      const isPrivateUpload = Boolean(
        uploadContext ? uploadContext.isPrivate : this.isOnPrivateNote
      );
      if (isPrivateUpload) {
        return this.privateNoteTargetConversationId;
      }
      if (this.isCommunicationThreadConversation) {
        return this.conversationId;
      }
      return this.conversationId ?? this.currentChat?.id ?? null;
    },
    getEligibleAttachments(
      isPrivate = this.isPrivate,
      conversationId = this.conversationIdByRoute,
      attachments = this.attachedFiles,
      draftKey = this.getDraftKey()
    ) {
      return filterEligibleAttachments(attachments, {
        isPrivate: Boolean(isPrivate),
        conversationId,
        draftKey,
      });
    },
    saveDraftAttachments(
      conversationId = this.conversationIdByRoute,
      replyType = this.replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      if (this.isEditingMessage || !conversationId) return;
      const key = this.getDraftKey(
        conversationId,
        replyType,
        entityKind,
        contactId
      );
      const isPrivate = replyType === REPLY_EDITOR_MODES.NOTE;
      const eligible = this.getEligibleAttachments(
        isPrivate,
        conversationId,
        this.attachedFiles,
        key
      );
      if (eligible.length > 0) {
        this.draftAttachments[key] = [...eligible];
      } else {
        delete this.draftAttachments[key];
      }
    },
    restoreDraftAttachments(
      conversationId = this.conversationIdByRoute,
      replyType = this.replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      if (this.isEditingMessage || !conversationId) {
        this.attachedFiles = [];
        return;
      }
      const key = this.getDraftKey(
        conversationId,
        replyType,
        entityKind,
        contactId
      );
      const isPrivate = replyType === REPLY_EDITOR_MODES.NOTE;
      const stored = this.draftAttachments[key] || [];
      this.attachedFiles = this.getEligibleAttachments(
        isPrivate,
        conversationId,
        stored,
        key
      );
    },
    rebindAttachmentsToCurrentDraft(
      oldConversationId,
      oldMode,
      oldEntityKind = this.draftEntityKind,
      oldContactId = this.currentContactId
    ) {
      const oldKey = this.getDraftKey(
        oldConversationId,
        oldMode,
        oldEntityKind,
        oldContactId
      );
      const newKey = this.getDraftKey();
      const rebound = (this.attachedFiles || []).map(attachment => ({
        ...attachment,
        currentChatId: this.conversationIdByRoute,
        replyType: this.replyType,
        draftKey: newKey,
        isPrivate: this.isPrivate,
      }));
      this.attachedFiles = rebound;
      delete this.draftAttachments[oldKey];
      if (rebound.length > 0) {
        this.draftAttachments[newKey] = [...rebound];
      }
    },
    resetRecorderAndClearAttachments() {
      // Reset audio recorder UI state
      this.resetAudioRecorderInput();
      // Reset attached files
      this.attachedFiles = [];
      if (this.conversationIdByRoute) {
        delete this.draftAttachments[this.getDraftKey()];
      }
    },
    handleDraftEditorContextChange(
      [conversationId, mode, entityKind, contactId],
      [oldConversationId, oldMode, oldEntityKind, oldContactId]
    ) {
      const switchedChat =
        conversationId !== oldConversationId ||
        entityKind !== oldEntityKind ||
        String(contactId ?? '') !== String(oldContactId ?? '');
      if (switchedChat && this.isPromotedFrom(oldConversationId)) {
        // The first message or call promoted the same draft. Keep its text in the editor.
        this.discardStoredDraftOf(
          oldConversationId,
          oldEntityKind,
          oldContactId
        );
        this.rebindAttachmentsToCurrentDraft(
          oldConversationId,
          oldMode,
          oldEntityKind,
          oldContactId
        );
        return;
      }

      this.saveDraftAttachments(
        oldConversationId,
        oldMode,
        oldEntityKind,
        oldContactId
      );
      this.setToDraft(oldConversationId, oldMode, oldEntityKind, oldContactId);
      this.getFromDraft();
      if (switchedChat) {
        this.resetAudioRecorderInput(false);
        this.hideWhatsappTemplatesModal();
        this.hideWhatsappFlowsModal();
        this.hideContentTemplatesModal();
        this.syncEmailComposerCollapsedState();
      } else if (mode !== oldMode) {
        this.audioUploadGeneration += 1;
      }
      this.restoreDraftAttachments(conversationId, mode, entityKind, contactId);
    },

    syncActiveDraftContext(context = this.activeDraftContext) {
      if (!this.$store?.dispatch) return;
      const storeGetters = this.$store.getters;
      if (
        storeGetters &&
        'draftMessages/getReplyEditorMode' in storeGetters &&
        !('draftMessages/getActiveDraftContext' in storeGetters)
      ) {
        return;
      }
      this.$store.dispatch('draftMessages/setActiveDraftContext', context);
    },
    draftContext(
      conversationId = this.conversationIdByRoute,
      replyType = this.replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      return buildDraftContext({
        accountId: this.accountId,
        userId: this.currentUser?.id,
        conversationId,
        replyType,
        entityKind,
        contactId,
      });
    },
    ownsDraftContext(context) {
      return isOwnedDraftContext(context, this.draftContext());
    },
    readCurrentDraft() {
      return readOwnedDraft({
        getRecord: this.$store.getters['draftMessages/getRecord'],
        getMessage: this.$store.getters['draftMessages/get'],
        chat: this.currentChat,
        conversationId: this.conversationIdByRoute,
        replyType: this.replyType,

        entityKind: this.draftEntityKind,
        contactId: this.currentContactId,
        accountId: this.accountId,
        userId: this.currentUser?.id,
      });
    },
    saveDraft(
      conversationId,
      replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      if (
        this.isEditingMessage ||
        conversationId == null ||
        conversationId === ''
      ) {
        return;
      }
      if (this.message || this.message === '') {
        const key = this.getDraftKey(
          conversationId,
          replyType,
          entityKind,
          contactId
        );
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
          context: this.draftContext(
            conversationId,
            replyType,
            entityKind,
            contactId
          ),
          aiIdentity,
        });
      }
    },
    flushDraftBeforeStaleChunkRefresh() {
      if (this.isEditingMessage) return;
      this.saveDraft(this.conversationIdByRoute, this.replyType);
    },
    setToDraft(
      conversationId,
      replyType,
      entityKind = this.draftEntityKind,
      contactId = this.currentContactId
    ) {
      this.saveDraft(conversationId, replyType, entityKind, contactId);
      this.message = '';
    },
    getFromDraft() {
      if (this.isEditingMessage || !this.conversationIdByRoute) return;
      const { key, record, owned, message } = this.readCurrentDraft();
      this.clearCopilotAcceptedMessage();
      if (record?.context && !owned) {
        this.message = '';
        return;
      }
      this.message = this.toggleSignatureForDraft(message);
      if (
        owned &&
        this.replyType === REPLY_EDITOR_MODES.REPLY &&
        message &&
        typeof record?.aiIdentity?.suggestionRequestId === 'string' &&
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
    removeFromDraft(key = this.getDraftKey()) {
      if (this.conversationIdByRoute) {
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
        !this.isEmailComposerCollapsed &&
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
          this.isEmailReplyCollapsed = false;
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
    getTemplateChannelKey(channel) {
      if (!channel) return null;
      if (channel.channel_key) return String(channel.channel_key);
      if (channel.conversation_id != null) {
        return `conversation:${channel.conversation_id}`;
      }
      if (channel.inbox_id != null) {
        return `inbox:${channel.inbox_id}`;
      }
      return null;
    },
    getTemplateModalSession(kind) {
      if (kind === 'whatsappTemplates') return this.whatsappTemplatesSession;
      if (kind === 'whatsappFlows') return this.whatsappFlowsSession;
      if (kind === 'contentTemplates') return this.contentTemplatesSession;
      return null;
    },
    captureTemplateModalSession(kind) {
      this.templateModalSessionSeq += 1;
      const channel = this.activeReplyChannel;
      return {
        token: this.templateModalSessionSeq,
        kind,
        active: true,
        chatId: this.conversationIdByRoute,
        entityKind: this.draftEntityKind,
        contactId: this.currentContactId ?? null,
        inboxId: this.inboxId ?? null,
        channelKey:
          this.getTemplateChannelKey(channel) ??
          (this.selectedReplyConversationId != null
            ? String(this.selectedReplyConversationId)
            : null),
        conversationId: this.conversationId ?? null,
        usesReplyChannels: Boolean(
          this.usesReplyChannels || this.isCommunicationThreadConversation
        ),
      };
    },
    isTemplateChannelStillAvailable(session) {
      if (!session?.active) return false;
      if (this.isFirstSendInFlight) return false;
      if (this.isSelectedChannelReauthorizationRequired) return false;

      if (
        String(session.chatId ?? '') !==
          String(this.conversationIdByRoute ?? '') ||
        session.entityKind !== this.draftEntityKind ||
        String(session.contactId ?? '') !== String(this.currentContactId ?? '')
      ) {
        return false;
      }

      if (
        session.inboxId != null &&
        String(session.inboxId) !== String(this.inboxId ?? '')
      ) {
        return false;
      }

      const originatingInbox =
        session.inboxId != null
          ? this.$store.getters['inboxes/getInbox']?.(session.inboxId)
          : null;
      if (originatingInbox?.reauthorization_required) {
        return false;
      }

      if (session.usesReplyChannels) {
        const activeChannel = this.activeReplyChannel;
        if (!activeChannel) return false;

        if (
          activeChannel.reauthorization_required === true ||
          activeChannel.disabled_reason === 'reauthorization_required' ||
          activeChannel.disabled === true
        ) {
          return false;
        }

        if (
          session.inboxId != null &&
          String(activeChannel.inbox_id ?? '') !== String(session.inboxId)
        ) {
          return false;
        }

        const activeChannelKey = this.getTemplateChannelKey(activeChannel);
        if (
          session.channelKey &&
          activeChannelKey &&
          String(activeChannelKey) !== String(session.channelKey)
        ) {
          return false;
        }

        if (
          this.isCommunicationThreadConversation &&
          Array.isArray(this.currentChat?.channels)
        ) {
          const matchingRawChannel = this.currentChat.channels.find(channel => {
            if (!channel) return false;
            const rawKey = this.getTemplateChannelKey(channel);
            if (
              session.channelKey &&
              rawKey &&
              String(rawKey) === String(session.channelKey)
            ) {
              return true;
            }
            if (
              session.conversationId != null &&
              channel.conversation_id != null &&
              String(channel.conversation_id) === String(session.conversationId)
            ) {
              return true;
            }
            if (
              session.conversationId == null &&
              session.inboxId != null &&
              channel.conversation_id == null &&
              String(channel.inbox_id ?? '') === String(session.inboxId)
            ) {
              return true;
            }
            return false;
          });
          if (
            !matchingRawChannel ||
            matchingRawChannel.reauthorization_required === true ||
            matchingRawChannel.disabled_reason === 'reauthorization_required' ||
            matchingRawChannel.disabled === true
          ) {
            return false;
          }
        }
      }

      return true;
    },
    isTemplateModalSessionValid(session, kind) {
      const currentSession = this.getTemplateModalSession(kind);
      if (
        !session ||
        !currentSession ||
        session.token !== currentSession.token
      ) {
        return false;
      }
      if (!this.isTemplateChannelStillAvailable(session)) return false;
      if (kind === 'whatsappTemplates') {
        return Boolean(this.showWhatsappTemplates);
      }
      if (kind === 'whatsappFlows') {
        return Boolean(this.showWhatsappFlows);
      }
      if (kind === 'contentTemplates') {
        return Boolean(this.showContentTemplates);
      }
      return false;
    },
    resolveSubmittedSessionToken(submittedSession) {
      if (
        typeof submittedSession === 'number' ||
        typeof submittedSession === 'string'
      ) {
        return submittedSession;
      }
      if (submittedSession && typeof submittedSession === 'object') {
        return submittedSession.token ?? null;
      }
      return null;
    },
    canDispatchTemplateModalSend(kind, submittedSession) {
      const currentSession = this.getTemplateModalSession(kind);
      const submittedToken =
        this.resolveSubmittedSessionToken(submittedSession);
      if (!currentSession?.active || submittedToken == null) {
        return false;
      }
      if (String(submittedToken) !== String(currentSession.token)) {
        return false;
      }
      return this.isTemplateModalSessionValid(currentSession, kind);
    },
    openWhatsappTemplateModal() {
      if (
        this.isFirstSendInFlight ||
        this.isSelectedChannelReauthorizationRequired ||
        !this.showWhatsappTemplates
      )
        return;
      this.whatsappTemplatesSession =
        this.captureTemplateModalSession('whatsappTemplates');
      this.showWhatsAppTemplatesModal = true;
    },
    hideWhatsappTemplatesModal() {
      this.showWhatsAppTemplatesModal = false;
      if (this.whatsappTemplatesSession?.active) {
        this.whatsappTemplatesSession = {
          ...this.whatsappTemplatesSession,
          active: false,
        };
      }
    },
    openWhatsappFlowsModal() {
      if (
        this.isFirstSendInFlight ||
        this.isSelectedChannelReauthorizationRequired ||
        !this.showWhatsappFlows
      )
        return;
      this.whatsappFlowsSession =
        this.captureTemplateModalSession('whatsappFlows');
      this.showWhatsAppFlowsModal = true;
    },
    hideWhatsappFlowsModal() {
      this.showWhatsAppFlowsModal = false;
      if (this.whatsappFlowsSession?.active) {
        this.whatsappFlowsSession = {
          ...this.whatsappFlowsSession,
          active: false,
        };
      }
    },
    openContentTemplateModal() {
      if (
        this.isFirstSendInFlight ||
        this.isSelectedChannelReauthorizationRequired ||
        !this.showContentTemplates
      )
        return;
      this.contentTemplatesSession =
        this.captureTemplateModalSession('contentTemplates');
      this.showContentTemplatesModal = true;
    },
    hideContentTemplatesModal() {
      this.showContentTemplatesModal = false;
      if (this.contentTemplatesSession?.active) {
        this.contentTemplatesSession = {
          ...this.contentTemplatesSession,
          active: false,
        };
      }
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
          if (
            messagePayload.private &&
            !this.isDraft &&
            !messagePayload.conversationId
          ) {
            return;
          }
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
      if (
        this.showReplyHead &&
        this.isDefaultEditorMode &&
        this.$refs.replyEmailHead &&
        typeof this.$refs.replyEmailHead.validate === 'function' &&
        !this.$refs.replyEmailHead.validate()
      ) {
        this.isEmailReplyCollapsed = false;
        return;
      }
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
      if (
        messagePayload?.private &&
        this.isCommunicationThreadConversation &&
        !this.isDraft &&
        !this.privateNoteTargetConversationId
      )
        return;
      if (
        this.hasNoThreadChannels &&
        !(messagePayload?.private && this.privateNoteTargetConversationId)
      )
        return;

      const sentDraftKey = this.getDraftKey();
      const payload = this.decorateMessagePayload(messagePayload);
      if (
        !payload.conversationId &&
        !payload.communicationThreadId &&
        !payload.person_contact_id
      ) {
        return;
      }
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
        if (
          !payload.private &&
          (this.isAlternativeReply ||
            this.isDirectChannelSwitched ||
            this.activeReplyChannel?.target_contact_id) &&
          sentMessage?.communication_thread_id &&
          String(sentMessage.communication_thread_id) !==
            String(this.currentChat?.id)
        ) {
          const thread = await this.$store.dispatch('getCommunicationThread', {
            conversationId: sentMessage.communication_thread_id,
            ensureVisible: true,
          });
          if (thread)
            await this.$store.dispatch('setActiveChat', { data: thread });
        }
        emitter.emit(BUS_EVENTS.MESSAGE_SENT);
        emitter.emit(BUS_EVENTS.SCROLL_TO_MESSAGE, { force: true });
        this.removeFromDraft(sentDraftKey);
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
    async onSendWhatsAppReply(messagePayload, submittedSession) {
      if (
        !this.canDispatchTemplateModalSend(
          'whatsappTemplates',
          submittedSession
        )
      ) {
        if (!this.isWhatsappTemplatesModalValid) {
          this.hideWhatsappTemplatesModal();
        }
        return;
      }
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideWhatsappTemplatesModal();
    },
    async onSendWhatsAppFlow(messagePayload, submittedSession) {
      if (
        !this.canDispatchTemplateModalSend('whatsappFlows', submittedSession)
      ) {
        if (!this.isWhatsappFlowsModalValid) {
          this.hideWhatsappFlowsModal();
        }
        return;
      }
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideWhatsappFlowsModal();
    },
    async onSendContentTemplateReply(messagePayload, submittedSession) {
      if (
        !this.canDispatchTemplateModalSend('contentTemplates', submittedSession)
      ) {
        if (!this.isContentTemplatesModalValid) {
          this.hideContentTemplatesModal();
        }
        return;
      }
      this.sendMessage({
        conversationId: this.conversationId,
        ...messagePayload,
      });
      this.hideContentTemplatesModal();
    },
    switchToPrivateNote() {
      this.setReplyMode(REPLY_EDITOR_MODES.NOTE);
    },

    setReplyMode(mode = REPLY_EDITOR_MODES.REPLY) {
      if (this.isEditingMessage && mode !== REPLY_EDITOR_MODES.REPLY) {
        return;
      }

      if (this.isRecordingAudio) {
        this.toggleAudioRecorder();
      }

      const wasCollapsed = this.isEmailReplyCollapsed;
      this.isEmailReplyCollapsed = false;
      this.replyType = mode;

      if (wasCollapsed) {
        this.$nextTick(() => {
          const pos =
            mode === REPLY_EDITOR_MODES.REPLY && this.isSignatureEnabledForInbox
              ? 'start'
              : 'end';
          this.messageEditor?.focusEditorInputField(pos);
        });
      }
    },

    clearEditorSelection() {
      this.updateEditorSelectionWith = '';
    },
    addIntoEditor(content) {
      this.isEmailReplyCollapsed = false;
      this.updateEditorSelectionWith = content;
      this.onFocus();
    },
    executeCopilotAction(action, data) {
      this.isEmailReplyCollapsed = false;
      this.copilot.execute(action, data, {
        context: this.currentCopilotComposerContext,
      });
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
      if (this.conversationIdByRoute) {
        delete this.draftAttachments[this.getDraftKey()];
      }
      this.isRecordingAudio = false;
      this.resetReplyToMessage();
      this.resetAudioRecorderInput();
    },
    clearEmailField() {
      this.ccEmails = '';
      this.bccEmails = '';
      this.toEmails = '';
      this.emailSubject = '';
      this.resetEmailFieldsDirty();
    },
    resetEmailFieldsDirty() {
      this.emailFieldsDirty = {
        to: false,
        cc: false,
        bcc: false,
        subject: false,
      };
    },
    onToEmailsUpdate(value) {
      if (value !== this.toEmails) {
        this.emailFieldsDirty.to = true;
      }
      this.toEmails = value;
    },
    onCcEmailsUpdate(value) {
      if (value !== this.ccEmails) {
        this.emailFieldsDirty.cc = true;
      }
      this.ccEmails = value;
    },
    onBccEmailsUpdate(value) {
      if (value !== this.bccEmails) {
        this.emailFieldsDirty.bcc = true;
      }
      this.bccEmails = value;
    },
    onEmailSubjectUpdate(value) {
      if (value !== this.emailSubject) {
        this.emailFieldsDirty.subject = true;
      }
      this.emailSubject = value;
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
      } else if (
        this.copilot.canAccept.value ||
        this.copilot.showEditor.value
      ) {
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
      this.audioUploadGeneration += 1;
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
    attachFile({ blob, file, uploadContext } = {}) {
      const context = uploadContext || this.captureAttachmentUploadContext();
      const isRecordedAudio = Boolean(file?.isRecordedAudio);
      const isAudioUploadStillValid = () =>
        !this.isUnmounted &&
        !this.isEditingMessage &&
        context.audioUploadGeneration === this.audioUploadGeneration &&
        context.draftKey === this.getDraftKey() &&
        context.entityKind === this.draftEntityKind &&
        String(context.contactId ?? '') ===
          String(this.currentContactId ?? '') &&
        String(context.conversationId) === String(this.conversationIdByRoute) &&
        Boolean(context.isPrivate) === Boolean(this.isPrivate);

      if (isRecordedAudio && !isAudioUploadStillValid()) {
        return;
      }

      const reader = new FileReader();
      let readerFailedOrAborted = false;
      let readerHandled = false;

      const handleReaderFailure = () => {
        readerFailedOrAborted = true;
        if (
          isRecordedAudio &&
          context.audioUploadGeneration === this.audioUploadGeneration
        ) {
          this.hasRecordedAudio = false;
        }
      };

      const handleReaderLoad = () => {
        if (
          readerHandled ||
          readerFailedOrAborted ||
          this.isUnmounted ||
          reader.error ||
          reader.result == null
        ) {
          return;
        }
        readerHandled = true;

        const attachment = {
          currentChatId: context.conversationId,
          replyType: context.replyType,
          draftKey: context.draftKey,
          resource: blob || file,
          isPrivate: Boolean(context.isPrivate),
          thumb: reader.result,
          blobSignedId: blob ? blob.signed_id : undefined,
          isRecordedAudio,
        };
        const targetDraftKey = context.draftKey;
        const isSameActiveDraft =
          !this.isEditingMessage &&
          targetDraftKey === this.getDraftKey() &&
          context.entityKind === this.draftEntityKind &&
          String(context.contactId ?? '') ===
            String(this.currentContactId ?? '') &&
          String(context.conversationId) ===
            String(this.conversationIdByRoute) &&
          Boolean(context.isPrivate) === Boolean(this.isPrivate);

        if (isRecordedAudio) {
          if (!isAudioUploadStillValid()) {
            return;
          }
          this.attachedFiles.push(attachment);
          if (targetDraftKey) {
            this.draftAttachments[targetDraftKey] = [...this.attachedFiles];
          }
          return;
        }

        if (isSameActiveDraft) {
          this.attachedFiles.push(attachment);
          if (targetDraftKey) {
            this.draftAttachments[targetDraftKey] = [...this.attachedFiles];
          }
        } else if (targetDraftKey) {
          const existing = this.draftAttachments[targetDraftKey] || [];
          this.draftAttachments[targetDraftKey] = [...existing, attachment];
        }
      };

      reader.onerror = handleReaderFailure;
      reader.onabort = handleReaderFailure;
      reader.onload = handleReaderLoad;
      reader.onloadend = () => {
        if (isRecordedAudio) return;
        handleReaderLoad();
      };
      reader.readAsDataURL(file.file);
    },
    removeAttachment(attachments) {
      this.attachedFiles = attachments;
      this.saveDraftAttachments();
    },
    setReplyToInPayload(payload) {
      const targetReplyId = this.inReplyTo?.id;
      if (targetReplyId) {
        return {
          ...payload,
          contentAttributes: {
            ...payload.contentAttributes,
            in_reply_to: targetReplyId,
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
      const eligibleAttachments = filterEligibleAttachments(
        this.attachedFiles,
        {
          isPrivate: false,
          conversationId: this.conversationIdByRoute,
          draftKey: this.getDraftKey?.(
            this.conversationIdByRoute,
            REPLY_EDITOR_MODES.REPLY
          ),
        }
      );

      if (eligibleAttachments.length) {
        let caption =
          this.isAnInstagramChannel || this.isATiktokChannel ? '' : message;
        eligibleAttachments.forEach(attachment => {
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

      const hasNoAttachments = !eligibleAttachments.length;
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
      const targetConversationId =
        this.isPrivate &&
        !this.isCommunicationThreadConversation &&
        !this.isDraft
          ? (this.currentChat?.id ?? null)
          : this.conversationId;
      const eligibleAttachments = filterEligibleAttachments(
        this.attachedFiles,
        {
          isPrivate: Boolean(this.isPrivate),
          conversationId: this.conversationIdByRoute,
          draftKey: this.getDraftKey?.(),
        }
      );

      let messagePayload = {
        conversationId: targetConversationId,
        message: messageWithQuote,
        private: this.isPrivate,
        sender: this.sender,
      };
      messagePayload = this.setReplyToInPayload(messagePayload);
      messagePayload = this.setVoiceNoteInPayload(
        messagePayload,
        eligibleAttachments
      );

      if (eligibleAttachments.length) {
        messagePayload.files = [];
        eligibleAttachments.forEach(attachment => {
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

      if (
        this.isAnEmailChannel &&
        !this.isOnPrivateNote &&
        this.emailFieldsDirty.subject &&
        this.emailSubject.trim()
      ) {
        messagePayload.mailSubject = this.emailSubject.trim();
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

      const targetEmail = this.inReplyTo?.id ? this.inReplyTo : this.lastEmail;
      const { cc, bcc, to } = getRecipients(
        targetEmail,
        conversationContact,
        inboxEmail,
        forwardToEmail
      );

      if (!this.emailFieldsDirty.to) {
        this.toEmails = to.join(', ');
      }
      if (!this.emailFieldsDirty.cc) {
        this.ccEmails = cc.join(', ');
      }
      if (!this.emailFieldsDirty.bcc) {
        this.bccEmails = bcc.join(', ');
      }
      if (!this.emailFieldsDirty.subject) {
        this.emailSubject = this.resolveDefaultEmailSubject();
      }
    },
    resolveDefaultEmailSubject() {
      const targetEmail = this.inReplyTo?.id ? this.inReplyTo : this.lastEmail;
      const subject =
        targetEmail?.content_attributes?.email?.subject ||
        this.currentChat?.additional_attributes?.mail_subject ||
        '';
      const trimmed = typeof subject === 'string' ? subject.trim() : '';
      return this.inReplyTo?.id && trimmed && !/^re:\s*/i.test(trimmed)
        ? `Re: ${trimmed}`
        : trimmed;
    },
    syncEmailComposerCollapsedState() {
      if (!this.canCollapseEmailComposer) {
        this.isEmailReplyCollapsed = false;
        return;
      }
      this.isEmailReplyCollapsed = !this.hasUnsentEmailDraft;
    },
    collapseEmailReplyComposer() {
      if (!this.canCollapseEmailComposer) return;
      this.saveDraft(this.conversationIdByRoute, this.replyType);
      this.isEmailReplyCollapsed = true;
    },
    expandEmailReplyComposer({ focus = true } = {}) {
      this.isEmailReplyCollapsed = false;
      if (focus) {
        this.$nextTick(() => {
          if (this.$refs.replyEmailHead)
            this.$refs.replyEmailHead.isExpanded = true;
          const pos = this.isSignatureEnabledForInbox ? 'start' : 'end';
          this.messageEditor?.focusEditorInputField(pos);
        });
      }
    },
    openPrivateNoteFromCollapsed() {
      this.isEmailReplyCollapsed = false;
      this.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      this.$nextTick(() => {
        this.messageEditor?.focusEditorInputField('end');
      });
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
      if (this.isAnEmailChannel) this.setCCAndToEmailsFromLastChat();
    },
    onReplyToMessage() {
      if (this.isEditingMessage) {
        return;
      }

      this.fetchAndSetReplyTo();
      if (this.inReplyTo) {
        this.isEmailReplyCollapsed = false;
        this.$nextTick(() => {
          if (this.$refs.replyEmailHead)
            this.$refs.replyEmailHead.isExpanded = true;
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
        this.isEmailReplyCollapsed = false;
        this.saveDraft(this.conversationIdByRoute, this.replyType);
        this.saveDraftAttachments(this.conversationIdByRoute, this.replyType);
        if (this.inReplyTo?.id) {
          this.resetReplyToMessage();
        }

        this.resetAudioRecorderInput(false);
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
      this.restoreDraftAttachments();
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
    resetAudioRecorderInput(clearRecordedAttachments = true) {
      this.audioUploadGeneration += 1;
      this.recordingAudioDurationText = '00:00';
      this.isRecordingAudio = false;
      this.recordingAudioState = '';
      this.hasRecordedAudio = false;
      if (clearRecordedAttachments) {
        // Only clear the recorded audio when we click toggle button.
        this.attachedFiles = this.attachedFiles.filter(
          file => !file?.isRecordedAudio
        );
        this.saveDraftAttachments();
      }
    },
    toggleEditorSize() {
      this.$emit('toggleEditorSize');
      this.$nextTick(() => this.messageEditor?.focusEditorInputField());
    },
    onSubmitCopilotReply() {
      if (!this.copilot.canAccept.value || this.copilot.suggestionStale?.value)
        return;
      const currentContext = this.currentCopilotComposerContext;
      if (
        this.copilot.trackedComposerContext?.value &&
        !isMatchingCopilotContext(
          this.copilot.trackedComposerContext.value,
          currentContext
        )
      ) {
        this.copilot.detach();
        return;
      }
      const acceptedMessage = this.copilot.accept(currentContext);
      if (acceptedMessage == null) return;
      this.isEmailReplyCollapsed = false;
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
  <ReplyBoxBanner
    :message="isEmailComposerMode ? emailCollapsedPreview : message"
    :is-on-private-note="isOnPrivateNote"
  />
  <CopilotSuggestionNotice
    v-if="showSuggestionNotice"
    :notice="copilot.suggestionNotice.value"
    :stale="copilot.suggestionStale.value"
    @dismiss="copilot.dismissNotice"
    @retry="copilot.retrySuggestion"
  />
  <div ref="replyEditor" class="reply-box" :class="replyBoxClass">
    <div
      v-if="isEmailComposerCollapsed"
      class="flex items-center justify-between gap-2 px-3 py-2"
      data-test-id="email-reply-collapsed-bar"
    >
      <NextButton
        type="button"
        variant="ghost"
        color="slate"
        size="sm"
        justify="start"
        icon="i-lucide-reply"
        class="min-w-0 flex-1 text-left font-normal text-n-slate-11"
        data-test-id="email-reply-expand-trigger"
        @click="expandEmailReplyComposer()"
      >
        <span
          v-if="emailCollapsedPreview"
          class="min-w-0 truncate text-n-slate-12"
          data-test-id="email-reply-collapsed-draft"
        >
          <span class="font-medium text-n-slate-11">
            {{ $t('CONVERSATION.REPLYBOX.EMAIL_COMPOSER.DRAFT_PREFIX') }}
          </span>
          {{ emailCollapsedPreview }}
        </span>
        <span v-else class="min-w-0 truncate">
          {{ $t('CONVERSATION.REPLYBOX.EMAIL_COMPOSER.COLLAPSED_PLACEHOLDER') }}
        </span>
      </NextButton>
      <div class="flex shrink-0 items-center gap-1">
        <NextButton
          type="button"
          variant="ghost"
          color="slate"
          size="sm"
          icon="i-lucide-lock"
          :label="$t('CONVERSATION.REPLYBOX.EMAIL_COMPOSER.PRIVATE_NOTE_SHORT')"
          class="shrink-0 text-n-slate-11"
          data-test-id="email-reply-collapsed-note-button"
          @click="openPrivateNoteFromCollapsed"
        />
        <NextButton
          type="button"
          variant="ghost"
          color="slate"
          size="sm"
          icon="i-lucide-chevron-up"
          class="shrink-0 text-n-slate-11"
          :aria-label="$t('CONVERSATION.REPLYBOX.EMAIL_COMPOSER.EXPAND')"
          :title="$t('CONVERSATION.REPLYBOX.EMAIL_COMPOSER.EXPAND')"
          data-test-id="email-reply-expand-button"
          @click="expandEmailReplyComposer()"
        />
      </div>
    </div>
    <div v-show="!isEmailComposerCollapsed" data-test-id="reply-box-body">
      <ReplyTopPanel
        :mode="replyType"
        :conversation-id="copilotConversationId"
        :disabled="
          (copilot.isActive.value &&
            (copilot.isGenerating.value || !copilot.isContentReady.value)) ||
          showAudioRecorderEditor
        "
        :is-editor-disabled="isEditorDisabled"
        :show-copilot-actions="!isDraft"
        :show-collapse-button="canCollapseEmailComposer"
        :is-message-length-reaching-threshold="isMessageLengthReachingThreshold"
        :characters-remaining="charactersRemaining"
        :editor-content="message"
        @set-reply-mode="setReplyMode"
        @toggle-editor-size="toggleEditorSize"
        @toggle-copilot="copilot.toggleEditor"
        @execute-copilot-action="executeCopilotAction"
        @collapse-composer="collapseEmailReplyComposer"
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
            :email="isAnEmailChannel"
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
            ref="replyEmailHead"
            :cc-emails="ccEmails"
            :bcc-emails="bccEmails"
            :to-emails="toEmails"
            :subject="emailSubject"
            :conversation-id="conversationId"
            @update:cc-emails="onCcEmailsUpdate"
            @update:bcc-emails="onBccEmailsUpdate"
            @update:to-emails="onToEmailsUpdate"
            @update:subject="onEmailSubjectUpdate"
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
          <!-- Layer 1: unified calm 1-line state inside composer on Reply tab -->
          <div
            v-if="
              composerUnavailableState &&
              !isCopilotPanelOpen &&
              !showAudioRecorderEditor
            "
            class="flex items-start gap-2 py-3 text-sm"
            :class="
              composerUnavailableState.tone === 'danger'
                ? 'text-n-ruby-11'
                : 'text-n-slate-11'
            "
            data-testid="composer-unavailable-state"
            :data-state-type="composerUnavailableState.type"
            :data-test-id="
              composerUnavailableState.type === 'whatsapp_template'
                ? 'whatsapp-template-only-notice'
                : undefined
            "
          >
            <span
              :class="[
                composerUnavailableState.icon,
                composerUnavailableState.tone === 'danger'
                  ? 'text-n-ruby-11'
                  : 'text-n-slate-10',
              ]"
              class="mt-0.5 size-4 flex-shrink-0"
              aria-hidden="true"
            />
            <p class="mb-0 min-w-0 leading-snug">
              {{ composerUnavailableState.message }}
              <a
                v-if="
                  composerUnavailableState.linkUrl &&
                  composerUnavailableState.linkText
                "
                :href="composerUnavailableState.linkUrl"
                rel="noopener noreferrer nofollow"
                target="_blank"
                class="ml-1 underline text-n-slate-11 hover:text-n-slate-12"
              >
                {{ composerUnavailableState.linkText }}
              </a>
            </p>
          </div>
          <WootMessageEditor
            v-else-if="!isCopilotPanelOpen && !showAudioRecorderEditor"
            ref="messageEditor"
            v-model="message"
            :conversation-id="conversationId"
            :copilot-conversation-id="copilotConversationId"
            :editor-id="editorStateId"
            :focus-on-mount="false"
            class="input popover-prosemirror-menu"
            :class="{ 'email-auto-grow-editor': isEmailComposerMode }"
            compact
            :is-private="isPrivate"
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
          :enable-whats-app-templates="
            showWhatsappTemplates && !isEditingMessage
          "
          :enable-whats-app-flows="showWhatsappFlows && !isEditingMessage"
          :enable-content-templates="showContentTemplates && !isEditingMessage"
          :inbox="inbox"
          :is-on-private-note="isOnPrivateNote"
          :is-recording-audio="isRecordingAudio"
          :is-send-disabled="isReplyButtonDisabled"
          :is-note="isPrivate"
          :is-editor-disabled="isEditorDisabled"
          :is-template-only="isWhatsappTemplateOnly"
          :unavailable-state-type="composerUnavailableState?.type || ''"
          :on-file-upload="onFileUpload"
          :on-send="onSendReply"
          :contact-id="voiceCallContactId"
          :contact-phone="voiceCallPhone"
          :conversation-type="conversationType"
          :recording-audio-duration-text="recordingAudioDurationText"
          :recording-audio-state="recordingAudioState"
          :send-button-text="replyButtonLabel"
          :show-communication-channel-selector="
            showCommunicationChannelSelector
          "
          :reserve-reply-channel-slot="reserveReplyChannelSlot"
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
          @edit-contact="showContactEditModal = true"
          @switch-to-private-note="switchToPrivateNote"
        />
      </Transition>
    </div>

    <WhatsappTemplates
      :key="whatsappTemplatesModalKey"
      :inbox-id="whatsappTemplatesModalInboxId"
      :session-token="whatsappTemplatesModalSessionToken"
      :show="isWhatsappTemplatesModalVisible"
      @on-send="onSendWhatsAppReply"
      @cancel="hideWhatsappTemplatesModal"
    />

    <SendWhatsAppFlowModal
      :key="whatsappFlowsModalKey"
      :inbox-id="whatsappFlowsModalInboxId"
      :session-token="whatsappFlowsModalSessionToken"
      :show="isWhatsappFlowsModalVisible"
      @on-send="onSendWhatsAppFlow"
      @cancel="hideWhatsappFlowsModal"
    />

    <EditContact
      v-if="showContactEditModal"
      v-model:show="showContactEditModal"
      :contact="currentContact"
    />

    <ContentTemplates
      :key="contentTemplatesModalKey"
      :inbox-id="contentTemplatesModalInboxId"
      :session-token="contentTemplatesModalSessionToken"
      :show="isContentTemplatesModalVisible"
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

  &.is-email-composer {
    :deep(.email-auto-grow-editor .ProseMirror-woot-style) {
      min-height: 2.75rem;
      max-height: max(14rem, var(--editor-height, 14rem));
      height: auto;
      overflow-y: auto;
    }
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
