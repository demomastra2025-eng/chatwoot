<script setup>
import { computed, onMounted, reactive, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { required, email } from '@vuelidate/validators';
import { useVuelidate } from '@vuelidate/core';
import { splitName } from '@chatwoot/utils';
import countries from 'shared/constants/countries.js';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { isProviderOwnedAttribute } from 'dashboard/helper/providerOwnedAttributes';
import Input from 'dashboard/components-next/input/Input.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import PhoneNumberInput from 'dashboard/components-next/phonenumberinput/PhoneNumberInput.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';

const props = defineProps({
  contactData: {
    type: Object,
    default: null,
  },
  isDetailsView: {
    type: Boolean,
    default: false,
  },
  isNewContact: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['update']);

const { t } = useI18n();
const store = useStore();
const verifiedAgentsGetter = useMapGetter('agents/getVerifiedAgents');
const attributesByModelGetter = useMapGetter('attributes/getAttributesByModel');
const contactAttributesDirectGetter = useMapGetter(
  'attributes/getContactAttributes'
);

const verifiedAgents = computed(() =>
  Array.isArray(verifiedAgentsGetter?.value) ? verifiedAgentsGetter.value : []
);

const contactAttributeDefinitions = computed(() => {
  const byModel =
    typeof attributesByModelGetter?.value === 'function'
      ? attributesByModelGetter.value('contact_attribute')
      : null;
  let rawList = [];
  if (Array.isArray(byModel)) {
    rawList = byModel;
  } else if (Array.isArray(contactAttributesDirectGetter?.value)) {
    rawList = contactAttributesDirectGetter.value;
  }

  return rawList
    .map(def => ({
      key: def.attributeKey || def.attribute_key || '',
      label:
        def.attributeDisplayName ||
        def.attribute_display_name ||
        def.attributeKey ||
        def.attribute_key ||
        '',
      displayType:
        def.attributeDisplayType || def.attribute_display_type || 'text',
      values: Array.isArray(def.attributeValues || def.attribute_values)
        ? def.attributeValues || def.attribute_values
        : [],
    }))
    .filter(def => Boolean(def.key));
});

const ownerOptions = computed(() => [
  {
    value: '',
    label: t('CONTACT_PANEL.OWNER_UNASSIGNED'),
  },
  ...verifiedAgents.value.map(agent => ({
    value: String(agent.id),
    label: agent.availableName || agent.name || agent.email || String(agent.id),
  })),
]);

const FORM_CONFIG = {
  FIRST_NAME: { field: 'firstName' },
  LAST_NAME: { field: 'lastName' },
  EMAIL_ADDRESS: { field: 'email' },
  PHONE_NUMBER: { field: 'phoneNumber' },
  CITY: { field: 'additionalAttributes.city' },
  COUNTRY: { field: 'additionalAttributes.countryCode' },
  BIO: { field: 'additionalAttributes.description' },
  COMPANY_NAME: { field: 'additionalAttributes.companyName' },
};

const SOCIAL_CONFIG = {
  LINKEDIN: 'i-ri-linkedin-box-fill',
  FACEBOOK: 'i-ri-facebook-circle-fill',
  INSTAGRAM: 'i-ri-instagram-line',
  TELEGRAM: 'i-ri-telegram-fill',
  TIKTOK: 'i-ri-tiktok-fill',
  TWITTER: 'i-ri-twitter-x-fill',
  GITHUB: 'i-ri-github-fill',
};

const buildDefaultState = () => ({
  id: 0,
  name: '',
  email: '',
  firstName: '',
  lastName: '',
  phoneNumber: '',
  ownerId: null,
  customAttributes: {},
  additionalAttributes: {
    description: '',
    companyName: '',
    countryCode: '',
    country: '',
    city: '',
    socialProfiles: {
      facebook: '',
      github: '',
      instagram: '',
      telegram: '',
      tiktok: '',
      linkedin: '',
      twitter: '',
    },
  },
});

const state = reactive(buildDefaultState());
let hasEditedCustomAttributes = false;
let hasEditedOwner = false;

const validationRules = {
  firstName: { required },
  email: { email },
};

const v$ = useVuelidate(validationRules, state);

const isFormInvalid = computed(() => v$.value.$invalid);

const rawContactCustomAttributes = computed(
  () =>
    props.contactData?.customAttributes ||
    props.contactData?.custom_attributes ||
    {}
);

const isCustomAttributeReadOnly = key =>
  isProviderOwnedAttribute(key, rawContactCustomAttributes.value);

const buildEmitPayload = () => {
  const {
    firstName,
    lastName,
    ownerId,
    customAttributes,
    ...stateWithoutNames
  } = state;
  const payload = { ...stateWithoutNames };

  if (hasEditedOwner) {
    payload.ownerId = ownerId ? Number(ownerId) : null;
  }

  if (hasEditedCustomAttributes) {
    const editableCustomAttributes = {};
    Object.entries(customAttributes || {}).forEach(([key, value]) => {
      if (isCustomAttributeReadOnly(key)) return;
      editableCustomAttributes[key] = value;
    });
    payload.customAttributes = editableCustomAttributes;
  }

  return payload;
};

const syncStateFromContact = contactData => {
  const {
    id = 0,
    name = '',
    email: emailAddress = '',
    phoneNumber = '',
    ownerId = null,
    owner = null,
    additionalAttributes = {},
  } = contactData || {};
  const incomingCustomAttributes =
    contactData?.customAttributes || contactData?.custom_attributes || {};
  const isDifferentContact = id !== state.id;

  // A parent echo must preserve the name parts the user is editing.
  // Split again only for a different contact or an externally changed name.
  const { firstName, lastName } =
    id === state.id && name === state.name ? state : splitName(name || '');
  const {
    description = '',
    companyName = '',
    countryCode = '',
    country = '',
    city = '',
    socialTelegramUserName = '',
    socialProfiles = {},
  } = additionalAttributes || {};

  const telegramUsername =
    socialProfiles?.telegram || socialTelegramUserName || '';
  const resolvedOwnerId = ownerId ?? contactData?.owner_id ?? owner?.id ?? null;

  if (isDifferentContact) {
    hasEditedCustomAttributes = false;
    hasEditedOwner = false;
  }

  Object.assign(state, {
    id,
    name,
    firstName,
    lastName,
    email: emailAddress,
    phoneNumber,
    ownerId: hasEditedOwner ? state.ownerId : resolvedOwnerId,
    customAttributes: hasEditedCustomAttributes
      ? state.customAttributes
      : { ...incomingCustomAttributes },
    additionalAttributes: {
      description,
      companyName,
      countryCode,
      country,
      city,
      socialProfiles: {
        ...socialProfiles,
        telegram: telegramUsername,
      },
    },
  });
};

const prepareStateBasedOnProps = () => {
  if (props.isNewContact && !props.contactData) {
    hasEditedCustomAttributes = false;
    hasEditedOwner = false;
    Object.assign(state, buildDefaultState());
    return;
  }

  syncStateFromContact(props.contactData);
};

const countryOptions = computed(() =>
  countries.map(({ name, id }) => ({ label: name, value: id }))
);

const editDetailsForm = computed(() =>
  Object.keys(FORM_CONFIG)
    .filter(key => !(props.isDetailsView && key === 'PHONE_NUMBER'))
    .map(key => ({
      key,
      placeholder: t(
        `CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.FORM.${key}.PLACEHOLDER`
      ),
    }))
);

const socialProfilesForm = computed(() =>
  Object.entries(SOCIAL_CONFIG).map(([key, icon]) => ({
    key,
    placeholder: t(`CONTACTS_LAYOUT.CARD.SOCIAL_MEDIA.FORM.${key}.PLACEHOLDER`),
    icon,
  }))
);

const ownerSelection = computed({
  get: () => (state.ownerId ? String(state.ownerId) : ''),
  set: value => {
    hasEditedOwner = true;
    state.ownerId = value ? Number(value) : null;
    emit('update', buildEmitPayload());
  },
});

const getCustomAttributeValue = attr => {
  const val = state.customAttributes?.[attr.key];
  if (attr.displayType === 'checkbox') {
    return val === true || val === 'true';
  }
  return val === null || val === undefined ? '' : String(val);
};

const updateCustomAttributeValue = (attr, value) => {
  if (isCustomAttributeReadOnly(attr.key)) return;
  hasEditedCustomAttributes = true;
  if (attr.displayType === 'checkbox') {
    state.customAttributes[attr.key] = Boolean(value);
  } else if (attr.displayType === 'number') {
    state.customAttributes[attr.key] = value === '' ? '' : Number(value);
  } else {
    state.customAttributes[attr.key] = value;
  }
  emit('update', buildEmitPayload());
};

const listOptionsForAttribute = attr => [
  { value: '', label: '—' },
  ...attr.values.map(item => ({ value: String(item), label: String(item) })),
];

const isValidationField = key => {
  const field = FORM_CONFIG[key]?.field;
  return ['firstName', 'email'].includes(field);
};

const getValidationKey = key => {
  return FORM_CONFIG[key]?.field;
};

// Creates a computed property for two-way form field binding
const getFormBinding = key => {
  const field = FORM_CONFIG[key]?.field;
  if (!field) return null;

  return computed({
    get: () => {
      // Handle firstName/lastName fields
      if (field === 'firstName' || field === 'lastName') {
        return state[field]?.toString() || '';
      }

      // Handle nested vs non-nested fields
      const [base, nested] = field.split('.');
      // Example: 'email' → state.email
      // Example: 'additionalAttributes.city' → state.additionalAttributes.city
      return (nested ? state[base][nested] : state[base])?.toString() || '';
    },

    set: async value => {
      // Handle name fields specially to maintain the combined 'name' field
      if (field === 'firstName' || field === 'lastName') {
        state[field] = value;
        // Example: firstName="John", lastName="Doe" → name="John Doe"
        state.name = `${state.firstName} ${state.lastName}`.trim();
      } else {
        // Handle nested vs non-nested fields
        const [base, nested] = field.split('.');
        if (nested) {
          // Example: additionalAttributes.city = "New York"
          state[base][nested] = value;
        } else {
          // Example: email = "test@example.com"
          state[base] = value;
        }
      }

      const isFormValid = await v$.value.$validate();
      if (isFormValid) {
        emit('update', buildEmitPayload());
      }
    },
  });
};

const getMessageType = key => {
  return isValidationField(key) && v$.value[getValidationKey(key)]?.$error
    ? 'error'
    : 'info';
};

const handleCountrySelection = value => {
  const selectedCountry = countries.find(option => option.id === value);
  state.additionalAttributes.country = selectedCountry?.name || '';
  emit('update', buildEmitPayload());
};

const resetValidation = () => {
  v$.value.$reset();
};

const resetForm = () => {
  hasEditedCustomAttributes = false;
  hasEditedOwner = false;
  Object.assign(state, buildDefaultState());
};

watch(
  () => [
    props.contactData?.id,
    props.contactData?.name,
    props.contactData?.email,
    props.contactData?.phoneNumber,
    props.contactData?.ownerId,
    props.contactData?.additionalAttributes?.companyName,
  ],
  () => {
    prepareStateBasedOnProps();
  },
  { immediate: true }
);

onMounted(() => {
  if (!verifiedAgents.value.length && typeof store?.dispatch === 'function') {
    store.dispatch('agents/get');
  }
  if (
    !contactAttributeDefinitions.value.length &&
    typeof store?.dispatch === 'function'
  ) {
    store.dispatch('attributes/get', 0);
  }
});

// Expose state to parent component for avatar upload
defineExpose({
  state,
  resetValidation,
  isFormInvalid,
  resetForm,
});
</script>

<template>
  <div class="flex flex-col gap-6">
    <div class="flex flex-col items-start gap-2">
      <span class="py-1 text-sm font-medium text-n-slate-12">
        {{ t('CONTACTS_LAYOUT.CARD.EDIT_DETAILS_FORM.TITLE') }}
      </span>
      <div class="grid w-full grid-cols-1 gap-4 sm:grid-cols-2">
        <template v-for="item in editDetailsForm" :key="item.key">
          <ComboBox
            v-if="item.key === 'COUNTRY'"
            v-model="state.additionalAttributes.countryCode"
            :options="countryOptions"
            :placeholder="item.placeholder"
            class="[&>div>button]:h-8"
            :class="{
              '[&>div>button]:bg-n-alpha-black2 [&>div>button:not(.focused)]:!outline-transparent':
                !isDetailsView,
              '[&>div>button]:!bg-n-alpha-black2': isDetailsView,
            }"
            @update:model-value="handleCountrySelection"
          />
          <PhoneNumberInput
            v-else-if="item.key === 'PHONE_NUMBER'"
            v-model="getFormBinding(item.key).value"
            default-country="KZ"
            :placeholder="item.placeholder"
            :show-border="isDetailsView"
          />
          <Input
            v-else
            v-model="getFormBinding(item.key).value"
            :placeholder="item.placeholder"
            :message-type="getMessageType(item.key)"
            :custom-input-class="`h-8 !pt-1 !pb-1 ${
              !isDetailsView
                ? '[&:not(.error,.focus)]:!outline-transparent'
                : ''
            }`"
            class="w-full"
            @input="
              isValidationField(item.key) &&
                v$[getValidationKey(item.key)].$touch()
            "
            @blur="
              isValidationField(item.key) &&
                v$[getValidationKey(item.key)].$touch()
            "
          />
        </template>
        <ComboBox
          v-if="verifiedAgents.length"
          v-model="ownerSelection"
          data-test-id="contacts-form-owner"
          :options="ownerOptions"
          :placeholder="t('CONTACT_PANEL.OWNER_PLACEHOLDER')"
          class="[&>div>button]:h-8"
          :class="{
            '[&>div>button]:bg-n-alpha-black2 [&>div>button:not(.focused)]:!outline-transparent':
              !isDetailsView,
            '[&>div>button]:!bg-n-alpha-black2': isDetailsView,
          }"
        />
      </div>
    </div>

    <div
      v-if="contactAttributeDefinitions.length"
      data-test-id="contacts-form-custom-attributes"
      class="flex flex-col items-start gap-2"
    >
      <span class="py-1 text-sm font-medium text-n-slate-12">
        {{ t('CONTACTS_LAYOUT.DRAWER.CUSTOM_ATTRIBUTES') }}
      </span>
      <div class="grid w-full grid-cols-1 gap-3 sm:grid-cols-2">
        <div
          v-for="attr in contactAttributeDefinitions"
          :key="attr.key"
          class="flex flex-col gap-1"
        >
          <label
            v-if="attr.displayType !== 'checkbox'"
            class="text-xs font-medium text-n-slate-11"
          >
            {{ attr.label }}
          </label>
          <div
            v-if="attr.displayType === 'checkbox'"
            class="flex h-8 items-center gap-2"
          >
            <Checkbox
              :model-value="getCustomAttributeValue(attr)"
              :disabled="isCustomAttributeReadOnly(attr.key)"
              @update:model-value="val => updateCustomAttributeValue(attr, val)"
            />
            <span class="text-sm text-n-slate-12">{{ attr.label }}</span>
          </div>
          <ComboBox
            v-else-if="attr.displayType === 'list'"
            :model-value="getCustomAttributeValue(attr)"
            :options="listOptionsForAttribute(attr)"
            :disabled="isCustomAttributeReadOnly(attr.key)"
            :placeholder="attr.label"
            class="[&>div>button]:h-8"
            :class="{
              '[&>div>button]:bg-n-alpha-black2 [&>div>button:not(.focused)]:!outline-transparent':
                !isDetailsView,
              '[&>div>button]:!bg-n-alpha-black2': isDetailsView,
            }"
            @update:model-value="val => updateCustomAttributeValue(attr, val)"
          />
          <Input
            v-else
            :model-value="getCustomAttributeValue(attr)"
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
            :custom-input-class="`h-8 !pt-1 !pb-1 ${
              !isDetailsView
                ? '[&:not(.error,.focus)]:!outline-transparent'
                : ''
            }`"
            class="w-full"
            @update:model-value="val => updateCustomAttributeValue(attr, val)"
          />
        </div>
      </div>
    </div>

    <div class="flex flex-col items-start gap-2">
      <span class="py-1 text-sm font-medium text-n-slate-12">
        {{ t('CONTACTS_LAYOUT.CARD.SOCIAL_MEDIA.TITLE') }}
      </span>
      <div class="flex flex-wrap gap-2">
        <div
          v-for="item in socialProfilesForm"
          :key="item.key"
          class="flex items-center h-8 gap-2 px-2 rounded-lg"
          :class="{
            'bg-n-alpha-2 dark:bg-n-solid-2': isDetailsView,
            'bg-n-alpha-2 dark:bg-n-solid-3': !isDetailsView,
          }"
        >
          <Icon
            :icon="item.icon"
            class="flex-shrink-0 text-n-slate-11 size-4"
          />
          <input
            v-model="
              state.additionalAttributes.socialProfiles[item.key.toLowerCase()]
            "
            class="w-auto min-w-[100px] text-sm bg-transparent outline-none reset-base text-n-slate-12 dark:text-n-slate-12 placeholder:text-n-slate-10 dark:placeholder:text-n-slate-10"
            :placeholder="item.placeholder"
            :size="item.placeholder.length"
            @input="emit('update', buildEmitPayload())"
          />
        </div>
      </div>
    </div>
  </div>
</template>
