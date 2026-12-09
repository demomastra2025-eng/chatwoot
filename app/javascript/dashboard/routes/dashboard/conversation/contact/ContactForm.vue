<script>
import { useAlert } from 'dashboard/composables';
import {
  DuplicateContactException,
  ExceptionWithMessage,
} from 'shared/helpers/CustomErrors';
import { required, email } from '@vuelidate/validators';
import { useVuelidate } from '@vuelidate/core';
import countries from 'shared/constants/countries.js';
import { isPhoneNumberValid } from 'shared/helpers/Validators';
import parsePhoneNumber from 'libphonenumber-js';
import NextButton from 'dashboard/components-next/button/Button.vue';
import Avatar from 'next/avatar/Avatar.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import { isProviderOwnedAttribute } from 'dashboard/helper/providerOwnedAttributes';

export default {
  components: {
    NextButton,
    Avatar,
    ComboBox,
    Checkbox,
  },
  props: {
    contact: {
      type: Object,
      default: () => ({}),
    },
    inProgress: {
      type: Boolean,
      default: false,
    },
    onSubmit: {
      type: Function,
      default: () => {},
    },
  },
  emits: ['cancel', 'success'],
  setup() {
    return { v$: useVuelidate() };
  },
  data() {
    return {
      countries: countries,
      companyName: '',
      description: '',
      email: '',
      name: '',
      phoneNumber: '',
      activeDialCode: '',
      ownerId: '',
      avatarFile: null,
      avatarUrl: '',
      country: {
        id: '',
        name: '',
      },
      city: '',
      customAttributes: {},
      socialProfileUserNames: {
        facebook: '',
        twitter: '',
        linkedin: '',
        github: '',
        telegram: '',
        instagram: '',
        tiktok: '',
      },
      socialProfileKeys: [
        { key: 'facebook', prefixURL: 'https://facebook.com/' },
        { key: 'twitter', prefixURL: 'https://twitter.com/' },
        { key: 'linkedin', prefixURL: 'https://linkedin.com/' },
        { key: 'github', prefixURL: 'https://github.com/' },
        { key: 'telegram', prefixURL: 'https://t.me/' },
        { key: 'instagram', prefixURL: 'https://instagram.com/' },
        { key: 'tiktok', prefixURL: 'https://tiktok.com/@' },
      ],
    };
  },
  validations: {
    name: {
      required,
    },
    description: {},
    email: {
      email,
    },
    companyName: {},
    phoneNumber: {},
    bio: {},
  },
  computed: {
    parsePhoneNumber() {
      return parsePhoneNumber(this.phoneNumber);
    },
    isPhoneNumberNotValid() {
      if (this.phoneNumber !== '') {
        return (
          !isPhoneNumberValid(this.phoneNumber, this.activeDialCode) ||
          (this.phoneNumber !== '' ? this.activeDialCode === '' : false)
        );
      }
      return false;
    },
    phoneNumberError() {
      if (this.activeDialCode === '') {
        return this.$t('CONTACT_FORM.FORM.PHONE_NUMBER.DIAL_CODE_ERROR');
      }
      if (!isPhoneNumberValid(this.phoneNumber, this.activeDialCode)) {
        return this.$t('CONTACT_FORM.FORM.PHONE_NUMBER.ERROR');
      }
      return '';
    },
    setPhoneNumber() {
      if (this.parsePhoneNumber && this.parsePhoneNumber.countryCallingCode) {
        return this.phoneNumber;
      }
      if (this.phoneNumber === '' && this.activeDialCode !== '') {
        return '';
      }
      return this.activeDialCode
        ? `${this.activeDialCode}${this.phoneNumber}`
        : '';
    },
    agents() {
      return this.$store.getters['agents/getVerifiedAgents'] || [];
    },
    ownerOptions() {
      const unassigned = {
        value: '',
        label: this.$t('CONTACT_PANEL.OWNER_UNASSIGNED'),
      };

      return [
        unassigned,
        ...this.agents.map(agent => ({
          value: agent.id,
          label: agent.name || agent.email,
        })),
      ];
    },
    contactAttributeDefinitions() {
      const getter = this.$store?.getters?.['attributes/getAttributesByModel'];
      const rawList =
        typeof getter === 'function' ? getter('contact_attribute') : [];
      if (!Array.isArray(rawList)) return [];
      return rawList
        .map(def => ({
          key: def.attribute_key || def.attributeKey || '',
          label:
            def.attribute_display_name ||
            def.attributeDisplayName ||
            def.attribute_key ||
            def.attributeKey ||
            '',
          displayType:
            def.attribute_display_type || def.attributeDisplayType || 'text',
          values: Array.isArray(def.attribute_values || def.attributeValues)
            ? def.attribute_values || def.attributeValues
            : [],
        }))
        .filter(def => Boolean(def.key));
    },
  },
  watch: {
    contact() {
      this.setContactObject();
    },
  },
  mounted() {
    this.setContactObject();
    this.setDialCode();
    if (!this.agents.length) {
      this.$store.dispatch('agents/get');
    }
    if (
      !this.contactAttributeDefinitions.length &&
      typeof this.$store?.dispatch === 'function'
    ) {
      this.$store.dispatch('attributes/get', 0);
    }
  },
  methods: {
    onCancel() {
      this.$emit('cancel');
    },
    onSuccess() {
      this.$emit('success');
    },
    countryNameWithCode({ name, id }) {
      if (!id) return name;
      if (!name && !id) return '';
      return `${name} (${id})`;
    },
    isCustomAttributeReadOnly(key) {
      const rawSource =
        this.contact.custom_attributes || this.contact.customAttributes || {};
      return isProviderOwnedAttribute(key, rawSource);
    },
    getCustomAttributeValue(attr) {
      const val = this.customAttributes?.[attr.key];
      if (attr.displayType === 'checkbox') {
        return val === true || val === 'true';
      }
      return val === null || val === undefined ? '' : String(val);
    },
    setCustomAttributeValue(attr, value) {
      if (this.isCustomAttributeReadOnly(attr.key)) return;
      if (attr.displayType === 'checkbox') {
        this.customAttributes[attr.key] = Boolean(value);
      } else if (attr.displayType === 'number') {
        this.customAttributes[attr.key] = value === '' ? '' : Number(value);
      } else {
        this.customAttributes[attr.key] = value;
      }
    },
    listOptionsForAttribute(attr) {
      return [
        { value: '', label: '—' },
        ...attr.values.map(item => ({
          value: String(item),
          label: String(item),
        })),
      ];
    },
    onCountryChange(value) {
      const selected = this.countries.find(c => c.id === value);
      this.country = selected
        ? { id: selected.id, name: selected.name }
        : { id: '', name: '' };
    },
    setDialCode() {
      if (
        this.phoneNumber !== '' &&
        this.parsePhoneNumber &&
        this.parsePhoneNumber.countryCallingCode
      ) {
        const dialCode = this.parsePhoneNumber.countryCallingCode;
        this.activeDialCode = `+${dialCode}`;
      }
    },
    setContactObject() {
      const {
        email: emailAddress,
        phone_number: phoneNumber,
        name,
      } = this.contact;
      const additionalAttributes = this.contact.additional_attributes || {};

      this.name = name || '';
      this.email = emailAddress || '';
      this.phoneNumber = phoneNumber || '';
      this.ownerId = this.contact.owner_id || this.contact.owner?.id || '';
      this.companyName = additionalAttributes.company_name || '';
      this.country = {
        id: additionalAttributes.country_code || '',
        name:
          additionalAttributes.country ||
          this.$t('CONTACT_FORM.FORM.COUNTRY.SELECT_COUNTRY'),
      };
      this.city = additionalAttributes.city || '';
      this.description = additionalAttributes.description || '';
      this.avatarUrl = this.contact.thumbnail || '';
      const {
        social_profiles: socialProfiles = {},
        screen_name: twitterScreenName,
        social_telegram_user_name: telegramUserName,
      } = additionalAttributes;
      this.socialProfileUserNames = {
        twitter: socialProfiles.twitter || twitterScreenName || '',
        facebook: socialProfiles.facebook || '',
        linkedin: socialProfiles.linkedin || '',
        github: socialProfiles.github || '',
        telegram: socialProfiles.telegram || telegramUserName || '',
        instagram: socialProfiles.instagram || '',
        tiktok: socialProfiles.tiktok || '',
      };
      this.customAttributes = {
        ...(this.contact.custom_attributes ||
          this.contact.customAttributes ||
          {}),
      };
    },
    getContactObject() {
      if (this.country === null) {
        this.country = {
          id: '',
          name: '',
        };
      }
      const contactObject = {
        id: this.contact.id,
        name: this.name,
        email: this.email,
        phone_number: this.setPhoneNumber,
        owner_id: this.ownerId ? Number(this.ownerId) : null,
        additional_attributes: {
          ...this.contact.additional_attributes,
          description: this.description,
          company_name: this.companyName,
          country_code: this.country.id,
          country:
            this.country.name ===
            this.$t('CONTACT_FORM.FORM.COUNTRY.SELECT_COUNTRY')
              ? ''
              : this.country.name,
          city: this.city,
          social_profiles: this.socialProfileUserNames,
        },
      };
      if (this.contactAttributeDefinitions.length) {
        const rawSource =
          this.contact.custom_attributes || this.contact.customAttributes || {};
        const editableCustomAttributes = {};
        this.contactAttributeDefinitions.forEach(def => {
          if (isProviderOwnedAttribute(def.key, rawSource)) return;
          if (
            Object.prototype.hasOwnProperty.call(this.customAttributes, def.key)
          ) {
            editableCustomAttributes[def.key] = this.customAttributes[def.key];
          }
        });
        if (Object.keys(editableCustomAttributes).length) {
          contactObject.custom_attributes = editableCustomAttributes;
        }
      }
      if (this.avatarFile) {
        contactObject.avatar = this.avatarFile;
        contactObject.isFormData = true;
      }
      return contactObject;
    },
    setPhoneCode(code) {
      if (this.phoneNumber !== '' && this.parsePhoneNumber) {
        const dialCode = this.parsePhoneNumber.countryCallingCode;
        if (dialCode === code) {
          return;
        }
        this.activeDialCode = `+${dialCode}`;
        const newPhoneNumber = this.phoneNumber.replace(
          `+${dialCode}`,
          `${code}`
        );
        this.phoneNumber = newPhoneNumber;
      } else {
        this.activeDialCode = code;
      }
    },
    async handleSubmit() {
      this.v$.$touch();
      if (this.v$.$invalid || this.isPhoneNumberNotValid) {
        return;
      }
      try {
        await this.onSubmit(this.getContactObject());
        this.onSuccess();
        useAlert(this.$t('CONTACT_FORM.SUCCESS_MESSAGE'));
      } catch (error) {
        if (error instanceof DuplicateContactException) {
          if (error.data.includes('email')) {
            useAlert(this.$t('CONTACT_FORM.FORM.EMAIL_ADDRESS.DUPLICATE'));
          } else if (error.data.includes('phone_number')) {
            useAlert(this.$t('CONTACT_FORM.FORM.PHONE_NUMBER.DUPLICATE'));
          }
        } else if (error instanceof ExceptionWithMessage) {
          useAlert(error.data);
        } else {
          useAlert(this.$t('CONTACT_FORM.ERROR_MESSAGE'));
        }
      }
    },
    handleImageUpload({ file, url }) {
      this.avatarFile = file;
      this.avatarUrl = url;
    },
    async handleAvatarDelete() {
      try {
        if (this.contact && this.contact.id) {
          await this.$store.dispatch('contacts/deleteAvatar', this.contact.id);
          useAlert(this.$t('CONTACT_FORM.DELETE_AVATAR.API.SUCCESS_MESSAGE'));
        }
        this.avatarFile = null;
        this.avatarUrl = '';
        this.activeDialCode = '';
      } catch (error) {
        useAlert(
          error.message
            ? error.message
            : this.$t('CONTACT_FORM.DELETE_AVATAR.API.ERROR_MESSAGE')
        );
      }
    },
  },
};
</script>

<template>
  <form
    class="w-full px-8 pt-6 pb-8 contact--form"
    @submit.prevent="handleSubmit"
  >
    <div class="flex flex-col mb-4 items-start gap-1 w-full">
      <label class="mb-0.5 text-sm font-medium text-n-slate-12">
        {{ $t('CONTACT_FORM.FORM.AVATAR.LABEL') }}
      </label>
      <Avatar
        :src="avatarUrl"
        :size="72"
        :name="contact.name"
        allow-upload
        rounded-full
        @upload="handleImageUpload"
        @delete="handleAvatarDelete"
      />
    </div>
    <div>
      <div class="w-full">
        <label :class="{ error: v$.name.$error }">
          {{ $t('CONTACT_FORM.FORM.NAME.LABEL') }}
          <input
            v-model="name"
            type="text"
            :placeholder="$t('CONTACT_FORM.FORM.NAME.PLACEHOLDER')"
            @input="v$.name.$touch"
          />
        </label>

        <label :class="{ error: v$.email.$error }">
          {{ $t('CONTACT_FORM.FORM.EMAIL_ADDRESS.LABEL') }}
          <input
            v-model="email"
            type="text"
            :placeholder="$t('CONTACT_FORM.FORM.EMAIL_ADDRESS.PLACEHOLDER')"
            @input="v$.email.$touch"
          />
          <span v-if="v$.email.$error" class="message">
            {{ $t('CONTACT_FORM.FORM.EMAIL_ADDRESS.ERROR') }}
          </span>
        </label>
        <div class="w-full mb-4">
          <label
            class="mb-1 flex items-center gap-2 text-sm font-medium text-n-slate-12"
          >
            <span class="i-lucide-user-round text-sm text-n-slate-10" />
            {{ $t('CONTACT_PANEL.OWNER') }}
          </label>
          <ComboBox
            v-model="ownerId"
            :options="ownerOptions"
            input-like
            dropdown-placement="auto"
            :placeholder="$t('CONTACT_PANEL.OWNER_PLACEHOLDER')"
          />
        </div>
      </div>
    </div>
    <div class="w-full">
      <label :class="{ error: v$.description.$error }">
        {{ $t('CONTACT_FORM.FORM.BIO.LABEL') }}
        <textarea
          v-model="description"
          type="text"
          :placeholder="$t('CONTACT_FORM.FORM.BIO.PLACEHOLDER')"
          @input="v$.description.$touch"
        />
      </label>
    </div>
    <div>
      <div class="w-full">
        <label
          :class="{
            error: isPhoneNumberNotValid,
          }"
        >
          {{ $t('CONTACT_FORM.FORM.PHONE_NUMBER.LABEL') }}
          <woot-phone-input
            v-model="phoneNumber"
            :value="phoneNumber"
            :error="isPhoneNumberNotValid"
            :placeholder="$t('CONTACT_FORM.FORM.PHONE_NUMBER.PLACEHOLDER')"
            @blur="v$.phoneNumber.$touch"
            @set-code="setPhoneCode"
          />
          <span v-if="isPhoneNumberNotValid" class="message">
            {{ phoneNumberError }}
          </span>
        </label>
        <div
          v-if="isPhoneNumberNotValid || !phoneNumber"
          class="relative mx-0 mt-0 mb-2.5 p-2 rounded-md text-sm border border-solid border-n-amber-5 text-n-amber-12 bg-n-amber-3"
        >
          {{ $t('CONTACT_FORM.FORM.PHONE_NUMBER.HELP') }}
        </div>
      </div>
    </div>
    <woot-input
      v-model="companyName"
      class="w-full"
      :label="$t('CONTACT_FORM.FORM.COMPANY_NAME.LABEL')"
      :placeholder="$t('CONTACT_FORM.FORM.COMPANY_NAME.PLACEHOLDER')"
    />
    <div class="w-full mb-4">
      <label>
        {{ $t('CONTACT_FORM.FORM.COUNTRY.LABEL') }}
      </label>
      <ComboBox
        :model-value="country.id"
        :options="
          countries.map(c => ({
            value: c.id,
            label: countryNameWithCode(c),
          }))
        "
        class="[&>div>button]:!bg-n-alpha-black2"
        :placeholder="$t('CONTACT_FORM.FORM.COUNTRY.PLACEHOLDER')"
        :search-placeholder="$t('CONTACT_FORM.FORM.COUNTRY.SELECT_PLACEHOLDER')"
        @update:model-value="onCountryChange"
      />
    </div>
    <woot-input
      v-model="city"
      class="w-full"
      :label="$t('CONTACT_FORM.FORM.CITY.LABEL')"
      :placeholder="$t('CONTACT_FORM.FORM.CITY.PLACEHOLDER')"
    />

    <div class="w-full">
      <label>{{ $t('CONTACTS_PAGE.LIST.TABLE_HEADER.SOCIAL_PROFILES') }}</label>
      <div
        v-for="socialProfile in socialProfileKeys"
        :key="socialProfile.key"
        class="flex items-stretch w-full mb-4"
      >
        <span
          class="flex items-center h-10 px-2 text-sm border-solid border-y ltr:border-l rtl:border-r ltr:rounded-l-md rtl:rounded-r-md bg-n-solid-3 text-n-slate-11 border-n-weak"
        >
          {{ socialProfile.prefixURL }}
        </span>
        <input
          v-model="socialProfileUserNames[socialProfile.key]"
          class="input-group-field ltr:!rounded-l-none rtl:!rounded-r-none !mb-0"
          type="text"
        />
      </div>
    </div>
    <div
      v-if="contactAttributeDefinitions.length"
      data-test-id="contact-form-custom-attributes"
      class="w-full mb-4"
    >
      <label class="mb-2 block text-sm font-medium text-n-slate-12">
        {{ $t('CONTACTS_LAYOUT.DRAWER.CUSTOM_ATTRIBUTES') }}
      </label>
      <div class="flex flex-col gap-3">
        <div
          v-for="attr in contactAttributeDefinitions"
          :key="attr.key"
          class="w-full"
        >
          <div
            v-if="attr.displayType === 'checkbox'"
            class="flex items-center gap-2 py-1"
          >
            <Checkbox
              :model-value="getCustomAttributeValue(attr)"
              :disabled="isCustomAttributeReadOnly(attr.key)"
              @update:model-value="val => setCustomAttributeValue(attr, val)"
            />
            <span class="text-sm text-n-slate-12">{{ attr.label }}</span>
          </div>
          <template v-else-if="attr.displayType === 'list'">
            <label class="mb-1 block text-xs font-medium text-n-slate-11">
              {{ attr.label }}
            </label>
            <ComboBox
              :model-value="getCustomAttributeValue(attr)"
              :options="listOptionsForAttribute(attr)"
              :disabled="isCustomAttributeReadOnly(attr.key)"
              :placeholder="attr.label"
              class="[&>div>button]:!bg-n-alpha-black2"
              @update:model-value="val => setCustomAttributeValue(attr, val)"
            />
          </template>
          <label v-else class="w-full">
            {{ attr.label }}
            <input
              :value="getCustomAttributeValue(attr)"
              :type="
                attr.displayType === 'number'
                  ? 'number'
                  : attr.displayType === 'date'
                    ? 'date'
                    : attr.displayType === 'link'
                      ? 'url'
                      : 'text'
              "
              :disabled="isCustomAttributeReadOnly(attr.key)"
              :placeholder="attr.label"
              @input="
                event => setCustomAttributeValue(attr, event.target.value)
              "
            />
          </label>
        </div>
      </div>
    </div>
    <div class="flex flex-row justify-start w-full gap-2 px-0 py-2">
      <NextButton
        type="submit"
        :label="$t('CONTACT_FORM.FORM.SUBMIT')"
        :is-loading="inProgress"
      />
      <NextButton
        faded
        slate
        type="reset"
        :label="$t('CONTACT_FORM.FORM.CANCEL')"
        @click.prevent="onCancel"
      />
    </div>
  </form>
</template>
