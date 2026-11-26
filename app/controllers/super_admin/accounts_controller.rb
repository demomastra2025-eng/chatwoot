# rubocop:disable Metrics/ClassLength
class SuperAdmin::AccountsController < SuperAdmin::ApplicationController
  OWNER_DECISION_AUDIT_ACTION = 'update_service_flags'.freeze
  LIMITS_AUDIT_ACTION = 'update_limits'.freeze
  EXPORT_AUDIT_ACTION = 'export_accounts'.freeze
  # What a malformed value (an array or a string where the form sends a map) is parsed as
  MALFORMED = Object.new.freeze

  # A request that switches a function the screens never offer (a function no plan enables, one that must stay on, a
  # platform-internal one) is refused with nothing saved; see SuperAdmin::FeatureChangeGuard.
  before_action :reject_forbidden_feature_changes, only: %i[create update]
  # A limit chosen as «Своё число» without a number, or with one that is no number, is sent back to the form with nothing saved.
  before_action :reject_invalid_limits, only: %i[create update]

  # Overwrite any of the RESTful controller actions to implement custom behavior
  # For example, you may want to send an email after a foo is updated.
  #
  # def update
  #   super
  #   send_foo_updated_email(requested_resource)
  # end

  # Override this method to specify custom lookup behavior.
  # This will be used to set the resource for the `show`, `edit`, and `update`
  # actions.
  #
  # def find_resource(param)
  #   Foo.find_by!(slug: param)
  # end

  # The result of this lookup will be available as `requested_resource`

  # Override this if you have certain roles that require a subset
  # this will be used to set the records shown on the `index` action.
  #
  # def scoped_resource
  #   if current_user.super_admin?
  #     resource_class
  #   else
  #     resource_class.with_less_stuff
  #   end
  # end

  # Override `resource_params` if you want to transform the submitted
  # data before it's persisted. For example, the following would turn all
  # empty values into nil values. It uses other APIs such as `resource_class`
  # and `dashboard`:
  #
  def resource_params
    permitted_params = fine_tuning_only_request? ? ActionController::Parameters.new.permit : super
    # The organization of the account is changed through SuperAdmin::OrganizationLinks (see #update), never by the
    # generic save: it would leave an unsigned «update» entry in the audit log next to the signed one.
    permitted_params.delete(:organization_id)
    drop_stale_form_sections!(permitted_params)
    # A request without limits (the «Тонкая настройка» switches of the card) must not wipe the limits of the clinic.
    merge_limit_choices!(permitted_params)
    merge_selected_feature_flags!(permitted_params)
    merge_limit_counter_user_exclusions!(permitted_params)
    merge_shadow_training_settings!(permitted_params)
    permitted_params
  end

  # See https://administrate-prototype.herokuapp.com/customizing_controller_actions
  # for more information

  # «Новый аккаунт» is a part of «Новый клиент»: one page for the account, its organization, its plan and its first
  # administrator (SuperAdmin::ClientsController). The old address leads there. `create` below stays for the form of an old
  # tab and for scripts; a form with a problem is drawn by the old template, which points to the new page.
  def new
    redirect_to new_super_admin_client_path
  end

  # A new account gets the base plan (plus the optional `modules` param) right after it is saved. The limits the
  # operator typed into the form win over the plan; the plan only fills the blanks. `start_trial` starts a trial on
  # top of it.
  def create
    tariff = requested_plan_tariff
    modules = requested_plan_modules
    if modules.nil? || tariff == :invalid
      return redirect_to(new_super_admin_client_path, alert: I18n.t('super_admin.accounts.flashes.plan_unknown_module'))
    end

    super do |account|
      yield(account) if block_given?
      apply_plan_to_new_account(account, modules, tariff: tariff)
      start_trial_for_new_account(account) if start_trial_requested?
    end
  end

  # The owner-decision switches of «Служебные» are saved with this update too; a change of one leaves an entry in the
  # audit log of the clinic. The organization and the sections of the edit form that somebody else changed while the form
  # was open are left as they are (see SuperAdmin::AccountFormState and SuperAdmin::OrganizationLinks); the operator is
  # told which.
  def update
    owner_changes = owner_decision_changes
    organization = submitted_organization
    expected = expected_organization
    super
    return unless response.redirect?

    record_owner_decision_audit(owner_changes) if owner_changes.any?
    record_limits_audit
    save_submitted_organization(organization, expected)
    announce_stale_form_sections
  end

  # The select of the «Организация» block of the card: links the account to the organization, moves it to another one
  # or, with «Без организации», unlinks it. The change and its entries in the audit log are SuperAdmin::OrganizationLinks'.
  def link_organization
    organization = submitted_organization
    return redirect_to([namespace, requested_resource], alert: organization_flash(:missing)) if organization.nil? || organization == :missing

    notice = change_organization(requested_resource, organization, expected_organization) || organization_flash(:unchanged)
    redirect_to [namespace, requested_resource], notice: notice
  rescue SuperAdmin::OrganizationLinks::Refused => e
    redirect_to [namespace, requested_resource], alert: organization_stale_flash(e.holder)
  end

  # The «Добавить пользователя» form of the «Пользователи» block: somebody who is on the platform already (picked from the
  # list) or a new person, who gets an invitation by e-mail or a password (SuperAdmin::AccountMember). A form with a problem
  # comes back on the card with everything typed (422). A password is in the response of this request only, once.
  def add_user
    member = account_member
    return render_member_errors(member) unless member.valid?

    save_member(member)
    return render_member_errors(member) unless member.valid?

    member.deliver_invitation
    announce_member(member)
  end

  # Generates demo data where the installation allows it (Seeders::Seeding); the button is hidden elsewhere, and the
  # address refuses too.
  def seed
    return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.demo_disabled')) unless Seeders::Seeding.enabled?

    Internal::SeedAccountJob.perform_later(requested_resource)
    redirect_back(fallback_location: [namespace, requested_resource], notice: I18n.t('super_admin.accounts.flashes.demo_started'))
  end

  def reset_cache
    requested_resource.reset_cache_keys
    redirect_to_account(notice: I18n.t('super_admin.accounts.flashes.cache_reset'))
  end

  # The three counters that count by themselves until somebody resets them (SuperAdmin::CounterResets). The card asks
  # «точно?» before it posts here; the entry of the audit log says what the number was, and so does the message.
  def reset_captain_responses_usage
    reset_counter(:responses, failed: 'response_usage_reset_failed') { requested_resource.reset_response_usage }
  end

  def reset_captain_tokens_usage
    reset_counter(:tokens, failed: 'token_usage_reset_failed') { requested_resource.reset_token_usage }
  end

  def reset_email_usage
    reset_counter(:emails, failed: nil) { requested_resource.reset_email_sent_count }
  end

  # «Заблокировать» of the header of the card. The panel asks for a reason (a choice and a free comment, both optional); the
  # entry of the audit log keeps them and the card says them on its strip (SuperAdmin::AccountBlocking). Not for an
  # account that is being deleted: its deletion is cancelled first.
  def suspend
    return redirect_to_account(alert: I18n.t('super_admin.safety.block.flashes.deleting')) if deletion_scheduled?

    outcome = account_blocking.suspend(reason: params[:reason], note: params[:note])
    redirect_to_account(**block_flash(outcome))
  end

  def activate
    return redirect_to_account(alert: I18n.t('super_admin.safety.block.flashes.deleting')) if deletion_scheduled?

    redirect_to_account(**block_flash(account_blocking.activate))
  end

  # Extends a running (or ended) trial. Putting an account that is not on a trial onto one is an explicit
  # decision: it needs `start=true`, which only the dedicated "start trial" button sends.
  def extend_trial
    audit_action = apply_trial_extension
    return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.not_trial')) unless audit_action

    record_super_admin_audit(audit_action, 'trial_expires_at' => requested_resource.custom_attributes['trial_expires_at'])
    redirect_to_account(notice: I18n.t('super_admin.accounts.flashes.extend_success'))
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Trial update failed for account #{requested_resource.id}: #{e.class.name}")
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.trial_operation_failed'))
  end

  def expire_trial
    unless requested_resource.trial? && requested_resource.trial_snapshot?
      return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.expire_requires_managed'))
    end

    return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.trial_operation_failed')) unless requested_resource.expire_trial!

    record_super_admin_audit('expire_trial', 'trial_expired_at' => requested_resource.custom_attributes['trial_expired_at'])
    redirect_to_account(notice: I18n.t('super_admin.accounts.flashes.expire_success'))
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Trial expiry failed for account #{requested_resource.id}: #{e.class.name}")
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.trial_operation_failed'))
  end

  # Writes base + the chosen modules (`modules[]`; none = the base alone) into the account and audits it.
  def apply_plan
    tariff = requested_plan_tariff
    modules = requested_plan_modules
    return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.plan_unknown_module')) if invalid_plan_selection?(modules, tariff)

    diff = Accounts::ApplyPlan.new(
      account: requested_resource, modules: modules, tariff: tariff, actor: current_super_admin, request: request
    ).call
    redirect_to_account(notice: I18n.t('super_admin.accounts.flashes.plan_applied', plan: plan_label_for_diff(diff)))
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Plan apply failed for account #{requested_resource.id}: #{e.class.name}: #{e.message}")
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.plan_apply_failed'))
  end

  # «Обновить лимиты по тарифу» of the limits block: the numbers of the plan as they are now go into the limits that follow the plan
  # (Accounts::SyncPlanLimits). The limits chosen by hand, the functions and the modules stay; the entry of the audit log lists the
  # numbers written. The block shows what will change before the question is asked; the account is read again under its lock here.
  def sync_limits
    diff = Accounts::SyncPlanLimits.new(account: requested_resource, actor: current_super_admin, request: request).call
    return redirect_to_account(alert: I18n.t('super_admin.limits.sync.flashes.no_plan')) unless diff.plan_assigned
    return redirect_to_account(notice: I18n.t('super_admin.limits.sync.flashes.current')) unless diff.changed?

    redirect_to_account(notice: I18n.t('super_admin.limits.sync.flashes.done', count: diff.limits.size))
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Limits sync failed for account #{requested_resource.id}: #{e.class.name}: #{e.message}")
    redirect_to_account(alert: I18n.t('super_admin.limits.sync.flashes.failed'))
  end

  # What applying the plan would change, as JSON (nothing is written): flags to switch on and off, limit changes
  # and notes. The clinic card asks for the same thing as an HTML fragment (`fragment=1`) and shows it before the
  # operator confirms.
  def plan_preview
    tariff = requested_plan_tariff
    modules = requested_plan_modules
    if invalid_plan_selection?(modules, tariff)
      return render(json: { error: I18n.t('super_admin.accounts.flashes.plan_unknown_module') }, status: :unprocessable_content)
    end

    diff = Accounts::ApplyPlan.new(account: requested_resource, modules: modules, tariff: tariff, actor: current_super_admin).preview
    if params[:fragment].present?
      render partial: 'super_admin/accounts/plan_preview', locals: { diff: diff }, formats: [:html]
    else
      render json: diff
    end
  end

  # The clinic's own channel switches: `overrides[channel]` is default (follow the platform), shown or hidden.
  # Channels that are not sent keep their switch. Leaves one entry in the audit log with what changed.
  def channel_overrides
    requested = submitted_map(:overrides)
    expected = submitted_map(:previous)
    return render_card_error(I18n.t('super_admin.accounts.flashes.channel_overrides_malformed')) if [requested, expected].include?(MALFORMED)

    changes = Accounts::ChannelOverrides.new(
      account: requested_resource, actor: current_super_admin, request: request
    ).apply(requested, expected)
    flash_key = changes.any? ? :channel_overrides_saved : :channel_overrides_unchanged
    redirect_to_account(notice: I18n.t("super_admin.accounts.flashes.#{flash_key}"))
  rescue Accounts::ChannelOverrides::InvalidOverrides
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.channel_overrides_invalid'))
  rescue Accounts::ChannelOverrides::StaleOverrides
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.channel_overrides_stale'))
  end

  def impersonate
    target_user = impersonation_target_user
    if target_user.present?
      grant = SuperAdmin::ImpersonationService.issue_grant!(
        actor: current_super_admin, account: requested_resource, target_user: target_user
      )
      record_super_admin_audit(
        'impersonate',
        'impersonated_user_id' => target_user.id,
        'impersonated_email' => target_user.email,
        'impersonation_session_id' => grant.client_id,
        'impersonation_grant_id' => grant.grant_id
      )
      redirect_to target_user.generate_sso_link_with_impersonation(sso_auth_token: grant.token), allow_other_host: true
    else
      redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.no_users_to_impersonate'))
    end
  end

  # The list as a CSV file: the same accounts the list shows (its search box, its filters and its organization filter),
  # not only the page, and one entry of the audit log with who took it and how many rows it holds.
  def export
    require 'csv'

    exported = 0
    csv_data = CSV.generate(headers: true) do |csv|
      csv << I18n.t('super_admin.accounts.csv.headers')
      export_scope.find_each do |account|
        csv << export_row(account)
        exported += 1
      end
    end

    record_export_audit(exported)
    filename = "onelink-accounts-#{SuperAdmin::DisplayHelper.format_time(Time.current, '%Y%m%d_%H%M%S')}.csv"
    send_data "\uFEFF#{csv_data}", filename: filename, type: 'text/csv; charset=utf-8; header=present', disposition: 'attachment'
  end

  # «Удалить аккаунт» marks the account for deletion: the daily job removes it when the grace period is over, and until
  # then the deletion can be cancelled (SuperAdmin::AccountDeletion). It needs the name of the account typed in.
  def destroy
    account = requested_resource
    unless params[:confirm_name].to_s.strip == account.name.to_s.strip
      return redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.deletion_name_mismatch'))
    end

    deletion = account_deletion(account)
    redirect_to_account(**deletion_flash(deletion, deletion.schedule == :scheduled))
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
    Rails.logger.warn("[SuperAdmin] Deletion of account #{params[:id]} could not be scheduled: #{e.class.name}: #{e.message}")
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.deletion_failed'))
  end

  def cancel_deletion
    outcome = account_deletion(requested_resource).cancel
    if outcome == :cancelled
      redirect_to_account(notice: I18n.t('super_admin.accounts.flashes.deletion_cancelled'))
    else
      redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.deletion_not_scheduled'))
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
    Rails.logger.warn("[SuperAdmin] Deletion of account #{params[:id]} could not be cancelled: #{e.class.name}: #{e.message}")
    redirect_to_account(alert: I18n.t('super_admin.accounts.flashes.deletion_failed'))
  end

  private

  def account_blocking
    SuperAdmin::AccountBlocking.new(account: requested_resource, actor: current_super_admin, request: request)
  end

  def deletion_scheduled?
    account_deletion(requested_resource).scheduled?
  end

  # { notice: } for what was done, { alert: } for an account that was already where it was asked to be
  def block_flash(outcome)
    key = "super_admin.safety.block.flashes.#{outcome}"
    text = I18n.t(key, name: requested_resource.name)
    %i[suspended activated].include?(outcome) ? { notice: text } : { alert: text }
  end

  # Sets one counter to zero (the block does it and answers whether it worked) and says what the number was
  def reset_counter(kind, failed:)
    before = SuperAdmin::CounterResets.new(requested_resource).current(kind)
    worked = yield
    return redirect_to_account(alert: I18n.t("super_admin.accounts.flashes.#{failed}")) if failed && !worked

    record_super_admin_audit(SuperAdmin::CounterResets.action_for(kind), 'before' => before, 'after' => 0)
    redirect_to_account(notice: I18n.t("super_admin.safety.counters.#{kind}.done", before: SuperAdmin::DisplayHelper.format_number(before)))
  end

  # The person of the form, checked against this account (nothing is written)
  def account_member
    input = SuperAdmin::AccountMember::Input.from_params(
      params[:member], mode: 'pick', role: 'agent', access: SuperAdmin::MailState.configured? ? 'invitation' : 'password'
    )
    SuperAdmin::AccountMember.new(input, actor: current_super_admin, request: request).prepare(account: requested_resource)
  end

  # The user (when new) and the membership in one transaction, with an entry in the audit log of the account. A problem
  # the checks could not foresee (the same e-mail taken a moment ago) is shown on the form like the others.
  def save_member(member)
    Audited.audit_class.as_user(current_super_admin) do
      ApplicationRecord.transaction do
        member.add_to(requested_resource)
        record_super_admin_audit('add_user', member.audit_changes)
      end
    end
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] User was not added to account #{requested_resource.id}: #{e.class.name}: #{e.message}")
    member.refuse(:base, I18n.t('super_admin.onboarding.member.errors.failed')) unless member.explain_failure(e)
  end

  def render_member_errors(member)
    @add_user = member
    response.headers['Cache-Control'] = 'no-store'
    render :show, locals: { page: Administrate::Page::Show.new(dashboard, requested_resource) }, status: :unprocessable_content
  end

  # «Иван добавлен в аккаунт: оператор.» A password the super admin set is shown on the card itself, once (this response is
  # not a redirect, so nothing keeps it); every other way goes back to the card.
  def announce_member(member)
    text = member_notice(member)
    # Not `redirect_back`: a form that was sent again from the page of an earlier mistake comes from the address of `add_user`
    return redirect_to([namespace, requested_resource], notice: text) if member.one_time_password.blank?

    @added_member = member
    response.headers['Cache-Control'] = 'no-store'
    flash.now[:notice] = text
    render :show, locals: { page: Administrate::Page::Show.new(dashboard, requested_resource) }
  end

  def member_notice(member)
    key = case member.access
          when :existing, :password then member.access
          else member.delivery == :queued ? :invited : :invite_failed
          end
    I18n.t("super_admin.onboarding.member.added.#{key}", name: member.user.name, email: member.user.email,
                                                         role: I18n.t("super_admin.account_users.roles.#{member.membership.role}").downcase)
  end

  # The accounts of the list the export button was pressed on
  def export_scope
    filter_resources(scoped_resource, search_term: params[:search].to_s.strip).includes(:users, :inboxes, :organization)
  end

  # One account as a row of the file (the order of the columns is super_admin.accounts.csv.headers). Times are Astana time
  # (UTC+5).
  def export_row(account)
    plan_state = SuperAdmin::AccountPlanState.new(account)
    [
      account.id,
      csv_safe(account.name),
      csv_safe(account.organization&.name.presence || I18n.t('super_admin.accounts.csv.no_organization')),
      plan_state.label,
      export_trial_status(plan_state),
      SuperAdmin::DisplayHelper.format_time(plan_state.trial_expires_at) || '-',
      account.users.size,
      account.inboxes.size,
      export_used_mb(account),
      export_limit_gb(account),
      plan_state.status_label,
      SuperAdmin::DisplayHelper.format_time(account.created_at)
    ]
  end

  def export_trial_status(plan_state)
    case plan_state.trial_state
    when :none then I18n.t('super_admin.accounts.csv.no_trial')
    when :active then I18n.t('super_admin.accounts.csv.active')
    else I18n.t('super_admin.accounts.csv.expired')
    end
  end

  def export_limit_gb(account)
    storage_bytes = account.limits&.[]('storage_bytes')
    return I18n.t('super_admin.accounts.csv.unlimited') if storage_bytes.blank? || Accounts::Plans.unlimited_value?('storage_bytes', storage_bytes)

    (storage_bytes.to_f / 1.gigabyte).round(1)
  end

  # The breakdown is cached and refreshed hourly for every account, so the export does not have to scan the disk and run
  # a dozen queries per account inside one web request.
  def export_used_mb(account)
    measured_bytes = account.storage_breakdown[:total]
    measured_bytes.nil? ? nil : (measured_bytes.to_f / 1.megabyte).round(2)
  end

  # Who took the file and what it holds: the number of rows and what narrowed the list (never the content of the rows)
  def record_export_audit(rows)
    SuperAdmin::PlatformAudit.record(
      auditable: current_super_admin, action: EXPORT_AUDIT_ACTION, actor: current_super_admin, request: request,
      changes: { 'rows' => rows, 'search' => params[:search].to_s.strip.truncate(200).presence, 'organization_id' => organization_filter }.compact
    )
  end

  # The «Тонкая настройка» form of the clinic card posts only the switches (`enabled_features`) and no `account` group.
  # Re-sending the name the page was drawn with would undo a rename made in another tab or by another administrator.
  def fine_tuning_only_request?
    action_name == 'update' && !params.key?(:account) && params[:enabled_features].present?
  end

  # What the organization select asked for (account[organization_id] of the edit form, organization_id of the card):
  # nil when the request does not carry it (the account keeps its organization), :none for «Без организации», :missing
  # for an organization that does not exist, or the Organization.
  def submitted_organization
    container = action_name == 'update' ? params[:account] : params
    return unless container.respond_to?(:key?) && container.key?(:organization_id)

    value = container[:organization_id]
    return :missing unless value.is_a?(String)
    return :none if value.strip.empty?

    Organization.find_by(id: value.strip) || :missing
  end

  # What the edit form drew the select with (`expected_organization_id`): ANY_HOLDER when the request does not say (it may
  # move the account from wherever it is), nil for an account that had none, the Organization, or :missing for one that
  # does not exist any more (or a value that is not a number).
  def expected_organization
    return SuperAdmin::OrganizationLinks::ANY_HOLDER unless params.key?(:expected_organization_id)

    value = params[:expected_organization_id]
    return :missing unless value.is_a?(String)
    return nil if value.strip.empty?

    Organization.find_by(id: value.strip) || :missing
  end

  # The edit form saves the organization after the account itself, and only when the account was saved. A select the
  # operator left as it was drawn changes nothing (it must not undo a move made elsewhere meanwhile); a changed one is
  # refused when the account is not where the form saw it.
  def save_submitted_organization(organization, expected)
    return if organization.nil?
    return if untouched_organization?(organization, expected)

    if organization == :missing
      flash[:alert] = organization_flash(:missing)
    elsif (message = change_organization(requested_resource, organization, expected))
      flash[:notice] = [flash[:notice], message].compact_blank.join(' ')
    end
  rescue SuperAdmin::OrganizationLinks::Refused => e
    flash[:alert] = [flash[:alert], organization_stale_flash(e.holder)].compact_blank.join(' ')
  end

  # The select was sent as it was drawn: «Без организации» for an account that had none, or the organization it had
  def untouched_organization?(organization, expected)
    return false if expected.equal?(SuperAdmin::OrganizationLinks::ANY_HOLDER) || expected == :missing

    organization == :none ? expected.nil? : organization == expected
  end

  # Moves the account to the organization (:none unlinks it) through SuperAdmin::OrganizationLinks, which writes only the
  # foreign key and leaves the entries of the audit log on both sides with the super admin as the actor. The page this
  # request came from may be out of date, so the organization the account leaves is the one the links found under the
  # lock of the account row. `expected` is the organization the page was drawn with: when the account is held by another
  # one now, the links raise Refused and nothing changes. Returns what to tell the operator, nil when the account was where
  # it was asked to be.
  def change_organization(account, target, expected = SuperAdmin::OrganizationLinks::ANY_HOLDER)
    raise SuperAdmin::OrganizationLinks::Refused, account.organization if expected == :missing

    links = SuperAdmin::OrganizationLinks.new(actor: current_super_admin, request: request)
    return unlink_organization(links, account, expected) if target == :none

    result = links.link(account: account, organization: target, expected_holder: expected)
    return unless result.changed?

    organization_flash(result.previous ? :moved : :linked, organization: target.name)
  end

  # An account that somebody else has already unlinked is where the operator wanted it; one moved to another organization
  # is not what the page showed
  def unlink_organization(links, account, expected)
    result = links.unlink(account: account, expected_holder: expected)
    result.changed? ? organization_flash(:unlinked, organization: result.previous.name) : nil
  rescue SuperAdmin::OrganizationLinks::Refused => e
    raise if e.holder
  end

  def organization_flash(key, **)
    I18n.t("super_admin.accounts.flashes.organization_#{key}", **)
  end

  # The account is held by someone else than the page said; `holder` is the organization that holds it now
  def organization_stale_flash(holder)
    organization_flash(:stale, holder: holder ? "«#{holder.name}»" : organization_flash(:stale_none))
  end

  # Internal controls are accepted only here; the client account API never permits this column.
  def merge_shadow_training_settings!(permitted_params)
    raw = params[:account]&.[](:shadow_training_settings)
    return if raw.nil? || stale_form_sections.include?('shadow_training')

    unless raw.respond_to?(:permit)
      permitted_params[:shadow_training_settings] = raw
      return
    end

    settings = normalized_shadow_training_settings(raw)
    previous = limit_account.shadow_training_settings.to_h
    settings['ramp_up_started_at'] = Time.current.iso8601 if settings['mode'] == 'ramp_up' && previous['mode'] != 'ramp_up'
    permitted_params[:shadow_training_settings] = previous.merge(settings)
  end

  def normalized_shadow_training_settings(raw)
    settings = raw.permit(:mode, :percentage, :ramp_up_days, :auto_transition, :ramp_up_daily_cap, :monthly_budget_usd).to_h
    %w[percentage ramp_up_days ramp_up_daily_cap].each do |key|
      settings[key] = settings[key].to_i if settings[key].is_a?(String) && settings[key].match?(/\A\d+\z/)
    end
    settings['monthly_budget_usd'] = settings['monthly_budget_usd'].to_f if settings['monthly_budget_usd'].is_a?(String) &&
                                                                            settings['monthly_budget_usd'].match?(/\A\d+(?:\.\d+)?\z/)
    settings['auto_transition'] = ActiveModel::Type::Boolean.new.cast(settings['auto_transition']) if settings.key?('auto_transition')
    settings
  end

  # The sections of the edit form that changed while it was open are not saved.
  def stale_form_sections
    @stale_form_sections ||=
      action_name == 'update' ? SuperAdmin::AccountFormState.stale_sections(requested_resource, params[:form_state]) : []
  end

  def drop_stale_form_sections!(permitted_params)
    permitted_params.delete(:name) if stale_form_sections.include?('main')
    permitted_params.delete(:locale) if stale_form_sections.include?('main')
    # The clinic context (Account#captain_clinic_context): the prompts-v2 rake may have written a newer text meanwhile
    permitted_params.delete(:captain_clinic_context) if stale_form_sections.include?('ai')
    return unless stale_form_sections.include?('limits')

    %i[limits limit_choices limit_values limit_counter_excluded_user_ids_raw].each { |name| permitted_params.delete(name) }
  end

  # Says which sections were not saved. Only those the request carried fields for: the form of the limits on the card posts the tokens of
  # all three sections but the fields of its own one, and must not claim that the name or the functions were lost.
  def announce_stale_form_sections
    carried = stale_form_sections.select { |section| carries_form_section?(section) }
    return if carried.empty?

    sections = carried.map { |section| I18n.t("super_admin.accounts.form_sections.#{section}") }
    message = I18n.t('super_admin.accounts.flashes.form_stale', sections: sections.join(', '))
    flash[:alert] = [flash[:alert], message].compact_blank.join(' ')
  end

  def carries_form_section?(section)
    fields = params[:account]
    fields = {} unless fields.respond_to?(:key?)
    ordinary = { 'main' => %i[name locale], 'ai' => [:captain_clinic_context], 'shadow_training' => [:shadow_training_settings] }
    return ordinary[section].any? { |name| fields.key?(name) } if ordinary.key?(section)
    return limit_form.submitted? || fields.key?(:limit_counter_excluded_user_ids_raw) if section == 'limits'

    params[:enabled_features].respond_to?(:to_unsafe_h)
  end

  # The list can be narrowed to the accounts of one organization (`organization_id`, or `none` for the accounts that have
  # no organization); anything else asks for the whole list
  def organization_filter
    value = params[:organization_id]
    return unless value.is_a?(String)

    value = value.strip
    value if value == 'none' || value.match?(/\A\d{1,18}\z/)
  end

  def list_scope_params
    { organization_id: organization_filter }.compact
  end

  def filter_resources(resources, search_term:)
    filter = organization_filter
    resources = resources.where(organization_id: filter == 'none' ? nil : filter) if filter
    super(resources, search_term: search_term)
  end

  # The organization of every account of the page is read with one query
  def apply_collection_includes(relation)
    super.preload(:organization)
  end

  def apply_trial_extension
    if requested_resource.trial? && requested_resource.trial_snapshot?
      requested_resource.extend_trial!(Accounts::Plans.trial_days)
      'extend_trial'
    elsif params[:start].present?
      # A trial a super admin chose for a clinic that has a plan only lends it modules: its end leaves the limits alone
      requested_resource.activate_trial!(Accounts::Plans.trial_days, keep_limits: true)
      'start_trial'
    end
  end

  # The `modules` param as a list of known module keys; nil when it is malformed or names an unknown module.
  def invalid_plan_selection?(modules, tariff)
    modules.nil? || tariff == :invalid
  end

  def plan_label_for_diff(diff)
    diff.tariff ? Accounts::Plans.plan_label(diff.modules, tariff: diff.tariff) : Accounts::Plans.plan_label(diff.modules)
  end

  def requested_plan_tariff
    raw = params[:tariff]
    return nil if raw.blank?
    return :invalid unless raw.is_a?(String)

    Accounts::Plans.known_tariff(raw)
  rescue ArgumentError
    :invalid
  end

  def requested_plan_modules
    raw = params[:modules]
    return [] if raw.blank?
    return nil unless raw.is_a?(Array) || raw.is_a?(String)

    Accounts::Plans.normalize_modules(raw)
  rescue ArgumentError
    nil
  end

  # nil when the param is absent, a Hash, or MALFORMED for anything that is not a map
  def submitted_map(name)
    raw = params[name]
    return if raw.nil?

    raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : MALFORMED
  end

  # The clinic card again, with the message on top and the status 422 (nothing was saved)
  def render_card_error(message)
    flash.now[:alert] = message
    render :show, locals: { page: Administrate::Page::Show.new(dashboard, requested_resource) }, status: :unprocessable_content
  end

  # Runs before create and update: refuses a switch the clinic may not have changed (SuperAdmin::FeatureChangeGuard).
  # What the request changes is kept for the audit entry.
  def reject_forbidden_feature_changes
    guard = SuperAdmin::FeatureChangeGuard.new(action_name == 'create' ? Account.new : requested_resource, allow_owner_decisions: true)
    states = submitted_feature_states
    @feature_changes = guard.changes(states)
    message = guard.message(states)
    render_feature_rejection(message) if message
  end

  def render_feature_rejection(message)
    return render_card_error(message) if fine_tuning_only_request?

    flash.now[:alert] = message
    if action_name == 'create'
      render :new, locals: { page: Administrate::Page::Form.new(dashboard, new_resource) }, status: :unprocessable_content
    else
      render :edit, locals: { page: Administrate::Page::Form.new(dashboard, requested_resource) }, status: :unprocessable_content
    end
  end

  # { 'communication_threads' => { 'from' => false, 'to' => true } } for the owner-decision switches this request moves
  def owner_decision_changes
    @feature_changes.to_h.slice(*SuperAdmin::FineTuning::OWNER_DECISION_FLAGS).transform_values do |wanted|
      { 'from' => !wanted, 'to' => wanted }
    end
  end

  def record_owner_decision_audit(changes)
    record_super_admin_audit(OWNER_DECISION_AUDIT_ACTION, 'features' => changes)
  end

  # An account that cannot take the plan stays created; the operator is told and can apply it from the card.
  def apply_plan_to_new_account(account, modules, tariff: nil)
    Accounts::ApplyPlan.new(account: account, modules: modules, tariff: tariff, actor: current_super_admin, request: request).call
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Plan apply on create failed for account #{account.id}: #{e.class.name}: #{e.message}")
    flash[:alert] = I18n.t('super_admin.accounts.flashes.plan_apply_failed')
  end

  # A new account speaks Russian (the column default is English): the forms offer no language to pick, so the account is
  # created with the language of the platform unless the request names one (an old form, a script).
  def new_resource(*args)
    resource = super
    submitted = args.first
    named = submitted.respond_to?(:key?) && submitted.key?(:locale)
    resource.locale = I18n.default_locale.to_s if action_name == 'new' || (action_name == 'create' && !named)
    resource
  end

  def start_trial_requested?
    ActiveModel::Type::Boolean.new.cast(params[:start_trial]) ? true : false
  end

  # The trial starts after the plan, so its snapshot holds the plan and the trial modules switch off when it ends.
  # An account that cannot take the trial stays created; the operator is told and can start it from the card.
  def start_trial_for_new_account(account)
    account.activate_trial!(Accounts::Plans.trial_days, keep_limits: true)
    SuperAdmin::AccountAudit.record(
      account: account, actor: current_super_admin, action: 'start_trial',
      changes: { 'trial_expires_at' => account.custom_attributes['trial_expires_at'] }, request: request
    )
  rescue StandardError => e
    Rails.logger.warn("[SuperAdmin] Trial on create failed for account #{account.id}: #{e.class.name}: #{e.message}")
    flash[:alert] = I18n.t('super_admin.accounts.flashes.trial_operation_failed')
  end

  # The notices of the account pages are worded for our own pages («Аккаунт создан»), not for the generic «Account»
  def translate_with_resource(key)
    I18n.t("super_admin.accounts.controller.#{key}", default: super)
  end

  # The limits of the form (SuperAdmin::LimitForm): each is «как в тарифе», «без ограничений» or a number of its own. They become the
  # numbers of Account#limits and the lists of the limits chosen by hand and of the numbers of the plan (Accounts::LimitSettings) in one
  # save; the words of the change are kept for the audit log. The form sends every row, the ones nobody touched too: those change
  # nothing (a zero a trial put on a limit, a number a partner wrote, a number the plan changed since stay as they are), and a request
  # that changes no limit writes none.
  def limit_form
    @limit_form ||= SuperAdmin::LimitForm.from_params(params[:account])
  end

  def merge_limit_choices!(permitted_params)
    %i[limits limit_choices limit_values].each { |name| permitted_params.delete(name) }
    return unless limit_form.submitted? && limit_form.valid? && stale_form_sections.exclude?('limits')

    @limit_result = Accounts::LimitSettings.new(limit_account).apply(limit_form.choices)
    return if @limit_result.changes.empty?

    @limit_attributes = @limit_result.custom_attributes(limit_account.custom_attributes)
    permitted_params[:limits] = @limit_result.limits
    permitted_params[:custom_attributes] = @limit_attributes
  end

  # The account the limits of the request are read against: the one that is saved, or a blank one for a new account
  def limit_account
    @limit_account ||= action_name == 'update' ? requested_resource : Account.new
  end

  # One entry of the audit log with what changed in each limit, in words (from → to)
  def record_limits_audit
    return if @limit_result.nil? || @limit_result.changes.empty?

    words = SuperAdmin::LimitWords.audit_changes(@limit_result.changes)
    return if words.empty?

    record_super_admin_audit(LIMITS_AUDIT_ACTION, 'limits' => words)
    flash[:notice] = [flash[:notice], I18n.t('super_admin.limits.saved', count: words.size)].compact_blank.join(' ')
  end

  # Runs before create and update: a problem with the limits sends the form (the page it came from) back, nothing is saved
  def reject_invalid_limits
    return if limit_form.valid? || stale_form_sections.include?('limits')

    return render_card_error(limit_form.message) if params[:return_to] == 'card'

    flash.now[:alert] = limit_form.message
    if action_name == 'create'
      render :new, locals: { page: Administrate::Page::Form.new(dashboard, new_resource) }, status: :unprocessable_content
    else
      render :edit, locals: { page: Administrate::Page::Form.new(dashboard, requested_resource) }, status: :unprocessable_content
    end
  end

  def merge_limit_counter_user_exclusions!(permitted_params)
    return unless params[:account]&.key?(:limit_counter_excluded_user_ids_raw)
    return if stale_form_sections.include?('limits')

    normalized_ids = normalize_limit_counter_excluded_user_ids(
      params[:account][:limit_counter_excluded_user_ids_raw]
    )
    updated_custom_attributes =
      (limit_counter_exclusion_custom_attributes(permitted_params) || {}).deep_dup

    if normalized_ids.present?
      updated_custom_attributes[
        Enterprise::Account::LIMIT_COUNTER_EXCLUDED_USER_IDS_KEY
      ] = normalized_ids
    else
      updated_custom_attributes.delete(
        Enterprise::Account::LIMIT_COUNTER_EXCLUDED_USER_IDS_KEY
      )
    end

    permitted_params.delete(:limit_counter_excluded_user_ids_raw)
    permitted_params[:custom_attributes] = updated_custom_attributes
  end

  def merge_selected_feature_flags!(permitted_params)
    submitted_features = submitted_feature_states
    return if submitted_features.empty?

    enabled_features = submitted_features.filter_map do |feature_name, enabled|
      feature_name.to_sym if enabled
    end
    permitted_params[:selected_feature_flags] = preserved_feature_flags(submitted_features.keys) + enabled_features
  end

  def submitted_feature_states
    raw_features = params[:enabled_features]
    return {} unless raw_features.respond_to?(:to_unsafe_h)
    return {} if stale_form_sections.include?('features')

    boolean_type = ActiveModel::Type::Boolean.new
    raw_features.to_unsafe_h.each_with_object({}) do |(feature_name, enabled), features|
      feature_name = feature_name.to_s
      next unless feature_name.start_with?('feature_')

      normalized_name = feature_name.delete_prefix('feature_')
      next unless Featurable::FEATURE_NAMES.include?(normalized_name)

      features[normalized_name] = boolean_type.cast(enabled)
    end
  end

  def preserved_feature_flags(submitted_names)
    return [] unless action_name == 'update'

    requested_resource.selected_feature_flags.map(&:to_s).reject do |feature_name|
      submitted_names.include?(feature_name)
    end
  end

  # The attributes the list of excluded users goes into: the ones the limits of this request already changed, else those of the
  # account. (Read from @limit_attributes, not from the params: reading a hash out of them turns it into unpermitted parameters.)
  def limit_counter_exclusion_custom_attributes(permitted_params)
    return @limit_attributes if @limit_attributes
    return requested_resource.custom_attributes if action_name == 'update'

    permitted_params[:custom_attributes]
  end

  def normalize_limit_counter_excluded_user_ids(value)
    raw_values = value.is_a?(String) ? value.split(/[,\s]+/) : value

    Array(raw_values)
      .filter_map do |candidate|
        Integer(candidate.to_s.strip, 10)
      rescue ArgumentError, TypeError
        nil
      end
      .select(&:positive?)
      .uniq
      .sort
  end

  CSV_FORMULA_PREFIXES = ['=', '+', '-', '@', "\t", "\r"].freeze

  # Account names are chosen by customers. A cell that starts with one of these characters would be run as a
  # formula when the export is opened in a spreadsheet, so it is stored as plain text.
  def csv_safe(value)
    text = value.to_s
    text.start_with?(*CSV_FORMULA_PREFIXES) ? "'#{text}" : value
  end

  # The account page impersonates its first administrator; the user page names the member explicitly. A user who
  # is not a member of this account is never picked, so the grant stays scoped to one account membership.
  def impersonation_target_user
    return requested_resource.users.find_by(id: params[:user_id]) if params[:user_id].present?

    requested_resource.administrators.first || requested_resource.users.first
  end

  # { notice: } when the deletion was just scheduled, { alert: } when it was scheduled before; both say the date
  def deletion_flash(deletion, scheduled)
    date = SuperAdmin::DisplayHelper.format_time(deletion.deletion_at)
    return { notice: I18n.t('super_admin.accounts.flashes.deletion_scheduled', date: date) } if scheduled

    { alert: I18n.t('super_admin.accounts.flashes.deletion_already_scheduled', date: date) }
  end

  def account_deletion(account)
    SuperAdmin::AccountDeletion.new(account: account, actor: current_super_admin, request: request)
  end

  # Operator actions that change an account or reach into it leave an explicit entry in the audit log.
  def record_super_admin_audit(action, changes = {})
    SuperAdmin::AccountAudit.record(account: requested_resource, actor: current_super_admin, action: action, changes: changes, request: request)
  end

  def redirect_to_account(notice: nil, alert: nil)
    options = { fallback_location: [namespace, requested_resource] }
    options[:notice] = notice if notice.present?
    options[:alert] = alert if alert.present?

    redirect_back(**options)
  end
end

SuperAdmin::AccountsController.prepend_mod_with('SuperAdmin::AccountsController')

# rubocop:enable Metrics/ClassLength
