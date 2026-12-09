import { shallowMount } from '@vue/test-utils';
import { useAlert } from 'dashboard/composables';
import fileUploadMixin from 'dashboard/mixins/fileUploadMixin';
import {
  checkFileSizeLimit,
  isFileTypeAllowedForChannel,
} from 'shared/helpers/FileHelper';
import { reactive } from 'vue';
import { DirectUpload } from 'activestorage';

vi.mock('shared/helpers/FileHelper', () => ({
  checkFileSizeLimit: vi.fn(),
  isFileTypeAllowedForChannel: vi.fn(),
  resolveMaximumFileUploadSize: vi.fn(value => Number(value) || 40),
  resolveConversationUploadLimit: vi.fn(() => 25),
  DEFAULT_MAXIMUM_FILE_UPLOAD_SIZE: 40,
}));

vi.mock('activestorage', () => ({
  DirectUpload: vi.fn().mockImplementation(() => ({
    create: vi.fn(),
  })),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

describe('FileUploadMixin', () => {
  let wrapper;
  let attachFileSpy;
  let mockGlobalConfig;
  let mockCurrentChat;
  let mockCurrentUser;

  beforeEach(() => {
    vi.clearAllMocks();
    mockGlobalConfig = reactive({
      directUploadsEnabled: true,
      maximumFileUploadSize: 40,
    });

    mockCurrentChat = reactive({
      id: 456,
    });

    mockCurrentUser = reactive({
      access_token: 'token',
    });
    attachFileSpy = vi.fn();

    wrapper = shallowMount(
      {
        mixins: [fileUploadMixin],
        data() {
          return {
            globalConfig: mockGlobalConfig,
            currentChat: mockCurrentChat,
            currentUser: mockCurrentUser,
            isATwilioSMSChannel: false,
          };
        },
        methods: {
          attachFile: (...args) => attachFileSpy(...args),
          showAlert: vi.fn(),
          $t: msg => msg,
        },
        template: '<div />',
      },
      {
        global: {
          mocks: {
            $store: {
              getters: {
                getCurrentAccountId: 1,
              },
            },
          },
        },
      }
    );
    checkFileSizeLimit.mockReturnValue(true);
    isFileTypeAllowedForChannel.mockReturnValue(true);
  });

  it('should call onDirectFileUpload when direct uploads are enabled', () => {
    wrapper.vm.onDirectFileUpload = vi.fn();
    wrapper.vm.onFileUpload({});
    expect(wrapper.vm.onDirectFileUpload).toHaveBeenCalledWith({});
  });

  it('should call onIndirectFileUpload when direct uploads are disabled', () => {
    wrapper.vm.globalConfig.directUploadsEnabled = false;
    wrapper.vm.onIndirectFileUpload = vi.fn();
    wrapper.vm.onFileUpload({});
    expect(wrapper.vm.onIndirectFileUpload).toHaveBeenCalledWith({});
  });

  describe('onDirectFileUpload', () => {
    it('returns early if no file is provided', () => {
      const returnValue = wrapper.vm.onDirectFileUpload(null);
      expect(returnValue).toBeUndefined();
    });

    it('shows an alert if the file size exceeds the maximum limit', () => {
      const fakeFile = { size: 999999999 };
      checkFileSizeLimit.mockReturnValue(false); // Mock exceeding file size
      wrapper.vm.onDirectFileUpload(fakeFile);
      expect(useAlert).toHaveBeenCalledWith(expect.any(String));
    });

    it('captures uploadContext at selection time and passes it to attachFile when direct upload finishes', () => {
      let createCallback;
      DirectUpload.mockImplementationOnce(() => ({
        create: cb => {
          createCallback = cb;
        },
      }));
      const capturedContext = {
        conversationId: 456,
        replyType: 'NOTE',
        isPrivate: true,
        draftKey: 'draft-456-NOTE',
      };
      wrapper.vm.captureAttachmentUploadContext = vi
        .fn()
        .mockReturnValue(capturedContext);

      const fakeFile = {
        name: 'secret.pdf',
        type: 'application/pdf',
        size: 1000,
        file: new File(['secret'], 'secret.pdf', { type: 'application/pdf' }),
      };
      wrapper.vm.onDirectFileUpload(fakeFile);

      // Simulate switching context before DirectUpload finishes
      wrapper.vm.captureAttachmentUploadContext.mockReturnValue({
        conversationId: 456,
        replyType: 'REPLY',
        isPrivate: false,
        draftKey: 'draft-456-REPLY',
      });

      const blob = { signed_id: 'signed-secret-123' };
      createCallback(null, blob);

      expect(attachFileSpy).toHaveBeenCalledWith({
        file: fakeFile,
        blob,
        uploadContext: capturedContext,
      });
    });

    it('blocks unsupported file types before direct upload', () => {
      const fakeFile = {
        name: 'company-signing.pfx',
        type: 'application/xml',
        size: 1000,
      };
      isFileTypeAllowedForChannel.mockReturnValue(false);

      wrapper.vm.onDirectFileUpload(fakeFile);

      expect(useAlert).toHaveBeenCalledWith(
        'CONVERSATION.FILE_TYPE_NOT_SUPPORTED'
      );
      expect(checkFileSizeLimit).not.toHaveBeenCalled();
    });

    it('uses resolveDirectUploadConversationId instead of currentChat.id when provided', () => {
      DirectUpload.mockImplementationOnce(() => ({ create: vi.fn() }));
      wrapper.vm.resolveDirectUploadConversationId = vi.fn(() => 88);
      const fakeFile = {
        name: 'note.pdf',
        type: 'application/pdf',
        size: 1000,
        file: new File(['pdf'], 'note.pdf', { type: 'application/pdf' }),
      };

      wrapper.vm.onDirectFileUpload(fakeFile);

      expect(DirectUpload).toHaveBeenCalledWith(
        fakeFile.file,
        '/api/v1/accounts/1/conversations/88/direct_uploads',
        expect.any(Object)
      );
    });

    it('does not start DirectUpload with thread id when resolveDirectUploadConversationId returns null', () => {
      wrapper.vm.resolveDirectUploadConversationId = vi.fn(() => null);
      wrapper.vm.isPrivateNoteUnavailable = true;
      const fakeFile = {
        name: 'note.pdf',
        type: 'application/pdf',
        size: 1000,
        file: new File(['pdf'], 'note.pdf', { type: 'application/pdf' }),
      };

      wrapper.vm.onDirectFileUpload(fakeFile);

      expect(DirectUpload).not.toHaveBeenCalled();
      expect(useAlert).toHaveBeenCalledWith(
        'CONVERSATION.COMPOSER_STATE.PRIVATE_NOTE_UNAVAILABLE'
      );
    });
  });

  describe('onIndirectFileUpload', () => {
    it('returns early if no file is provided', () => {
      const returnValue = wrapper.vm.onIndirectFileUpload(null);
      expect(returnValue).toBeUndefined();
    });

    it('shows an alert if the file size exceeds the maximum limit', () => {
      const fakeFile = { size: 999999999 };
      checkFileSizeLimit.mockReturnValue(false); // Mock exceeding file size
      wrapper.vm.onIndirectFileUpload(fakeFile);
      expect(useAlert).toHaveBeenCalledWith(expect.any(String));
    });

    it('blocks unsupported file types before indirect upload', () => {
      const fakeFile = {
        name: 'company-signing.bin',
        type: 'application/x-pkcs12',
        size: 1000,
      };
      isFileTypeAllowedForChannel.mockReturnValue(false);

      wrapper.vm.onIndirectFileUpload(fakeFile);

      expect(useAlert).toHaveBeenCalledWith(
        'CONVERSATION.FILE_TYPE_NOT_SUPPORTED'
      );
      expect(checkFileSizeLimit).not.toHaveBeenCalled();
    });
  });
});
