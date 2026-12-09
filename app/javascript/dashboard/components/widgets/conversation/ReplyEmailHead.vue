<script>
import { validEmailsByComma } from './helpers/emailHeadHelper';
import { useVuelidate } from '@vuelidate/core';
import NextInput from 'dashboard/components-next/input/Input.vue';
import ButtonV4 from 'dashboard/components-next/button/Button.vue';

export default {
  components: {
    ButtonV4,
    NextInput,
  },
  props: {
    ccEmails: {
      type: String,
      default: '',
    },
    bccEmails: {
      type: String,
      default: '',
    },
    toEmails: {
      type: String,
      default: '',
    },
    subject: {
      type: String,
      default: '',
    },
    conversationId: {
      type: [Number, String],
      default: null,
    },
  },
  emits: [
    'update:bccEmails',
    'update:ccEmails',
    'update:toEmails',
    'update:subject',
  ],
  setup() {
    return { v$: useVuelidate() };
  },
  data() {
    return {
      showCc: Boolean((this.ccEmails || '').trim()),
      showBcc: Boolean((this.bccEmails || '').trim()),
      ccEmailsVal: this.ccEmails,
      bccEmailsVal: this.bccEmails,
      toEmailsVal: this.toEmails,
      subjectVal: this.subject,
    };
  },
  computed: {
    shouldShowCcField() {
      return (
        this.showCc ||
        Boolean((this.ccEmailsVal || '').trim()) ||
        Boolean(this.v$?.ccEmailsVal?.$error)
      );
    },
    shouldShowBccField() {
      return (
        this.showBcc ||
        Boolean((this.bccEmailsVal || '').trim()) ||
        Boolean(this.v$?.bccEmailsVal?.$error)
      );
    },
  },
  watch: {
    bccEmails(newVal) {
      if (newVal !== this.bccEmailsVal) {
        this.bccEmailsVal = newVal;
      }
      if ((newVal || '').trim()) {
        this.showBcc = true;
      }
    },
    ccEmails(newVal) {
      if (newVal !== this.ccEmailsVal) {
        this.ccEmailsVal = newVal;
      }
    },
    toEmails(newVal) {
      if (newVal !== this.toEmailsVal) {
        this.toEmailsVal = newVal;
      }
    },
    subject(newVal) {
      if (newVal !== this.subjectVal) {
        this.subjectVal = newVal;
      }
    },
    conversationId() {
      this.showCc = Boolean((this.ccEmails || '').trim());
      this.showBcc = Boolean((this.bccEmails || '').trim());
      this.v$.$reset();
    },
  },
  mounted() {
    this.ccEmailsVal = this.ccEmails;
    this.bccEmailsVal = this.bccEmails;
    this.toEmailsVal = this.toEmails;
    this.subjectVal = this.subject;
    this.showBcc = Boolean((this.bccEmails || '').trim());
  },
  validations: {
    ccEmailsVal: {
      hasValidEmails(value) {
        return validEmailsByComma(value);
      },
    },
    bccEmailsVal: {
      hasValidEmails(value) {
        return validEmailsByComma(value);
      },
    },
    toEmailsVal: {
      hasValidEmails(value) {
        return validEmailsByComma(value);
      },
    },
  },
  methods: {
    handleAddBcc() {
      this.showBcc = true;
    },
    emitAll() {
      if (this.bccEmailsVal !== this.bccEmails) {
        this.$emit('update:bccEmails', this.bccEmailsVal);
      }
      if (this.ccEmailsVal !== this.ccEmails) {
        this.$emit('update:ccEmails', this.ccEmailsVal);
      }
      if (this.toEmailsVal !== this.toEmails) {
        this.$emit('update:toEmails', this.toEmailsVal);
      }
      if (this.subjectVal !== this.subject) {
        this.$emit('update:subject', this.subjectVal);
      }
    },
    resolveInputValue(payload, fallback) {
      if (typeof payload === 'string') {
        return payload;
      }
      if (payload && typeof payload === 'object' && payload.target) {
        return payload.target.value ?? '';
      }
      return fallback;
    },
    onToInput(payload) {
      const value = this.resolveInputValue(payload, this.toEmailsVal);
      if (value === this.toEmailsVal) return;
      this.v$.toEmailsVal.$model = value;
      this.$emit('update:toEmails', value);
    },
    onCcInput(payload) {
      const value = this.resolveInputValue(payload, this.ccEmailsVal);
      if (value === this.ccEmailsVal) return;
      this.v$.ccEmailsVal.$model = value;
      this.$emit('update:ccEmails', value);
    },
    onBccInput(payload) {
      const value = this.resolveInputValue(payload, this.bccEmailsVal);
      if (value === this.bccEmailsVal) return;
      this.v$.bccEmailsVal.$model = value;
      this.$emit('update:bccEmails', value);
    },
    onSubjectInput(payload) {
      const value = this.resolveInputValue(payload, this.subjectVal);
      if (value === this.subjectVal) return;
      this.subjectVal = value;
      this.$emit('update:subject', value);
    },
    onBlur() {
      this.v$.$touch();
      this.emitAll();
      if (this.v$.$invalid) {
        this.showCc = true;
        if (this.v$?.bccEmailsVal?.$invalid) {
          this.showBcc = true;
        }
      }
    },
    validate() {
      this.v$.$touch();
      this.emitAll();
      if (this.v$.$invalid) {
        this.showCc = true;
        if (this.v$?.bccEmailsVal?.$invalid) {
          this.showBcc = true;
        }
        return false;
      }
      return true;
    },
  },
};
</script>

<template>
  <div class="email-head" data-test-id="email-head-fields">
    <div class="email-field-wrap">
      <div class="email-field-row">
        <label :for="'email-to-' + conversationId" class="email-field-label">
          {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.TO') }}
        </label>
        <NextInput
          :id="'email-to-' + conversationId"
          :model-value="v$.toEmailsVal.$model"
          variant="flat"
          size="sm"
          type="text"
          class="flex-1 min-w-0"
          :placeholder="$t('CONVERSATION.REPLYBOX.EMAIL_HEAD.CC.PLACEHOLDER')"
          data-test-id="email-head-to-input"
          @update:model-value="onToInput"
          @input="onToInput"
          @blur="onBlur"
        />

        <ButtonV4
          v-if="!shouldShowCcField"
          type="button"
          variant="link"
          color="slate"
          size="xs"
          :label="$t('CONVERSATION.REPLYBOX.EMAIL_HEAD.CC.LABEL')"
          data-test-id="email-head-add-cc"
          @click="showCc = true"
        />
        <ButtonV4
          v-if="!shouldShowBccField"
          type="button"
          variant="link"
          color="slate"
          size="xs"
          :label="$t('CONVERSATION.REPLYBOX.EMAIL_HEAD.ADD_BCC')"
          data-test-id="email-head-add-bcc"
          @click="handleAddBcc"
        />
      </div>

      <span
        v-if="v$.toEmailsVal.$error"
        class="text-xs text-n-ruby-9"
        data-test-id="email-head-to-error"
      >
        {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.TO_ERROR') }}
      </span>
    </div>

    <div class="email-field-wrap">
      <div class="email-field-row">
        <label
          :for="'email-subject-' + conversationId"
          class="email-field-label"
        >
          {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.SUBJECT.LABEL') }}
        </label>
        <NextInput
          :id="'email-subject-' + conversationId"
          :model-value="subjectVal"
          variant="flat"
          size="sm"
          type="text"
          class="flex-1 min-w-0"
          :placeholder="
            $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.SUBJECT.PLACEHOLDER')
          "
          data-test-id="email-head-subject-input"
          @update:model-value="onSubjectInput"
          @input="onSubjectInput"
          @blur="onBlur"
        />
      </div>
    </div>

    <div v-if="shouldShowCcField" class="email-field-wrap">
      <div class="email-field-row">
        <label :for="'email-cc-' + conversationId" class="email-field-label">
          {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.CC.LABEL') }}
        </label>
        <NextInput
          :id="'email-cc-' + conversationId"
          :model-value="v$.ccEmailsVal.$model"
          variant="flat"
          size="sm"
          type="text"
          class="flex-1 min-w-0"
          :placeholder="$t('CONVERSATION.REPLYBOX.EMAIL_HEAD.CC.PLACEHOLDER')"
          data-test-id="email-head-cc-input"
          @update:model-value="onCcInput"
          @input="onCcInput"
          @blur="onBlur"
        />
      </div>

      <span
        v-if="v$.ccEmailsVal.$error"
        class="text-xs text-n-ruby-9"
        data-test-id="email-head-cc-error"
      >
        {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.CC.ERROR') }}
      </span>
    </div>

    <div v-if="shouldShowBccField" class="email-field-wrap">
      <div class="email-field-row">
        <label :for="'email-bcc-' + conversationId" class="email-field-label">
          {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.BCC.LABEL') }}
        </label>
        <NextInput
          :id="'email-bcc-' + conversationId"
          :model-value="v$.bccEmailsVal.$model"
          variant="flat"
          size="sm"
          type="text"
          class="flex-1 min-w-0"
          :placeholder="$t('CONVERSATION.REPLYBOX.EMAIL_HEAD.BCC.PLACEHOLDER')"
          data-test-id="email-head-bcc-input"
          @update:model-value="onBccInput"
          @input="onBccInput"
          @blur="onBlur"
        />
      </div>

      <span
        v-if="v$.bccEmailsVal.$error"
        class="text-xs text-n-ruby-9"
        data-test-id="email-head-bcc-error"
      >
        {{ $t('CONVERSATION.REPLYBOX.EMAIL_HEAD.BCC.ERROR') }}
      </span>
    </div>
  </div>
</template>

<style lang="scss" scoped>
.email-field-row {
  @apply flex min-h-[34px] items-center gap-2 border-b border-solid border-n-weak focus-within:border-n-brand;
}
.email-field-label {
  @apply text-xs font-medium text-n-slate-11 shrink-0 mb-0;
}
</style>
