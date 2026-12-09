import {
  buildWhatsAppTemplatePayload,
  countApprovedWhatsAppTemplates,
  countWhatsAppTemplatesInReview,
  createEmptyCarouselCard,
  createEmptyWhatsAppTemplateForm,
  extractSequentialTemplateVariables,
  groupWhatsAppTemplates,
  hasDanglingTemplateVariable,
  matchesWhatsAppTemplateSearch,
  sortWhatsAppTemplates,
  TEMPLATE_BUTTON_TYPE_OPTIONS,
} from '../whatsappTemplateLibrary';

describe('whatsappTemplateLibrary', () => {
  it('assigns stable UI-only identities to carousel cards', () => {
    const firstCard = createEmptyCarouselCard();
    const secondCard = createEmptyCarouselCard();

    expect(firstCard.clientId).toBeTruthy();
    expect(secondCard.clientId).not.toBe(firstCard.clientId);
  });

  describe('#extractSequentialTemplateVariables', () => {
    it('extracts ordered numeric variables without duplicates', () => {
      expect(
        extractSequentialTemplateVariables('Hello {{1}}, order {{2}} and {{1}}')
      ).toEqual({
        variables: ['1', '2'],
        error: '',
      });
    });

    it('returns an error for non-sequential variables', () => {
      expect(extractSequentialTemplateVariables('Hello {{1}} {{3}}')).toEqual({
        variables: [],
        error: 'Variables must be sequential without gaps',
      });
    });
  });

  describe('#buildWhatsAppTemplatePayload', () => {
    it('normalizes the template payload before submit', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.name = ' order_update ';
      form.bodyText = ' Hello {{1}} ';
      form.bodyExamples = { 1: ' Alex ', 2: ' ' };
      form.buttons = [
        {
          type: 'URL',
          text: ' Track ',
          url: ' https://example.com ',
          example: ' ',
        },
      ];

      expect(buildWhatsAppTemplatePayload(form)).toEqual({
        name: 'order_update',
        language: 'en',
        category: 'UTILITY',
        header_type: 'none',
        header_text: '',
        body_text: 'Hello {{1}}',
        footer_text: '',
        sample_media_url: '',
        sample_media_blob_id: '',
        body_examples: { 1: ' Alex ' },
        header_examples: {},
        buttons: [
          {
            type: 'URL',
            text: 'Track',
            url: 'https://example.com',
            example: '',
            phone_number: '',
          },
        ],
      });
    });

    it('includes copy code and phone number button fields in the payload', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.buttons = [
        {
          type: 'COPY_CODE',
          text: '',
          url: '',
          example: ' SAVE20 ',
          phoneNumber: '',
        },
        {
          type: 'PHONE_NUMBER',
          text: ' Call us ',
          url: '',
          example: '',
          phoneNumber: ' +16505551234 ',
        },
      ];

      expect(buildWhatsAppTemplatePayload(form).buttons).toEqual([
        {
          type: 'COPY_CODE',
          text: '',
          url: '',
          example: 'SAVE20',
          phone_number: '',
        },
        {
          type: 'PHONE_NUMBER',
          text: 'Call us',
          url: '',
          example: '',
          phone_number: '+16505551234',
        },
      ]);
    });

    it('keeps the media URL fallback together with an uploaded blob id', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.headerType = 'image';
      form.sampleMediaBlobId = ' signed-media-blob ';
      form.sampleMediaUrl = ' https://app.one-link.kz/media/image.jpg ';

      expect(buildWhatsAppTemplatePayload(form)).toMatchObject({
        sample_media_blob_id: 'signed-media-blob',
        sample_media_url: 'https://app.one-link.kz/media/image.jpg',
      });
    });

    it('builds authentication templates without custom components', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.name = ' login_code ';
      form.language = 'en_US';
      form.category = 'AUTHENTICATION';
      form.bodyText = 'This stale body must not be submitted';
      form.addSecurityRecommendation = true;
      form.codeExpirationMinutes = '15';

      expect(buildWhatsAppTemplatePayload(form)).toEqual({
        name: 'login_code',
        language: 'en_US',
        category: 'AUTHENTICATION',
        add_security_recommendation: true,
        code_expiration_minutes: 15,
      });
    });

    it('normalizes catalog buttons', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.category = 'MARKETING';
      form.buttons = [
        {
          type: 'CATALOG',
          text: ' View catalog ',
          url: '',
          example: '',
          phoneNumber: '',
        },
      ];

      expect(buildWhatsAppTemplatePayload(form).buttons).toEqual([
        {
          type: 'CATALOG',
          text: 'View catalog',
          url: '',
          example: '',
          phone_number: '',
        },
      ]);
    });

    it('exposes FLOW button type and serializes flow_id, flow_action, and conditional navigate_screen', () => {
      expect(
        TEMPLATE_BUTTON_TYPE_OPTIONS.map(option => option.value)
      ).toContain('FLOW');

      const form = createEmptyWhatsAppTemplateForm();
      form.category = 'UTILITY';
      form.buttons = [
        {
          type: 'FLOW',
          text: ' Записаться ',
          url: '',
          example: '',
          phoneNumber: '',
          flowId: ' flow_booking_1 ',
          flowAction: 'data_exchange',
          navigateScreen: ' IGNORED_SCREEN ',
        },
        {
          type: 'FLOW',
          text: ' Open survey ',
          url: '',
          example: '',
          phoneNumber: '',
          flowId: ' 123456789 ',
          flowAction: 'navigate',
          navigateScreen: ' WELCOME_SCREEN ',
        },
      ];

      expect(buildWhatsAppTemplatePayload(form).buttons).toEqual([
        {
          type: 'FLOW',
          text: 'Записаться',
          url: '',
          example: '',
          phone_number: '',
          flow_id: 'flow_booking_1',
          flow_action: 'data_exchange',
        },
        {
          type: 'FLOW',
          text: 'Open survey',
          url: '',
          example: '',
          phone_number: '',
          flow_id: '123456789',
          flow_action: 'navigate',
          navigate_screen: 'WELCOME_SCREEN',
        },
      ]);
    });

    it('normalizes structured carousel cards without top-level components', () => {
      const form = createEmptyWhatsAppTemplateForm();
      form.category = 'MARKETING';
      form.bodyText = ' Browse products ';
      form.isCarousel = true;
      form.carouselCards = [
        {
          clientId: 'ui-only-card-id',
          headerType: 'image',
          sampleMediaUrl: ' https://example.com/card.jpg ',
          sampleMediaBlobId: ' signed-card-blob ',
          bodyText: ' Product one ',
          bodyExamples: {},
          buttons: [
            {
              type: 'QUICK_REPLY',
              text: ' Choose ',
              url: '',
              example: '',
              phoneNumber: '',
            },
          ],
        },
      ];

      expect(buildWhatsAppTemplatePayload(form)).toEqual({
        name: '',
        language: 'en',
        category: 'MARKETING',
        header_type: 'none',
        header_text: '',
        body_text: 'Browse products',
        footer_text: '',
        sample_media_url: '',
        body_examples: {},
        header_examples: {},
        buttons: [],
        carousel_cards: [
          {
            header_type: 'image',
            sample_media_url: 'https://example.com/card.jpg',
            sample_media_blob_id: 'signed-card-blob',
            body_text: 'Product one',
            body_examples: {},
            buttons: [
              {
                type: 'QUICK_REPLY',
                text: 'Choose',
                url: '',
                example: '',
                phone_number: '',
              },
            ],
          },
        ],
      });
    });
  });

  describe('#hasDanglingTemplateVariable', () => {
    it('detects leading or trailing placeholders', () => {
      expect(hasDanglingTemplateVariable('{{1}} ready')).toBe(true);
      expect(hasDanglingTemplateVariable('Hello {{1}}')).toBe(true);
      expect(hasDanglingTemplateVariable('Hello {{1}}, order {{2}}.')).toBe(
        false
      );
    });
  });

  describe('#groupWhatsAppTemplates', () => {
    it('groups template variants by template name', () => {
      expect(
        groupWhatsAppTemplates([
          { name: 'order_update', language: 'ru', status: 'PENDING' },
          { name: 'order_update', language: 'en', status: 'APPROVED' },
          { name: 'invoice_ready', language: 'en', status: 'APPROVED' },
        ])
      ).toEqual([
        {
          name: 'invoice_ready',
          displayName: '',
          category: '',
          primaryVariant: {
            name: 'invoice_ready',
            language: 'en',
            status: 'APPROVED',
          },
          variants: [
            {
              name: 'invoice_ready',
              language: 'en',
              status: 'APPROVED',
            },
          ],
          languages: ['en'],
        },
        {
          name: 'order_update',
          displayName: '',
          category: '',
          primaryVariant: {
            name: 'order_update',
            language: 'en',
            status: 'APPROVED',
          },
          variants: [
            {
              name: 'order_update',
              language: 'en',
              status: 'APPROVED',
            },
            {
              name: 'order_update',
              language: 'ru',
              status: 'PENDING',
            },
          ],
          languages: ['en', 'ru'],
        },
      ]);
    });
  });

  describe('#matchesWhatsAppTemplateSearch', () => {
    const template = {
      name: 'order_update',
      variants: [
        {
          name: 'order_update',
          language: 'en',
          category: 'UTILITY',
          status: 'APPROVED',
          components: [{ type: 'BODY', text: 'Your order is ready' }],
        },
      ],
    };

    it('matches by name or body text', () => {
      expect(matchesWhatsAppTemplateSearch(template, 'order')).toBe(true);
      expect(matchesWhatsAppTemplateSearch(template, 'ready')).toBe(true);
      expect(matchesWhatsAppTemplateSearch(template, 'invoice')).toBe(false);
    });

    it('matches by the texts the page shows for a variant', () => {
      const describeVariant = variant =>
        variant.language === 'en' ? ['Английский', 'Одобрен'] : [];

      expect(
        matchesWhatsAppTemplateSearch(template, 'английский', describeVariant)
      ).toBe(true);
      expect(
        matchesWhatsAppTemplateSearch(template, 'одобрен', describeVariant)
      ).toBe(true);
      expect(matchesWhatsAppTemplateSearch(template, 'английский')).toBe(false);
    });
  });

  describe('#sortWhatsAppTemplates', () => {
    it('sorts templates by name', () => {
      expect(
        sortWhatsAppTemplates([{ name: 'zeta' }, { name: 'alpha' }]).map(
          ({ name }) => name
        )
      ).toEqual(['alpha', 'zeta']);
    });
  });

  describe('#countWhatsAppTemplatesInReview', () => {
    it('counts the templates WhatsApp is still reviewing, once per name', () => {
      expect(
        countWhatsAppTemplatesInReview([
          { name: 'reminder', language: 'ru', status: 'PENDING' },
          { name: 'reminder', language: 'kk', status: 'pending' },
          { name: 'hello', language: 'ru', status: 'IN_APPEAL' },
          { name: 'offer', language: 'ru', status: 'APPROVED' },
          { name: 'old', language: 'ru', status: 'REJECTED' },
        ])
      ).toBe(2);
    });

    it('is zero when nothing is in review or the list is not loaded', () => {
      expect(countWhatsAppTemplatesInReview([])).toBe(0);
      expect(countWhatsAppTemplatesInReview(undefined)).toBe(0);
      expect(countWhatsAppTemplatesInReview(null)).toBe(0);
      expect(
        countWhatsAppTemplatesInReview([
          { name: 'offer', status: 'APPROVED' },
          { status: 'PENDING' },
          null,
        ])
      ).toBe(0);
    });
  });

  describe('#countApprovedWhatsAppTemplates', () => {
    it('counts the approved templates once per name, whatever else they are', () => {
      expect(
        countApprovedWhatsAppTemplates([
          { name: 'offer', language: 'ru', status: 'APPROVED' },
          { name: 'offer', language: 'kk', status: 'approved' },
          { name: 'customer_satisfaction_survey', status: 'APPROVED' },
          { name: 'hello', status: 'PENDING' },
          { name: 'old', status: 'REJECTED' },
        ])
      ).toBe(2);
    });

    it('is zero when nothing is approved or the list is not loaded', () => {
      expect(countApprovedWhatsAppTemplates([])).toBe(0);
      expect(countApprovedWhatsAppTemplates(undefined)).toBe(0);
      expect(
        countApprovedWhatsAppTemplates([
          { name: 'hello', status: 'PENDING' },
          { status: 'APPROVED' },
          null,
        ])
      ).toBe(0);
    });
  });
});
