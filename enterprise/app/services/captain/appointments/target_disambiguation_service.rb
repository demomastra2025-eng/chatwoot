# frozen_string_literal: true

module Captain
  module Appointments
    class TargetDisambiguationService
      CONFIDENCE_THRESHOLD = 0.85
      AMBIGUOUS_CHOICE = 'ambiguous_need_clarification'
      ALL_APPOINTMENTS_CHOICE = 'all_appointments'
      CONFIRMED_BOOKER_HISTORY_STATUSES = %w[scheduled confirmed completed].freeze
      BOOKER_HISTORY_LIMIT = 50
      BIRTH_DATE_ATTR_KEYS = %w[client_birth_date patient_birth_date birth_date date_of_birth medelement_birth_date].freeze
      CONTACT_BIRTH_DATE_ATTR_KEYS = %w[medelement_birth_date birth_date date_of_birth patient_birth_date].freeze
      IIN_ATTR_KEYS = %w[client_identifier patient_iin iin medelement_iin].freeze
      CONTACT_IIN_ATTR_KEYS = %w[medelement_iin iin patient_iin client_identifier].freeze
      BookerNameSnapshot = Struct.new(
        :client_name, :client_first_name, :client_middle_name, :client_last_name, keyword_init: true
      )

      Result = Struct.new(:confirmed, :choice, :confidence, :candidates, :clarification_message, keyword_init: true) do
        def confirmed?
          confirmed == true
        end

        def clarification_error_message
          clarification_message
        end
      end

      def initialize(account:, conversation:, target_appointment:, action_type: :cancel, action: nil, **_extra)
        @account = account
        @conversation = conversation
        @target_appointment = target_appointment
        @action_type = (action || action_type || :cancel).to_sym
      end

      def perform
        return Result.new(confirmed: true, candidates: []) if conversation.blank? || target_appointment.blank?

        candidates = active_upcoming_candidates
        return Result.new(confirmed: true, candidates: candidates) if candidates.size < 2
        return Result.new(confirmed: true, candidates: candidates) unless incoming_customer_messages_exist?

        decision = request_decision(candidates)
        return Result.new(confirmed: true, candidates: candidates) if decision.nil?

        expected_key = "apt_#{target_appointment.id}"
        matched = (decision.choice == expected_key || decision.choice == ALL_APPOINTMENTS_CHOICE) &&
                  (decision.confidence.nil? || decision.confidence >= CONFIDENCE_THRESHOLD)

        if matched
          Result.new(
            confirmed: true,
            choice: decision.choice,
            confidence: decision.confidence,
            candidates: candidates
          )
        else
          Result.new(
            confirmed: false,
            choice: decision.choice,
            confidence: decision.confidence,
            candidates: candidates,
            clarification_message: build_clarification_message(candidates)
          )
        end
      rescue StandardError => e
        Rails.logger.warn("[Captain::Appointments::TargetDisambiguationService] Decision failed: #{e.class}: #{e.message}")
        Result.new(confirmed: true, candidates: candidates || [])
      end

      private

      attr_reader :account, :conversation, :target_appointment, :action_type

      def incoming_customer_messages_exist?
        conversation.messages.where(private: false, message_type: :incoming).exists?
      end

      def active_upcoming_candidates
        contact_id = conversation.contact_id || target_appointment.contact_id
        base_scope = account.scheduling_appointments.active_statuses.where('starts_at >= ?', 2.hours.ago)
        scoped = if contact_id.present?
                   base_scope.where(contact_id: contact_id)
                             .or(base_scope.where(patient_contact_id: contact_id))
                             .or(base_scope.where(conversation_id: conversation.id))
                 else
                   base_scope.where(conversation_id: conversation.id)
                 end
        @candidates = scoped.includes(:resource, :service, :contact, :patient_contact).order(:starts_at, :id).limit(8).to_a
      end

      def request_decision(candidates)
        model = ::Llm::Config.model_for(
          feature: 'appointment_disambiguation',
          account: account,
          fallback: 'perplexity/pplx-decider-v1.2'
        ).presence || 'perplexity/pplx-decider-v1.2'
        return nil unless ::Llm::OpenRouterDecisionClient.supported_model?(model)

        scope_id = ::Llm::IinTokenVault.conversation_scope_id(conversation)
        ::Llm::PiiSessionPseudonymizer.with_session_scope(
          account_id: account.id, scope_id: scope_id, conversation: conversation
        ) do
          seed_candidates_pii!(candidates)
          ::Llm::Runtime.decide(
            feature: :appointment_disambiguation,
            account: account,
            conversation: conversation,
            model: model,
            input: build_state(candidates),
            options: {
              decision_criteria: build_criteria(candidates),
              decision_instructions: build_instructions
            }
          )
        end
      end

      def seed_candidates_pii!(candidates)
        candidates.each { |apt| ::Llm::PiiSessionPseudonymizer.seed_appointment!(apt) }
        seed_booker_confirmed_names!(candidates)
      end

      def seed_booker_confirmed_names!(candidates)
        candidate_ids = candidates.map(&:id)
        candidates.filter_map(&:contact).uniq(&:id).each do |booker|
          card_words = downcased_name_words(patient_contact_name_parts(booker))
          confirmed = booker_confirmed_own_appointment(booker, card_words)
          next if confirmed.blank? || candidate_ids.include?(confirmed.id)

          ::Llm::PiiSessionPseudonymizer.seed_appointment!(booker_name_snapshot(confirmed))
        end
      end

      def booker_name_snapshot(apt)
        BookerNameSnapshot.new(
          client_name: apt.client_name,
          client_first_name: apt.client_first_name,
          client_middle_name: apt.client_middle_name,
          client_last_name: apt.client_last_name
        )
      end

      def tokenized_patient_name(apt)
        raw = patient_full_name(apt)
        return nil if raw.blank?

        raw.split.map { |part| ::Llm::PiiSessionPseudonymizer.tokenize_name(part) }.join(' ')
      end

      def patient_full_name(apt)
        patient = apt.patient_contact || apt.contact
        contact_parts = patient_contact_name_parts(patient)
        appointment_parts = appointment_client_name_parts(apt)
        parts = resolve_patient_name_parts(contact_parts, appointment_parts, apt)
        combine_patient_name_parts(*parts).presence
      end

      def resolve_patient_name_parts(contact_parts, appointment_parts, apt)
        return appointment_parts if contact_parts.blank?
        return contact_parts if appointment_parts.blank?

        contact_words = downcased_name_words(contact_parts)
        appointment_words = downcased_name_words(appointment_parts)
        return contact_parts if separate_patient_booker_overlap?(apt, appointment_words, contact_words)
        return appointment_parts if strict_name_superset?(appointment_words, contact_words)
        return booker_confirmed_parts_or(contact_parts, apt, contact_words) if (appointment_words - contact_words).empty?
        return appointment_parts if apt.patient_contact_id.blank?

        merge_appointment_middle_name(contact_parts, apt)
      end

      def booker_confirmed_parts_or(contact_parts, apt, contact_words)
        return contact_parts if separate_patient_contact?(apt) || apt.contact.blank?
        return contact_parts unless booker_own_appointment?(apt, apt.contact, contact_words)

        confirmed = booker_confirmed_own_appointment(apt.contact, contact_words)
        confirmed ? appointment_client_name_parts(confirmed) : contact_parts
      end

      def separate_patient_contact?(apt)
        apt.patient_contact_id.present? && apt.patient_contact_id != apt.contact_id
      end

      def booker_name_words(apt)
        return [] unless separate_patient_contact?(apt) && apt.contact.present?

        card_words = downcased_name_words(patient_contact_name_parts(apt.contact))
        (card_words + booker_own_appointment_words(apt.contact, card_words)).uniq
      end

      def booker_own_appointment_words(booker, card_words)
        booker_confirmed_superset_appointments(booker, card_words).flat_map do |cand|
          downcased_name_words(appointment_client_name_parts(cand))
        end.uniq
      end

      def booker_confirmed_own_appointment(booker, card_words)
        matches = booker_confirmed_superset_appointments(booker, card_words)
        return nil if matches.empty?
        return matches.first if matches.first.patient_contact_id == booker.id

        unique_word_sets = matches.map { |cand| downcased_name_words(appointment_client_name_parts(cand)).sort }.uniq
        unique_word_sets.one? ? matches.first : nil
      end

      def booker_confirmed_superset_appointments(booker, card_words)
        return [] if booker.blank? || card_words.blank?

        own = booker_own_appointments(booker)
        explicit = explicit_booker_supersets(own, booker, card_words)
        return explicit if explicit.any?

        legacy_booker_supersets(own, booker, card_words)
      end

      def explicit_booker_supersets(own, booker, card_words)
        own.select { |cand| cand.patient_contact_id == booker.id && superset_appointment?(cand, card_words) }
      end

      def legacy_booker_supersets(own, booker, card_words)
        return [] unless card_words.size >= 2

        own.select do |cand|
          legacy_appointment_belongs_to_booker?(cand, booker, card_words) &&
            superset_appointment?(cand, card_words)
        end
      end

      def superset_appointment?(cand, card_words)
        cand_words = downcased_name_words(appointment_client_name_parts(cand))
        strict_name_superset?(cand_words, card_words)
      end

      def booker_own_appointments(booker)
        @booker_own_appointments_cache ||= {}
        @booker_own_appointments_cache[booker.id] ||= (fetch_booker_own_appointments(booker) + in_memory_booker_appointments(booker)).uniq(&:id)
      end

      def fetch_booker_own_appointments(booker)
        base = account.scheduling_appointments.where(status: CONFIRMED_BOOKER_HISTORY_STATUSES)
        base.where(patient_contact_id: booker.id)
            .or(base.where(patient_contact_id: nil, contact_id: booker.id))
            .select(:id, :contact_id, :patient_contact_id, :client_name,
                    :client_first_name, :client_middle_name, :client_last_name,
                    :client_birth_date, :client_identifier, :custom_attributes, :starts_at, :status)
            .order(starts_at: :desc, id: :desc)
            .limit(BOOKER_HISTORY_LIMIT)
            .to_a
      end

      def in_memory_booker_appointments(booker)
        Array(@candidates).select do |cand|
          next false unless cand.status.blank? || CONFIRMED_BOOKER_HISTORY_STATUSES.include?(cand.status.to_s)

          cand.patient_contact_id == booker.id || (cand.patient_contact_id.nil? && cand.contact_id == booker.id)
        end
      end

      def booker_own_appointment?(cand, booker, card_words)
        return true if cand.patient_contact_id == booker.id

        card_words.size >= 2 && legacy_appointment_belongs_to_booker?(cand, booker, card_words)
      end

      def legacy_appointment_belongs_to_booker?(cand, booker, card_words)
        return false unless cand.patient_contact_id.nil? && cand.contact_id == booker.id
        return false if appointment_identity_conflicts_with_contact?(cand, booker)

        !legacy_appointment_matches_separate_patient?(cand, booker, card_words)
      end

      def appointment_identity_conflicts_with_contact?(cand, contact)
        cand_dob = appointment_birth_date(cand)
        contact_dob = effective_contact_birth_date(contact)
        return true if cand_dob.present? && contact_dob.present? && cand_dob != contact_dob

        cand_iin = appointment_iin(cand)
        contact_iin = effective_contact_iin(contact)
        cand_iin.present? && contact_iin.present? && cand_iin != contact_iin
      end

      def legacy_appointment_matches_separate_patient?(cand, booker, card_words)
        separate_patient_appointments_for_booker(booker).any? do |sep_apt|
          separate_patient_claims_legacy_appointment?(sep_apt, cand, booker, card_words)
        end
      end

      def separate_patient_appointments_for_booker(booker)
        Array(@candidates).select { |apt| separate_patient_contact?(apt) && apt.contact_id == booker.id }
      end

      def separate_patient_claims_legacy_appointment?(sep_apt, cand, booker, card_words)
        patient = sep_apt.patient_contact
        sep_words = downcased_name_words(patient_contact_name_parts(patient))
        cand_words = downcased_name_words(appointment_client_name_parts(cand))
        return false if sep_words.blank? || (sep_words - cand_words).any?

        matching_separate_dob?(patient, sep_apt, cand, booker) ||
          matching_separate_iin?(patient, sep_apt, cand, booker) ||
          matching_separate_middle?(patient, sep_apt, cand_words, card_words)
      end

      def matching_separate_dob?(patient, sep_apt, cand, booker)
        cand_dob = appointment_birth_date(cand)
        sep_dob = contact_birth_date(patient) || appointment_birth_date(sep_apt) || linked_candidate_birth_date(patient)
        cand_dob.present? && sep_dob.present? && cand_dob == sep_dob && effective_contact_birth_date(booker) != cand_dob
      end

      def matching_separate_iin?(patient, sep_apt, cand, booker)
        cand_iin = appointment_iin(cand)
        sep_iin = contact_iin(patient) || appointment_iin(sep_apt) || linked_candidate_iin(patient)
        cand_iin.present? && sep_iin.present? && cand_iin == sep_iin && effective_contact_iin(booker) != cand_iin
      end

      def matching_separate_middle?(patient, sep_apt, cand_words, card_words)
        sep_middle = contact_middle_name_word(patient) || appointment_middle_name_word(sep_apt)
        sep_middle.present? && (cand_words - card_words).include?(sep_middle)
      end

      def effective_contact_birth_date(contact)
        contact_birth_date(contact) || linked_candidate_birth_date(contact)
      end

      def effective_contact_iin(contact)
        contact_iin(contact) || linked_candidate_iin(contact)
      end

      def linked_contact_appointments(contact)
        return [] if contact.blank? || contact.id.blank?

        (Array(@candidates) + booker_own_appointments(contact))
          .uniq { |apt| apt.id || apt.object_id }
          .select { |apt| apt.patient_contact_id == contact.id }
      end

      def linked_candidate_birth_date(contact)
        linked_contact_appointments(contact).each do |apt|
          dob = appointment_birth_date(apt)
          return dob if dob.present?
        end
        nil
      end

      def linked_candidate_iin(contact)
        linked_contact_appointments(contact).each do |apt|
          iin = appointment_iin(apt)
          return iin if iin.present?
        end
        nil
      end

      def appointment_middle_name_word(apt)
        apt.try(:client_middle_name).to_s.squish.downcase.presence
      end

      def contact_middle_name_word(contact)
        attrs = contact.try(:custom_attributes).to_h
        raw = contact.try(:middle_name).presence || attrs['medelement_middle_name'].presence
        raw.to_s.squish.downcase.presence
      end

      def contact_birth_date(contact)
        attrs = contact.try(:custom_attributes).to_h
        first_normalized_birth_date(CONTACT_BIRTH_DATE_ATTR_KEYS.map { |key| attrs[key] })
      end

      def appointment_birth_date(apt)
        attrs = apt.try(:custom_attributes).to_h
        raw_values = [apt.try(:client_birth_date)] + BIRTH_DATE_ATTR_KEYS.map { |key| attrs[key] }
        first_normalized_birth_date(raw_values)
      end

      def first_normalized_birth_date(values)
        values.each do |value|
          normalized = normalize_birth_date(value)
          return normalized if normalized.present?
        end
        nil
      end

      def normalize_birth_date(value)
        return value.strftime('%Y-%m-%d') if value.is_a?(Date) || value.is_a?(Time)

        parse_birth_date_string(value.to_s.strip)
      end

      def parse_birth_date_string(text)
        return nil if text.blank?

        if (match = Scheduling::BirthDate::ISO_PREFIX.match(text))
          format_valid_date(match[1], match[2], match[3])
        elsif (match = Scheduling::BirthDate::DOTTED_PREFIX.match(text))
          format_valid_date(match[3], match[2], match[1])
        end
      end

      def format_valid_date(year, month, day)
        Date.valid_date?(year.to_i, month.to_i, day.to_i) ? "#{year}-#{month}-#{day}" : nil
      end

      def contact_iin(contact)
        attrs = contact.try(:custom_attributes).to_h
        first_normalized_iin(CONTACT_IIN_ATTR_KEYS.map { |key| attrs[key] } + [contact.try(:identifier)])
      end

      def appointment_iin(apt)
        attrs = apt.try(:custom_attributes).to_h
        first_normalized_iin([apt.try(:client_identifier)] + IIN_ATTR_KEYS.map { |key| attrs[key] })
      end

      def first_normalized_iin(values)
        values.each do |value|
          digits = value.to_s.gsub(/\D/, '')
          return digits if digits.length == 12
        end
        nil
      end

      def separate_patient_booker_overlap?(apt, appointment_words, contact_words)
        return false unless separate_patient_contact?(apt)

        booker_words = booker_name_words(apt)
        return false if booker_words.blank?

        extra_words = appointment_words - contact_words
        (appointment_words - booker_words).empty? || extra_words.intersect?(booker_words)
      end

      def strict_name_superset?(candidate_words, base_words)
        (base_words - candidate_words).empty? && candidate_words.size > base_words.size
      end

      def patient_contact_name_parts(patient)
        return [] if patient.blank?

        attrs = patient.try(:custom_attributes).to_h
        [
          patient.name,
          patient.try(:middle_name),
          patient.try(:last_name),
          attrs['medelement_first_name'],
          attrs['medelement_middle_name'],
          attrs['medelement_last_name']
        ].filter_map { |part| part.to_s.squish.presence }
      end

      def merge_appointment_middle_name(contact_parts, apt)
        middle = apt.try(:client_middle_name).to_s.squish
        return contact_parts if middle.blank?

        contact_words = downcased_name_words(contact_parts)
        return contact_parts if contact_words.include?(middle.downcase)
        return contact_parts if separate_patient_contact?(apt) && booker_name_words(apt).include?(middle.downcase)
        return contact_parts unless appointment_non_middle_words_compatible?(contact_words, apt, middle)

        contact_parts + [middle]
      end

      def appointment_non_middle_words_compatible?(contact_words, apt, middle)
        non_middle_parts = [
          apt.try(:client_first_name),
          apt.try(:client_last_name),
          apt.try(:client_name)
        ].filter_map { |part| part.to_s.squish.presence }
        non_middle_words = downcased_name_words(non_middle_parts) - [middle.downcase]
        (non_middle_words - contact_words).empty?
      end

      def downcased_name_words(parts)
        parts.flat_map { |part| part.split.map(&:downcase) }.uniq
      end

      def appointment_client_name_parts(apt)
        structured = [
          apt.try(:client_first_name),
          apt.try(:client_middle_name),
          apt.try(:client_last_name)
        ].filter_map { |part| part.to_s.squish.presence }
        full = apt.try(:client_name).to_s.squish.presence
        return [full].compact if structured.blank?
        return structured if full.blank?

        structured_words = downcased_name_words(structured)
        full_words = downcased_name_words([full])
        return [full] if (structured_words - full_words).empty? && full_words.size > structured_words.size

        structured
      end

      def combine_patient_name_parts(*parts)
        seen = Set.new
        parts.flat_map { |part| part.to_s.squish.split }.each_with_object([]) do |word, words|
          norm = word.downcase
          next if seen.include?(norm)

          seen << norm
          words << word
        end.join(' ')
      end

      def build_state(candidates)
        now = Time.current.in_time_zone(account_timezone)
        {
          'requested_action' => action_type.to_s,
          'current_local_time' => now.strftime('%Y-%m-%d %H:%M'),
          'proposed_target_appointment_id' => "apt_#{target_appointment.id}",
          'candidate_appointments' => candidates.map { |apt| serialize_appointment(apt, now) },
          'last_outbound_touch' => last_outbound_touch_text,
          'recent_messages' => recent_messages_payload
        }
      end

      def serialize_appointment(apt, now)
        patient = apt.patient_contact || apt.contact
        local_start = apt.starts_at&.in_time_zone(account_timezone)
        hours_until = local_start ? ((local_start - now) / 3600.0).round(1) : nil
        {
          'key' => "apt_#{apt.id}",
          'appointment_id' => apt.id,
          'patient_name' => tokenized_patient_name(apt) || 'Unknown',
          'patient_birth_date' => patient&.custom_attributes.to_h['birth_date'] || patient&.custom_attributes.to_h['date_of_birth'],
          'is_separate_patient' => apt.patient_contact_id.present? && apt.patient_contact_id != apt.contact_id,
          'specialist' => apt.resource&.public_display_name.to_s,
          'service' => apt.service&.name.to_s,
          'local_date' => local_start&.strftime('%Y-%m-%d'),
          'local_time' => local_start&.strftime('%H:%M'),
          'hours_until_visit' => hours_until,
          'status' => apt.status
        }.compact
      end

      def last_outbound_touch_text
        msg = conversation.messages
                          .where(private: false, message_type: %i[outgoing template])
                          .order(id: :desc)
                          .first
        msg&.content.to_s.squish.truncate(500).presence
      end

      def recent_messages_payload
        conversation.messages
                    .where(private: false)
                    .where.not(content: [nil, ''])
                    .order(id: :desc)
                    .limit(10)
                    .reverse
                    .map do |m|
          {
            'role' => m.incoming? ? 'customer' : 'clinic',
            'text' => m.content.to_s.squish.truncate(400)
          }
        end
      end

      def build_criteria(candidates)
        criteria = {}
        candidates.each do |apt|
          local_start = apt.starts_at&.in_time_zone(account_timezone)
          summary = [
            tokenized_patient_name(apt),
            labeled_specialist_name(apt.resource&.public_display_name, prefix: 'doctor'),
            apt.service&.name.to_s.strip.presence,
            local_start&.strftime('%d.%m %H:%M')
          ].compact.join(' — ')
          criteria["apt_#{apt.id}"] = "The customer clearly intends to #{action_type} strictly this appointment: #{summary}."
        end
        criteria[ALL_APPOINTMENTS_CHOICE] = "The customer explicitly asked to #{action_type} ALL of their upcoming appointments at once."
        criteria[AMBIGUOUS_CHOICE] =
          'The customer message is ambiguous (e.g. just "I will not come" / "Cancel") and does not clearly identify which of the multiple appointments or patients is meant.'
        criteria
      end

      def build_instructions
        'Determine which specific upcoming appointment the customer intends to cancel or reschedule based on patient name/role (e.g. mother vs child), doctor/specialty, service, date/time, or the immediately preceding clinic reminder. If there are multiple appointments and the customer has not clearly disambiguated which one they mean, choose ambiguous_need_clarification.'
      end

      def build_clarification_message(candidates)
        items = candidates.map do |apt|
          local_start = apt.starts_at&.in_time_zone(account_timezone)
          target_label = labeled_specialist_name(apt.resource&.public_display_name, prefix: 'врач') || apt.service&.name || 'Прием'
          patient_label = tokenized_patient_name(apt) || 'Пациент'
          "ID #{apt.id}: #{patient_label} — #{target_label} (#{local_start&.strftime('%d.%m в %H:%M')})"
        end.join('; ')
        "AMBIGUOUS_APPOINTMENT_TARGET: Multiple active appointments exist on this contact (#{items}). " \
          "Ask the customer to clarify which specific appointment (patient, doctor, or time) they want to #{action_type} before calling this tool."
      end

      def labeled_specialist_name(raw_name, prefix: 'doctor')
        name = raw_name.to_s.strip
        return nil if name.blank?
        return name if name.match?(/\A(?:врач|доктор|специалист|дәрігер|doctor|dr\.?|specialist)\b/i)

        "#{prefix} #{name}"
      end

      def account_timezone
        account.try(:timezone).presence || 'Asia/Almaty'
      end
    end
  end
end
