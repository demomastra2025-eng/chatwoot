import { describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';

import AttachmentChips from './AttachmentChips.vue';
import AudioChip from './Audio.vue';
import FileChip from './File.vue';
import { createAttachmentAvailability } from 'dashboard/composables/useAttachmentAvailability';

vi.mock('../provider.js', () => ({
  useMessageContext: () => ({
    orientation: { value: 'left' },
    conversationId: { value: 7 },
  }),
}));
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '3' } }),
}));

const createWrapper = attachments =>
  shallowMount(AttachmentChips, {
    props: { attachments },
    global: {
      mocks: { $t: key => key },
    },
  });

describe('AttachmentChips', () => {
  it('shows a note and keeps the transcript of a file purged by an administrator', () => {
    const wrapper = createWrapper([
      {
        id: 1,
        fileType: 'audio',
        dataUrl: '',
        filePurged: true,
        transcribedText: 'Voice message words',
      },
    ]);

    const purged = wrapper.find('[data-attachment-purged]');
    expect(purged.exists()).toBe(true);
    expect(purged.text()).toContain('CONVERSATION.ATTACHMENT_FILE_PURGED');
    expect(purged.text()).toContain('Voice message words');
    expect(wrapper.findComponent(AudioChip).exists()).toBe(false);
  });

  it('shows parsed document text of a purged file', () => {
    const wrapper = createWrapper([
      { id: 2, fileType: 'file', filePurged: true, parsedText: 'Invoice text' },
    ]);

    expect(wrapper.find('[data-attachment-purged]').text()).toContain(
      'Invoice text'
    );
  });

  it('keeps rendering regular attachments as chips', () => {
    const wrapper = createWrapper([
      { id: 3, fileType: 'file', dataUrl: 'https://example.test/a.pdf' },
    ]);

    expect(wrapper.find('[data-attachment-purged]').exists()).toBe(false);
    expect(wrapper.findAllComponents(FileChip)).toHaveLength(1);
  });

  it('removes a stale file link from the open message when a refresh confirms purge', async () => {
    const attachment = {
      id: 81006,
      fileType: 'file',
      dataUrl: 'https://media.example.test/previously-valid.pdf',
    };
    const wrapper = createWrapper([attachment]);
    const availability = createAttachmentAvailability({
      attachment: ref(attachment),
      dispatch: vi
        .fn()
        .mockResolvedValue([
          { id: attachment.id, file_purged: true, data_url: '', thumb_url: '' },
        ]),
      getIdentity: () => ({
        accountId: '3',
        routeFullPath: '/app/accounts/3/conversations/7',
        selectedChatId: 7,
        selectedChatType: 'conversation',
        isCommunicationThread: false,
      }),
    });

    await availability.refreshAfterMediaFailure();

    expect(wrapper.findComponent(FileChip).exists()).toBe(false);
    expect(wrapper.find('[data-attachment-purged]').exists()).toBe(true);
    expect(wrapper.text()).not.toContain(attachment.dataUrl);
  });

  it('guards purged audio transcripts against raw JSON while keeping benign speech and document text intact', () => {
    const corruptedAudio = createWrapper([
      {
        id: 10,
        fileType: 'audio',
        filePurged: true,
        transcribedText: '{"segments":[{"id":0,"text":"leak',
      },
    ]);
    expect(corruptedAudio.find('[data-attachment-purged]').text()).toContain(
      'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
    );
    expect(corruptedAudio.text()).not.toContain('segments');

    const benignAudio = createWrapper([
      {
        id: 11,
        fileType: 'audio',
        filePurged: true,
        transcribedText: '{пауза} Да, подтверждаю.',
      },
    ]);
    expect(benignAudio.find('[data-attachment-purged]').text()).toContain(
      '{пауза} Да, подтверждаю.'
    );

    const jsonDoc = createWrapper([
      {
        id: 12,
        fileType: 'file',
        filePurged: true,
        parsedText: '{"invoice_id": 42}',
      },
    ]);
    expect(jsonDoc.find('[data-attachment-purged]').text()).toContain(
      '{"invoice_id": 42}'
    );

    const serverCorruptedAudio = createWrapper([
      {
        id: 13,
        fileType: 'audio',
        file_purged: true,
        transcribed_text: '',
        transcript_corrupted: true,
      },
    ]);
    expect(
      serverCorruptedAudio.find('[data-attachment-purged]').text()
    ).toContain('CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE');
  });

  it('selects the first non-blank document text when parsed_text is empty and preserves transcribed_text priority', () => {
    const emptyParsedWithTranscribed = createWrapper([
      {
        id: 20,
        fileType: 'file',
        file_purged: true,
        parsed_text: '',
        transcribed_text: 'Invoice #42',
      },
    ]);
    expect(
      emptyParsedWithTranscribed.find('[data-attachment-purged]').text()
    ).toContain('Invoice #42');

    const whitespaceParsedWithTranscribed = createWrapper([
      {
        id: 21,
        fileType: 'file',
        filePurged: true,
        parsedText: '   ',
        transcribedText: 'Fallback OCR text',
      },
    ]);
    expect(
      whitespaceParsedWithTranscribed.find('[data-attachment-purged]').text()
    ).toContain('Fallback OCR text');

    const bothNonBlank = createWrapper([
      {
        id: 22,
        fileType: 'file',
        file_purged: true,
        parsed_text: 'Parsed summary',
        transcribed_text: 'Primary transcribed text',
      },
    ]);
    const bothText = bothNonBlank.find('[data-attachment-purged]').text();
    expect(bothText).toContain('Primary transcribed text');
    expect(bothText).not.toContain('Parsed summary');
  });
});
