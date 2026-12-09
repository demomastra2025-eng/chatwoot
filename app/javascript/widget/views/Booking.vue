<script>
import { useRouter } from 'vue-router';
import BookingAPI from '../api/booking';
import configMixin from '../mixins/configMixin';

const generateIdempotencyKey = () => {
  if (
    typeof crypto !== 'undefined' &&
    typeof crypto.randomUUID === 'function'
  ) {
    return crypto.randomUUID();
  }
  return `${Date.now()}-${Math.random().toString(36).slice(2, 12)}`;
};

const isAbortError = error =>
  error?.code === 'ERR_CANCELED' ||
  error?.name === 'AbortError' ||
  error?.name === 'CanceledError';

const PROFILE_RESETTABLE_FIELDS = ['client_phone'];

const normalizeIinDigits = value => String(value || '').replace(/\D/g, '');
const normalizeIdentityText = value =>
  String(value || '')
    .trim()
    .replace(/\s+/g, ' ')
    .toLowerCase();

export default {
  name: 'WidgetBooking',
  mixins: [configMixin],
  setup() {
    const router = useRouter();
    return { router };
  },
  data() {
    return {
      isLoadingConfig: true,
      isLoadingSlots: false,
      isSubmitting: false,
      step: 1,
      errorMessage: '',
      nearestDateSuggestion: null,
      idempotencyKey: '',
      slotsRequestSeq: 0,
      submitRequestSeq: 0,
      slotsAbortController: null,
      config: {
        enabled: false,
        clinic_preset: 'default',
        clinic_title: '',
        specialist_label: '',
        service_label: '',
        confirm_cta: '',
        notes_helper: '',
        show_services: false,
        require_service: false,
        init_service_id: '',
        selected_service: null,
        show_visit_reason: false,
        visit_reasons: [],
        default_visit_reason: '',

        services: [],
        specialists: [],
        dates: [],
        field_flags: {},
        prefill: {},
        whatsapp_phone: null,
      },
      form: {
        service_id: '',
        resource_id: '',
        booking_date: '',
        slot_key: '',
        visit_reason: '',
        client_first_name: '',
        client_last_name: '',
        client_middle_name: '',
        client_phone: '',
        client_birth_date: '',
        client_iin: '',
        notes: '',
      },
      prefilledProfile: {
        client_first_name: '',
        client_last_name: '',
        client_iin: '',
        client_middle_name: '',
        client_phone: '',
        client_birth_date: '',
      },
      manuallyEditedFields: {
        client_middle_name: false,
        client_phone: false,
        client_birth_date: false,
      },
      clearedPrefilledFields: {
        client_middle_name: false,
        client_phone: false,
        client_birth_date: false,
      },
      slots: [],
      selectedSlotObj: null,
      confirmedResult: null,
    };
  },
  computed: {
    filteredServices() {
      return this.config.services || [];
    },
    showServiceSelector() {
      return (
        Boolean(this.config.show_services) && this.filteredServices.length > 0
      );
    },
    selectedServiceObj() {
      if (!this.form.service_id) return null;
      const targetId = String(this.form.service_id);
      const fromList = (this.config.services || []).find(
        s => String(s.id) === targetId
      );
      if (fromList) return fromList;
      if (
        this.config.selected_service &&
        String(this.config.selected_service.id) === targetId
      ) {
        return this.config.selected_service;
      }
      return null;
    },
    filteredSpecialists() {
      const list = this.config.specialists || [];

      if (!this.form.service_id) return list;
      const selectedSvc = this.selectedServiceObj;
      if (!selectedSvc || !selectedSvc.resource_ids?.length) return list;
      return list.filter(sp =>
        selectedSvc.resource_ids.includes(String(sp.id))
      );
    },
    selectedServiceName() {
      const svc = this.selectedServiceObj;
      return svc ? svc.public_display_name || svc.name : '';
    },
    selectedDateLabel() {
      const d = (this.config.dates || []).find(
        item => item.id === this.form.booking_date
      );
      return d ? d.label : this.form.booking_date;
    },

    selectedSpecialist() {
      const resourceId =
        this.selectedSlotObj?.resource_id || this.form.resource_id;
      if (!resourceId) return null;
      return (
        (this.config.specialists || []).find(
          sp => String(sp.id) === String(resourceId)
        ) || null
      );
    },
    effectiveFieldFlags() {
      return (
        this.selectedSlotObj?.field_flags ||
        this.selectedSpecialist?.field_flags ||
        this.config.field_flags ||
        {}
      );
    },
    showVisitReasonField() {
      return false;
    },
    showLastNameField() {
      return false;
    },
    showMiddleNameField() {
      return false;
    },
    showIinField() {
      return true;
    },
    showBirthDateField() {
      return false;
    },
    showNameConfirmationHint() {
      return false;
    },
    brandColor() {
      return this.widgetColor || '#1f93ff';
    },
  },
  watch: {
    'form.client_first_name'() {
      this.syncPrefilledFieldsForIin();
    },
    'form.client_last_name'() {
      this.syncPrefilledFieldsForIin();
    },
    'form.client_iin'(newValue) {
      this.syncPrefilledFieldsForIin(newValue);
    },
  },
  async mounted() {
    await this.loadBookingConfig();
  },
  beforeUnmount() {
    if (this.slotsAbortController) {
      this.slotsAbortController.abort();
      this.slotsAbortController = null;
    }
  },
  methods: {
    formatDisplayName(item) {
      return item?.public_display_name || item?.name || '';
    },
    markFieldManuallyEdited(field) {
      this.manuallyEditedFields[field] = true;
      this.clearedPrefilledFields[field] = false;
    },
    hasChangedPrefilledName() {
      const prefilledFirst = this.prefilledProfile.client_first_name;
      const prefilledLast = this.prefilledProfile.client_last_name;
      const firstChanged =
        Boolean(prefilledFirst) &&
        normalizeIdentityText(this.form.client_first_name) !== prefilledFirst;
      const lastChanged =
        Boolean(prefilledLast) &&
        this.showLastNameField &&
        normalizeIdentityText(this.form.client_last_name) !== prefilledLast;
      return firstChanged || lastChanged;
    },
    isDifferentPatientForPrefill(rawIin = this.form.client_iin) {
      const prefilledIin = this.prefilledProfile.client_iin;
      const currentIin = this.showIinField ? normalizeIinDigits(rawIin) : '';
      if (prefilledIin && this.showIinField) {
        return currentIin !== prefilledIin;
      }
      if (this.showNameConfirmationHint) {
        return true;
      }
      return this.hasChangedPrefilledName();
    },
    syncPrefilledFieldsForIin(rawIin = this.form.client_iin) {
      const prefilledIin = this.prefilledProfile.client_iin;
      const hasPrefilledName = Boolean(
        this.prefilledProfile.client_first_name ||
          this.prefilledProfile.client_last_name
      );
      if (!prefilledIin && !hasPrefilledName) return;

      if (this.isDifferentPatientForPrefill(rawIin)) {
        PROFILE_RESETTABLE_FIELDS.forEach(field => {
          if (
            !this.manuallyEditedFields[field] &&
            this.prefilledProfile[field] &&
            this.form[field] === this.prefilledProfile[field]
          ) {
            this.form[field] = '';
            this.clearedPrefilledFields[field] = true;
          }
        });
        return;
      }

      PROFILE_RESETTABLE_FIELDS.forEach(field => {
        if (
          !this.manuallyEditedFields[field] &&
          this.clearedPrefilledFields[field] &&
          !this.form[field]
        ) {
          this.form[field] = this.prefilledProfile[field];
          this.clearedPrefilledFields[field] = false;
        }
      });
    },
    async loadBookingConfig() {
      this.isLoadingConfig = true;
      this.errorMessage = '';
      try {
        const { data } = await BookingAPI.getConfig();
        this.config = { ...this.config, ...data };
        if (data.enabled) {
          if (data.init_service_id) {
            this.form.service_id = String(data.init_service_id);
          } else if (
            this.config.show_services &&
            this.config.require_service &&
            this.filteredServices.length
          ) {
            this.form.service_id = String(this.filteredServices[0].id);
          } else {
            this.form.service_id = '';
          }
          this.form.booking_date = data.dates?.[0]?.id || '';
          this.form.visit_reason =
            data.prefill?.init_visit_reason || data.default_visit_reason || '';
          const needsNameConfirmation = Boolean(
            data.prefill?.needs_name_confirmation
          );
          const prefilledIin = data.prefill?.init_iin || '';
          const suppressUnconfirmedOwnerPrefill =
            needsNameConfirmation && !normalizeIinDigits(prefilledIin);
          const prefilledFirstName = needsNameConfirmation
            ? ''
            : data.prefill?.init_first_name || '';
          const prefilledLastName = needsNameConfirmation
            ? ''
            : data.prefill?.init_last_name || '';
          const prefilledMiddleName = suppressUnconfirmedOwnerPrefill
            ? ''
            : data.prefill?.init_middle_name || '';
          const prefilledPhone = suppressUnconfirmedOwnerPrefill
            ? ''
            : data.prefill?.init_phone || '';
          const prefilledBirthDate = suppressUnconfirmedOwnerPrefill
            ? ''
            : data.prefill?.init_birth_date || '';

          this.prefilledProfile = {
            client_first_name: normalizeIdentityText(prefilledFirstName),
            client_last_name: normalizeIdentityText(prefilledLastName),
            client_iin: normalizeIinDigits(prefilledIin),
            client_middle_name: prefilledMiddleName,
            client_phone: prefilledPhone,
            client_birth_date: prefilledBirthDate,
          };
          this.manuallyEditedFields = {
            client_middle_name: false,
            client_phone: false,
            client_birth_date: false,
          };
          this.clearedPrefilledFields = {
            client_middle_name: false,
            client_phone: false,
            client_birth_date: false,
          };

          this.form.client_first_name = prefilledFirstName;
          this.form.client_last_name = prefilledLastName;
          this.form.client_middle_name = prefilledMiddleName;
          this.form.client_phone = prefilledPhone;
          this.form.client_birth_date = prefilledBirthDate;
          this.form.client_iin = prefilledIin;
          this.syncSelectedSpecialist();
          this.isLoadingConfig = false;
          await this.fetchSlots();
        }
      } catch {
        this.errorMessage = this.$t('BOOKING.ERRORS.LOAD_CONFIG');
      } finally {
        this.isLoadingConfig = false;
      }
    },
    syncSelectedSpecialist() {
      const list = this.filteredSpecialists;
      if (!list.length) {
        this.form.resource_id = '';
        return;
      }
      if (!list.some(sp => String(sp.id) === String(this.form.resource_id))) {
        this.form.resource_id = String(list[0].id);
      }
    },

    async onSelectionChange() {
      this.syncSelectedSpecialist();
      await this.fetchSlots();
    },
    async fetchSlots({ preserveError = false } = {}) {
      if (!this.form.booking_date) return;
      if (!this.form.resource_id) {
        this.slots = [];
        this.nearestDateSuggestion = null;
        return;
      }

      if (this.slotsAbortController) {
        this.slotsAbortController.abort();
      }
      const controller =
        typeof AbortController !== 'undefined' ? new AbortController() : null;
      this.slotsAbortController = controller;
      const requestId = this.slotsRequestSeq + 1;
      this.slotsRequestSeq = requestId;

      this.isLoadingSlots = true;
      if (!preserveError) {
        this.errorMessage = '';
      }
      this.nearestDateSuggestion = null;
      this.form.slot_key = '';
      this.selectedSlotObj = null;

      try {
        const params = {
          resource_id: this.form.resource_id,
          booking_date: this.form.booking_date,
        };
        if (this.form.service_id) {
          params.service_id = this.form.service_id;
        }

        const { data } = await BookingAPI.getSlots(
          params,
          controller ? { signal: controller.signal } : {}
        );
        if (requestId !== this.slotsRequestSeq) return;

        this.slots = data.slots || [];
        if (data.error && !this.errorMessage) {
          this.errorMessage = data.error;
        }
        if (!this.slots.length && data.nearest_date) {
          this.nearestDateSuggestion = {
            date: data.nearest_date,
            label: data.nearest_date_label || data.nearest_date,
          };
        }
      } catch (error) {
        if (requestId !== this.slotsRequestSeq || isAbortError(error)) return;
        this.slots = [];
      } finally {
        if (requestId === this.slotsRequestSeq) {
          this.isLoadingSlots = false;
          if (this.slotsAbortController === controller) {
            this.slotsAbortController = null;
          }
        }
      }
    },
    async applyNearestDate() {
      if (!this.nearestDateSuggestion?.date) return;
      this.form.booking_date = this.nearestDateSuggestion.date;
      await this.fetchSlots();
    },
    selectSlot(slot) {
      this.submitRequestSeq += 1;
      this.isSubmitting = false;
      this.form.slot_key = slot.key;
      this.selectedSlotObj = slot;
      this.syncPrefilledFieldsForIin();
      this.idempotencyKey = generateIdempotencyKey();
      this.errorMessage = '';
      this.step = 2;
    },
    goBackToSlots() {
      if (this.isSubmitting) return;
      this.submitRequestSeq += 1;
      this.errorMessage = '';
      this.step = 1;
    },
    buildBookingPayload() {
      const payload = {
        resource_id: this.form.resource_id,
        booking_date: this.form.booking_date,
        slot_key: this.form.slot_key,
        client_first_name: this.form.client_first_name,
        client_phone: this.form.client_phone,
        client_iin: this.form.client_iin,
        idempotency_key: this.idempotencyKey,
      };
      if (this.form.service_id) {
        payload.service_id = this.form.service_id;
      }
      return payload;
    },
    async submitBooking() {
      if (this.isSubmitting) return;
      if (!this.form.slot_key) {
        this.errorMessage = this.$t('BOOKING.ERRORS.SELECT_SLOT');
        return;
      }
      if (!this.idempotencyKey) {
        this.idempotencyKey = generateIdempotencyKey();
      }
      this.submitRequestSeq += 1;
      const requestId = this.submitRequestSeq;
      const submittedSlotKey = this.form.slot_key;
      this.isSubmitting = true;
      this.errorMessage = '';
      try {
        const { data } = await BookingAPI.createBooking(
          this.buildBookingPayload()
        );
        if (
          requestId !== this.submitRequestSeq ||
          this.step !== 2 ||
          this.form.slot_key !== submittedSlotKey
        ) {
          return;
        }
        this.confirmedResult = data;
        this.step = 3;
      } catch (error) {
        if (
          requestId !== this.submitRequestSeq ||
          this.step !== 2 ||
          this.form.slot_key !== submittedSlotKey
        ) {
          return;
        }
        const errData = error?.response?.data || {};
        const isSlotTaken =
          errData.code === 'SLOT_TAKEN' ||
          errData.code === 'SLOT_CONFLICT' ||
          error?.response?.status === 409;
        this.errorMessage =
          errData.error ||
          (isSlotTaken
            ? this.$t('BOOKING.ERRORS.SLOT_TAKEN')
            : this.$t('BOOKING.ERRORS.CREATE_FAILED'));
        if (isSlotTaken) {
          this.step = 1;
          await this.fetchSlots({ preserveError: true });
        }
      } finally {
        if (requestId === this.submitRequestSeq) {
          this.isSubmitting = false;
        }
      }
    },
    openChat() {
      this.router.replace({ name: 'messages' });
    },
  },
};
</script>

<template>
  <div class="flex flex-1 flex-col overflow-y-auto px-4 py-3 text-n-slate-12">
    <div
      v-if="isLoadingConfig"
      class="flex flex-1 items-center justify-center py-12"
    >
      <span class="text-sm text-n-slate-11">
        {{ $t('BOOKING.LOADING_SCHEDULE') }}
      </span>
    </div>

    <div
      v-else-if="!config.enabled"
      class="flex flex-1 flex-col items-center justify-center gap-3 py-10 text-center"
    >
      <p class="text-sm text-n-slate-11">
        {{ $t('BOOKING.UNAVAILABLE') }}
      </p>
      <button
        type="button"
        class="rounded-xl px-4 py-2 text-sm font-medium text-white"
        :style="{ backgroundColor: brandColor }"
        @click="openChat"
      >
        {{ $t('BOOKING.WRITE_TO_CHAT') }}
      </button>
    </div>

    <!-- STEP 1: Choose Branch, Service, Specialist, Date & Time Slot -->
    <div v-else-if="step === 1" class="flex flex-col gap-3.5">
      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-3.5 shadow-sm">
        <div class="mb-2.5 flex items-center justify-between gap-2">
          <h3 class="m-0 text-sm font-semibold text-n-slate-12">
            {{ $t('BOOKING.TITLE')
            }}{{ config.clinic_title ? ` • ${config.clinic_title}` : '' }}
          </h3>
          <span
            class="shrink-0 rounded-full bg-n-teal-9/10 px-2 py-0.5 text-[11px] font-medium text-n-teal-11"
          >
            {{ $t('BOOKING.FREE_SLOTS_BADGE') }}
          </span>
        </div>

        <div class="flex flex-col gap-2.5">
          <label
            v-if="showServiceSelector"
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-11"
          >
            <span>
              {{ config.service_label || $t('BOOKING.FIELDS.SERVICE')
              }}{{ config.require_service ? ' *' : '' }}
            </span>
            <select
              v-model="form.service_id"
              :required="Boolean(config.require_service)"
              data-testid="widget-booking-service"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @change="onSelectionChange"
            >
              <option v-if="!config.require_service" value="">
                {{ $t('BOOKING.FIELDS.ALL_SERVICES') }}
              </option>
              <option
                v-for="svc in filteredServices"
                :key="svc.id"
                :value="svc.id"
              >
                {{ formatDisplayName(svc)
                }}{{
                  svc.duration_min
                    ? ` (${svc.duration_min} ${$t('BOOKING.DURATION_MIN')})`
                    : ''
                }}
              </option>
            </select>
          </label>

          <label
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-11"
          >
            <span>{{
              config.specialist_label || $t('BOOKING.FIELDS.SPECIALIST')
            }}</span>
            <select
              v-model="form.resource_id"
              required
              data-testid="widget-booking-specialist"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @change="fetchSlots"
            >
              <option
                v-for="sp in filteredSpecialists"
                :key="sp.id"
                :value="sp.id"
              >
                {{ formatDisplayName(sp)
                }}{{ sp.specialty ? ` — ${sp.specialty}` : '' }}
              </option>
            </select>
          </label>

          <label
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-11"
          >
            <span>{{ $t('BOOKING.FIELDS.DATE') }}</span>
            <select
              v-model="form.booking_date"
              data-testid="widget-booking-date"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @change="fetchSlots"
            >
              <option v-for="d in config.dates" :key="d.id" :value="d.id">
                {{ d.label }}
              </option>
            </select>
          </label>
        </div>
      </div>

      <div
        v-if="errorMessage"
        data-testid="widget-booking-error"
        class="rounded-lg border border-n-ruby-6 bg-n-ruby-3 px-3 py-2 text-xs text-n-ruby-11"
      >
        {{ errorMessage }}
      </div>

      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-3.5 shadow-sm">
        <p class="mb-2.5 text-xs font-semibold text-n-slate-12">
          {{ $t('BOOKING.AVAILABLE_TIME', { date: selectedDateLabel }) }}
        </p>

        <div
          v-if="isLoadingSlots"
          class="py-6 text-center text-xs text-n-slate-11"
        >
          {{ $t('BOOKING.LOADING_SLOTS') }}
        </div>

        <div
          v-else-if="!slots.length"
          class="flex flex-col items-center gap-2 py-4 text-center"
        >
          <p class="m-0 text-xs text-n-slate-11">
            {{ $t('BOOKING.NO_SLOTS') }}
          </p>
          <button
            v-if="nearestDateSuggestion"
            type="button"
            data-testid="widget-booking-nearest-date"
            class="rounded-lg border border-n-weak bg-n-surface-1 px-3 py-1.5 text-xs font-medium text-n-slate-12 hover:bg-n-alpha-2"
            @click="applyNearestDate"
          >
            {{
              $t('BOOKING.NEAREST_DATE_CTA', {
                date: nearestDateSuggestion.label,
              })
            }}
          </button>
        </div>

        <div v-else class="grid grid-cols-2 gap-2">
          <button
            v-for="slot in slots"
            :key="slot.key"
            type="button"
            data-testid="widget-booking-slot-btn"
            class="flex flex-col items-start rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-left transition hover:border-n-brand"
            @click="selectSlot(slot)"
          >
            <span class="text-xs font-semibold text-n-slate-12">
              {{ slot.time_label }}
            </span>
            <span class="w-full truncate text-[11px] text-n-slate-11">
              {{ slot.resource_name }}
            </span>
          </button>
        </div>
      </div>
    </div>

    <!-- STEP 2: Patient Details -->
    <form
      v-else-if="step === 2"
      class="flex flex-col gap-3"
      @submit.prevent="submitBooking"
    >
      <div class="rounded-xl border border-n-weak bg-n-solid-2 p-3.5 shadow-sm">
        <div
          class="mb-3 flex items-center justify-between gap-2 border-b border-n-weak pb-2.5"
        >
          <div class="min-w-0">
            <p class="m-0 truncate text-xs font-semibold text-n-slate-12">
              {{ selectedSlotObj?.resource_name }}
            </p>
            <p class="m-0 text-[11px] text-n-slate-11">
              {{ selectedDateLabel }} • {{ selectedSlotObj?.time_label }}
              <template v-if="selectedServiceName">
                • {{ selectedServiceName }}
              </template>
            </p>
          </div>
          <button
            type="button"
            data-testid="widget-booking-change-slot"
            :disabled="isSubmitting"
            class="shrink-0 rounded-md border border-n-weak px-2 py-1 text-[11px] text-n-slate-11 hover:text-n-slate-12 disabled:cursor-not-allowed disabled:opacity-50"
            @click="goBackToSlots"
          >
            {{ $t('BOOKING.CHANGE_SLOT') }}
          </button>
        </div>

        <div
          v-if="errorMessage"
          data-testid="widget-booking-error"
          class="mb-3 rounded-lg border border-n-ruby-6 bg-n-ruby-3 px-3 py-2 text-xs text-n-ruby-11"
        >
          {{ errorMessage }}
        </div>

        <div class="flex flex-col gap-2.5">
          <label
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-12"
          >
            <span>{{ $t('BOOKING.FORM.FIRST_NAME') }} *</span>
            <input
              v-model="form.client_first_name"
              type="text"
              required
              data-testid="widget-booking-first-name"
              :placeholder="$t('BOOKING.FORM.FIRST_NAME_PLACEHOLDER')"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @input="syncPrefilledFieldsForIin()"
            />
          </label>

          <label
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-12"
          >
            <span>{{ $t('BOOKING.FORM.PHONE') }} *</span>
            <input
              v-model="form.client_phone"
              type="tel"
              required
              data-testid="widget-booking-phone"
              :placeholder="$t('BOOKING.FORM.PHONE_PLACEHOLDER')"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @input="markFieldManuallyEdited('client_phone')"
            />
          </label>

          <label
            class="flex flex-col gap-1 text-xs font-medium text-n-slate-12"
          >
            <span>
              {{ $t('BOOKING.FORM.IIN') }}
              {{ effectiveFieldFlags.require_iin ? '*' : '' }}
            </span>
            <input
              v-model="form.client_iin"
              type="text"
              maxlength="12"
              :required="Boolean(effectiveFieldFlags.require_iin)"
              data-testid="widget-booking-iin"
              :placeholder="$t('BOOKING.FORM.IIN_PLACEHOLDER')"
              class="w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-xs text-n-slate-12"
              @input="syncPrefilledFieldsForIin(form.client_iin)"
            />
          </label>
        </div>

        <button
          type="submit"
          data-testid="widget-booking-submit"
          :disabled="isSubmitting"
          class="mt-3.5 w-full rounded-xl px-4 py-2.5 text-xs font-semibold text-white shadow-sm disabled:opacity-60"
          :style="{ backgroundColor: brandColor }"
        >
          {{
            isSubmitting
              ? $t('BOOKING.FORM.SUBMITTING')
              : config.confirm_cta || $t('BOOKING.FORM.CONFIRM_CTA')
          }}
        </button>
      </div>
    </form>

    <!-- STEP 3: Confirmed + Inbound-First WhatsApp Ticket Button -->
    <div
      v-else-if="step === 3 && confirmedResult"
      data-testid="widget-booking-success"
      class="flex flex-col gap-3 rounded-xl border border-n-weak bg-n-solid-2 p-4 text-center shadow-sm"
    >
      <div
        class="mx-auto flex h-10 w-10 items-center justify-center rounded-full bg-n-teal-9/15 text-lg text-n-teal-11"
      >
        {{ '✓' }}
      </div>
      <h3 class="m-0 text-base font-semibold text-n-slate-12">
        {{ $t('BOOKING.SUCCESS.TITLE') }}
      </h3>
      <div
        class="rounded-lg bg-n-alpha-2 p-3 text-left text-xs text-n-slate-12"
      >
        <p class="m-0 font-semibold">
          {{ confirmedResult.appointment.resource_name }}
        </p>
        <p
          v-if="confirmedResult.appointment.service_name"
          class="m-0 mt-0.5 text-n-slate-11"
        >
          {{ confirmedResult.appointment.service_name }}
        </p>

        <p class="m-0 mt-1 font-medium">
          {{ '📅' }} {{ confirmedResult.appointment.date_label }} {{ '•' }}
          {{ confirmedResult.appointment.time_label }}
        </p>
        <p class="m-0 mt-0.5 text-n-slate-11">
          {{
            $t('BOOKING.SUCCESS.PATIENT', {
              name: confirmedResult.appointment.client_name,
              phone: confirmedResult.appointment.client_phone,
            })
          }}
        </p>
      </div>

      <a
        v-if="confirmedResult.whatsapp_deeplink"
        :href="confirmedResult.whatsapp_deeplink"
        target="_blank"
        rel="noopener noreferrer"
        data-testid="widget-booking-whatsapp-deeplink"
        class="inline-flex w-full items-center justify-center gap-2 rounded-xl bg-[#25D366] px-4 py-2.5 text-xs font-semibold text-white no-underline shadow-sm"
      >
        <span>{{ $t('BOOKING.SUCCESS.WHATSAPP_CTA') }}</span>
      </a>

      <button
        type="button"
        class="w-full rounded-xl border border-n-weak bg-n-surface-1 px-4 py-2 text-xs font-medium text-n-slate-12"
        @click="openChat"
      >
        {{ $t('BOOKING.SUCCESS.OPEN_CHAT') }}
      </button>
    </div>
  </div>
</template>
