import communicationThreadAPI from '../../inbox/communicationThread';
import ApiClient from '../../ApiClient';

describe('#CommunicationThreadAPI', () => {
  it('creates correct instance', () => {
    expect(communicationThreadAPI).toBeInstanceOf(ApiClient);
    expect(communicationThreadAPI).toHaveProperty('markMessageRead');
    expect(communicationThreadAPI).toHaveProperty('filter');
  });

  describe('API calls', () => {
    const originalAxios = window.axios;
    const axiosMock = Object.assign(
      vi.fn(() => Promise.resolve()),
      {
        post: vi.fn(() => Promise.resolve()),
        get: vi.fn(() => Promise.resolve()),
      }
    );

    beforeEach(() => {
      window.axios = axiosMock;
    });

    afterEach(() => {
      window.axios = originalAxios;
      vi.clearAllMocks();
    });

    it('#markMessageRead', () => {
      communicationThreadAPI.markMessageRead({ id: 7 });

      expect(axiosMock.post).toHaveBeenCalledWith(
        '/api/v1/communication_threads/7/update_last_seen'
      );
    });

    it('#get communication threads', () => {
      communicationThreadAPI.get({
        inboxId: 1,
        status: 'open',
        assigneeType: 'all',
        page: 1,
        labels: [],
        teamId: 2,
        sortBy: 'last_activity_at_desc',
        crmPipelineId: 12,
        crmStageId: 34,
        labelsScope: 'any',
        teamScope: 'any',
      });

      expect(axiosMock.get).toHaveBeenCalledWith(
        '/api/v1/communication_threads',
        {
          params: {
            inbox_id: 1,
            status: 'open',
            assignee_type: 'all',
            page: 1,
            labels: [],
            team_id: 2,
            sort_by: 'last_activity_at_desc',
            crm_pipeline_id: 12,
            crm_stage_id: 34,
            labels_scope: 'any',
            team_scope: 'any',
            appointment_status: undefined,
            unread: undefined,
            include_meta: true,
          },
        }
      );
    });

    it('#attachments asks for the first page without a parameter', () => {
      communicationThreadAPI.attachments(7);

      expect(axiosMock.get).toHaveBeenCalledWith(
        '/api/v1/communication_threads/7/attachments'
      );
    });

    it('#attachments names a later page', () => {
      communicationThreadAPI.attachments(7, { page: 2 });

      expect(axiosMock.get).toHaveBeenCalledWith(
        '/api/v1/communication_threads/7/attachments',
        { params: { page: 2 } }
      );
    });

    it('#meta communication threads', () => {
      communicationThreadAPI.meta({
        status: 'open',
        assigneeType: 'all',
        labelsScope: 'any',
        teamScope: 'any',
      });

      expect(axiosMock.get).toHaveBeenCalledWith(
        '/api/v1/communication_threads/meta',
        {
          params: {
            inbox_id: undefined,
            status: 'open',
            assignee_type: 'all',
            labels: undefined,
            team_id: undefined,
            sort_by: undefined,
            crm_pipeline_id: undefined,
            crm_stage_id: undefined,
            labels_scope: 'any',
            team_scope: 'any',
            appointment_status: undefined,
            unread: undefined,
          },
        }
      );
    });

    it('#filter', () => {
      const payload = {
        page: 1,
        communicationThreadMode: true,
        crmPipelineId: 12,
        crmStageId: 34,
        labelsScope: 'any',
        teamScope: 'any',
        queryData: {
          payload: [
            {
              attribute_key: 'status',
              filter_operator: 'equal_to',
              values: ['open'],
              query_operator: null,
            },
          ],
        },
      };

      communicationThreadAPI.filter(payload);

      expect(axiosMock.post).toHaveBeenCalledWith(
        '/api/v1/communication_threads/filter',
        payload.queryData,
        {
          params: {
            page: payload.page,
            crm_pipeline_id: payload.crmPipelineId,
            crm_stage_id: payload.crmStageId,
            appointment_status: undefined,
            labels_scope: payload.labelsScope,
            team_scope: payload.teamScope,
            unread: undefined,
            sort_by: undefined,
            include_meta: false,
            meta_only: false,
          },
        }
      );
    });

    it('#filterMeta', () => {
      const payload = {
        page: 1,
        communicationThreadMode: true,
        queryData: { payload: [] },
      };

      communicationThreadAPI.filterMeta(payload);

      expect(axiosMock.post).toHaveBeenCalledWith(
        '/api/v1/communication_threads/filter',
        payload.queryData,
        {
          params: expect.objectContaining({
            page: 1,
            include_meta: true,
            meta_only: true,
          }),
        }
      );
    });

    it('forwards calls_only across #get, #meta, #filter, #sidebarUnreadCounts, and #filterSidebarUnreadCounts', () => {
      communicationThreadAPI.get({
        status: 'open',
        assigneeType: 'all',
        callsOnly: true,
      });
      expect(axiosMock.get.mock.calls.at(-1)[1].params).toMatchObject({
        status: 'open',
        assignee_type: 'all',
        calls_only: true,
      });

      communicationThreadAPI.meta({
        status: 'open',
        callsOnly: true,
      });
      expect(axiosMock.get.mock.calls.at(-1)[1].params).toMatchObject({
        status: 'open',
        calls_only: true,
      });

      communicationThreadAPI.sidebarUnreadCounts({
        status: 'open',
        callsOnly: true,
      });
      expect(axiosMock.get.mock.calls.at(-1)[1].params).toMatchObject({
        status: 'open',
        calls_only: true,
      });

      communicationThreadAPI.filterSidebarUnreadCounts({
        callsOnly: true,
        queryData: { payload: [] },
      });
      expect(axiosMock.post.mock.calls.at(-1)[2].params).toMatchObject({
        calls_only: true,
      });

      communicationThreadAPI.filter({
        page: 1,
        callsOnly: true,
        queryData: { payload: [] },
      });
      expect(axiosMock.post.mock.calls.at(-1)[2].params).toMatchObject({
        page: 1,
        calls_only: true,
      });
    });

    it('#createMessage omits foreign conversation_id when channelKey targets an unlinked inbox', () => {
      communicationThreadAPI.createMessage(14581, {
        conversation_id: 29280,
        message: 'Missed call follow-up',
        private: false,
        echo_id: 'echo-wa-1',
        channelKey: 'inbox:199',
        targetInboxId: 199,
        templateParams: { name: 'missed_call', language: 'ru' },
      });

      const request = axiosMock.mock.calls.at(-1)[0];
      expect(request.method).toBe('post');
      expect(request.url).toBe('/api/v1/communication_threads/14581/messages');
      expect(request.data).toMatchObject({
        content: 'Missed call follow-up',
        private: false,
        echo_id: 'echo-wa-1',
        channel_key: 'inbox:199',
        target_inbox_id: 199,
        template_params: { name: 'missed_call', language: 'ru' },
      });
      expect(request.data).not.toHaveProperty('conversation_id');
    });

    it('#createMessage omits foreign conversation_id in FormData uploads for an unlinked inbox', () => {
      const file = new File(['hello'], 'doc.pdf', { type: 'application/pdf' });

      communicationThreadAPI.createMessage(14581, {
        conversation_id: 29280,
        message: 'Attached brochure',
        private: false,
        echo_id: 'echo-file-1',
        files: [file],
        channelKey: 'inbox:199',
        targetInboxId: 199,
      });

      const request = axiosMock.mock.calls.at(-1)[0];
      expect(request.data).toBeInstanceOf(FormData);
      expect(request.data.get('channel_key')).toBe('inbox:199');
      expect(request.data.get('target_inbox_id')).toBe('199');
      expect(request.data.get('conversation_id')).toBeNull();
    });

    it('#createMessage preserves conversation_id for linked conversation channels and private notes', () => {
      communicationThreadAPI.createMessage(14581, {
        conversation_id: 29280,
        message: 'Internal voice note',
        private: true,
        echo_id: 'echo-note-1',
        channelKey: 'conversation:29280',
        targetInboxId: 194,
      });

      const request = axiosMock.mock.calls.at(-1)[0];
      expect(request.data).toMatchObject({
        content: 'Internal voice note',
        private: true,
        echo_id: 'echo-note-1',
        conversation_id: 29280,
        channel_key: 'conversation:29280',
        target_inbox_id: 194,
      });
    });
  });
});
