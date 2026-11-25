import { ref } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import SearchResultMessageItem from './SearchResultMessageItem.vue';

vi.mock('dashboard/composables/useInbox', () => ({
  useInbox: () => ({ inbox: { value: null } }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('shared/composables/useExpandableContent', () => ({
  useExpandableContent: () => ({
    contentElement: ref(null),
    showReadMore: ref(false),
    showReadLess: ref(false),
    toggleExpanded: vi.fn(),
  }),
}));

const mountItem = attachments =>
  mount(SearchResultMessageItem, {
    props: {
      id: 17,
      accountId: 1,
      inboxId: 4,
      messageId: 91,
      attachments,
    },
    global: {
      mocks: {
        $t: key => key,
      },
      stubs: {
        RouterLink: { template: '<a><slot /></a>' },
        CardLayout: { template: '<div><slot /></div>' },
        Icon: true,
        AudioChip: true,
        FileChip: true,
      },
    },
  });

describe('SearchResultMessageItem audio transcript availability', () => {
  it('shows unavailable transcript notice when camelCased attachment has empty transcribedText and transcriptCorrupted=true', () => {
    const wrapper = mountItem([
      {
        id: 10,
        fileType: 'audio',
        transcribedText: '',
        transcriptCorrupted: true,
      },
    ]);

    expect(wrapper.text()).toContain(
      'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
    );
  });

  it('shows unavailable transcript notice for exact snake_case serializer attachment payload', () => {
    const wrapper = mountItem([
      {
        id: 11,
        file_type: 'audio',
        transcribed_text: '',
        transcript_corrupted: true,
      },
    ]);

    expect(wrapper.text()).toContain(
      'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
    );
  });

  it('omits transcript block when audio attachment has neither text nor corruption flag', () => {
    const wrapper = mountItem([
      {
        id: 12,
        fileType: 'audio',
        transcribedText: '',
        transcriptCorrupted: false,
      },
    ]);

    expect(wrapper.text()).not.toContain('SEARCH.TRANSCRIPT');
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
    );
  });

  it('renders clean transcribed text for healthy audio attachment', () => {
    const wrapper = mountItem([
      {
        id: 13,
        fileType: 'audio',
        transcribedText: 'Добрый день, хочу уточнить запись',
      },
    ]);

    expect(wrapper.text()).toContain('Добрый день, хочу уточнить запись');
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
    );
  });
});
