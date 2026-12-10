Rails.application.routes.draw do
  get '/manifest.json', to: 'manifest#show', defaults: { format: :json }
  # AUTH STARTS
  mount_devise_token_auth_for 'User', at: 'auth', controllers: {
    confirmations: 'devise_overrides/confirmations',
    passwords: 'devise_overrides/passwords',
    sessions: 'devise_overrides/sessions',
    token_validations: 'devise_overrides/token_validations',
    omniauth_callbacks: 'devise_overrides/omniauth_callbacks'
  }, via: [:get, :post]

  ## renders the frontend paths only if its not an api only server
  if ActiveModel::Type::Boolean.new.cast(ENV.fetch('CW_API_ONLY_SERVER', false))
    root to: 'api#index'
  else
    root to: 'dashboard#index'

    get '/app', to: 'dashboard#index'
    get '/app/*params', to: 'dashboard#index'
    get '/app/accounts/:account_id/settings/inboxes/new/twitter', to: 'dashboard#index', as: 'app_new_twitter_inbox'
    get '/app/accounts/:account_id/settings/inboxes/new/microsoft', to: 'dashboard#index', as: 'app_new_microsoft_inbox'
    get '/app/accounts/:account_id/settings/inboxes/new/instagram', to: 'dashboard#index', as: 'app_new_instagram_inbox'
    get '/app/accounts/:account_id/settings/inboxes/new/tiktok', to: 'dashboard#index', as: 'app_new_tiktok_inbox'
    get '/app/accounts/:account_id/settings/inboxes/new/:inbox_id/agents', to: 'dashboard#index', as: 'app_twitter_inbox_agents'
    get '/app/accounts/:account_id/settings/inboxes/new/:inbox_id/agents', to: 'dashboard#index', as: 'app_email_inbox_agents'
    get '/app/accounts/:account_id/settings/inboxes/new/:inbox_id/agents', to: 'dashboard#index', as: 'app_instagram_inbox_agents'
    get '/app/accounts/:account_id/settings/inboxes/new/:inbox_id/agents', to: 'dashboard#index', as: 'app_tiktok_inbox_agents'
    get '/app/accounts/:account_id/settings/inboxes/:inbox_id', to: 'dashboard#index', as: 'app_instagram_inbox_settings'
    get '/app/accounts/:account_id/settings/inboxes/:inbox_id', to: 'dashboard#index', as: 'app_tiktok_inbox_settings'
    get '/app/accounts/:account_id/settings/inboxes/:inbox_id', to: 'dashboard#index', as: 'app_email_inbox_settings'

    resource :widget, only: [:show]
    namespace :survey do
      resources :responses, only: [:show]
    end
    resource :slack_uploads, only: [:show]
  end

  get '/legal/:locale/terms', to: 'legal#terms', as: :legal_terms
  get '/legal/:locale/privacy', to: 'legal#privacy', as: :legal_privacy
  get '/public/confirmation_requests/:token/:decision', to: 'public/confirmation_requests#show', as: :public_confirmation_request
  get '/captain/mcp_oauth/callback', to: 'captain/mcp_oauth#callback', as: :captain_mcp_oauth_callback

  get '/health', to: 'health#show'
  get '/api', to: 'api#index'
  namespace :api, defaults: { format: 'json' } do
    namespace :v1 do
      post 'lead_forms/:lead_form_token/submissions', to: 'lead_forms/submissions#create'
      # ----------------------------------
      # start of account scoped api routes
      get 'accounts/:account_id/context_fields', to: 'accounts/context_fields#index'
      resources :accounts, only: [:create, :show, :update] do
        member do
          post :update_active_at
          get :cache_keys
          delete :logo
        end

        scope module: :accounts do
          match :mcp, to: 'mcp#handle', via: [:get, :post]
          resource :mcp_settings, only: [:show, :update], controller: 'mcp_settings'
          post 'bulk_actions/selection', to: 'bulk_actions#selection'

          namespace :actions do
            resource :contact_merge, only: [:create]
          end
          resource :bulk_actions, only: [:create]
          resources :bulk_action_runs, only: [:show, :index]
          resources :agents, only: [:index, :create, :update, :destroy] do
            post :bulk_create, on: :collection
          end
          namespace :captain do
            resource :channel_matrix, only: [:show, :update], controller: 'channel_matrix'
            resource :playground, only: [:create], controller: 'playground'
            resource :settings, only: [:show, :update]
            resources :fish_voices, only: [:index, :show, :create, :destroy]
            resource :observability, only: [:show], controller: 'observability' do
              get :metrics
              get :release_check
              get :export
              resources :annotations, only: [:index, :create, :destroy], controller: 'observability_annotations'
            end
            resource :preferences, only: [:show, :update]
            resource :ai_agent_profile, only: [:update], controller: 'ai_agent_profiles' do
              patch :avatar
              delete :avatar
              post :toggle
            end
            resource :rollout, only: [:show], controller: 'rollouts' do
              get :workspace_summary
              post :advance
              post :resolve
              post :pause
              post :feedback
            end
            resources :assistants do
              member do
                patch :avatar
                delete :avatar
                post :playground
                get :prompt_preview
                post :voice_preview
              end
              collection do
                get :tools
                get :context_fields
              end
              resources :scenarios
            end
            resources :assistant_responses
            resources :skills do
              collection do
                post :import
              end
            end
            resources :bulk_actions, only: [:create]
            resources :copilot_threads, only: [:index, :create] do
              resources :copilot_messages, only: [:index, :create]
            end
            resources :custom_tools do
              collection do
                post :test
              end
            end
            resources :mcp_servers do
              collection do
                post :test
              end
              member do
                get :surface
                post :read_resource
                post :fetch_resource_template
                post :fetch_prompt
                post :task_get
                post :task_result
                post :task_cancel
                post :oauth_start
                delete :oauth_disconnect
              end
            end
            resources :documents, only: [:index, :show, :create, :update, :destroy] do
              collection do
                post :preview
              end
              member do
                get :source_text
                post :resync
                post :refresh_changed_only
                post :retry_failed
              end
            end
            resource :tasks, only: [], controller: 'tasks' do
              post :rewrite
              post :summarize
              post :reply_suggestion
              get :reply_suggestion_status
              post :cancel_reply_suggestion
              post :label_suggestion
              post :follow_up
              post :feedback
              post :approve_action
              post :reject_action
            end
          end
          resources :contact_inboxes, only: [] do
            collection do
              post :filter
            end
          end
          resources :assignable_agents, only: [:index]
          resource :audit_logs, only: [:show]
          resource :storage, only: [:show], controller: 'storage' do
            get :heavy_files
            post :refresh
            post :preview_cleanup
            post :move_to_trash
            get :trash
            post :restore_trash
            delete :empty_trash
          end
          resource :whatsapp_usage, only: [:show], controller: 'whatsapp_usage'
          resources :callbacks, only: [] do
            collection do
              post :register_facebook_page
              get :register_facebook_page
              post :facebook_pages
              post :reauthorize_page
            end
          end
          resources :canned_responses, only: [:index, :create, :update, :destroy]
          resources :touches, only: [:index, :show, :create, :update, :destroy] do
            post :approve, on: :member
            post :cancel, on: :member
          end
          resources :automation_rules, only: [:index, :create, :show, :update, :destroy] do
            post :clone
            post :adopt_calendar_notification, on: :member
            get :contact_options, on: :collection
          end
          resources :macros, only: [:index, :create, :show, :update, :destroy] do
            post :execute, on: :member
          end
          resources :sla_policies, only: [:index, :create, :show, :update, :destroy]
          resources :custom_roles, only: [:index, :create, :show, :update, :destroy]
          resources :agent_capacity_policies, only: [:index, :create, :show, :update, :destroy] do
            scope module: :agent_capacity_policies do
              resources :users, only: [:index, :create, :destroy]
              resources :inbox_limits, only: [:create, :update, :destroy]
            end
          end
          resources :campaigns, only: [:index, :create, :show, :update, :destroy] do
            post :preview, on: :collection
            get :analytics, on: :member
            post :retry_failed, on: :member
            post :cancel, on: :member
            post :restart, on: :member
            post :resume, on: :member
          end
          resources :campaign_audience_imports, only: [:create, :show]
          resources :dashboard_apps, only: [:index, :show, :create, :update, :destroy]

          namespace :scheduling do
            resource :template_master, only: [], controller: 'template_master' do
              post :generate
              post :validate
            end
            resource :appointment_field_fill, only: [:show], controller: 'appointment_field_fill'
            resources :medelement_patients, only: [:create] do
              post :search, on: :collection
            end
            resource :calendar, only: [:show], controller: 'calendar'
            resource :availability, only: [:show], controller: 'availability'
            resources :resources, only: [:index, :show, :create, :update, :destroy] do
              resource :work_rules, only: [:show, :update], controller: 'resource_work_rules'
              resource :break_rules, only: [:show, :update], controller: 'resource_break_rules'
              resources :service_stats, only: [:index, :update], controller: 'resource_service_stats'
            end
            resources :contacts, only: [:index, :create, :update] do
              get :patients, on: :member
              post :patients, action: :create_patient, on: :member
            end
            resources :products, only: [:index, :show, :create, :update, :destroy] do
              collection do
                get :moysklad_status
                put :moysklad_config
                post :sync_moysklad
              end
            end
            resources :services, only: [:index, :show, :create, :update, :destroy]
            resources :cabinets, only: [:index]
            resources :appointments, only: [:index, :show, :create, :update, :destroy] do
              get :notifications, on: :member
              post :cancel, on: :member
            end
            resources :provider_commands, only: [:index, :show, :create] do
              post :confirm, on: :member
              post :cancel, on: :member
              get :patient_candidates, on: :member
              post :select_patient, on: :member
              post :confirm_patient_creation, on: :member
              post :reconcile, on: :member
              post :resolve_cancellation, on: :member
              post :retry, on: :member
            end
            resources :holidays, only: [:index, :create, :update, :destroy]
            resources :workday_overrides, only: [:index, :create, :update, :destroy]
            resources :time_offs, only: [:index, :create, :update, :destroy]
          end
          namespace :crm do
            resources :pipelines, only: [:index, :show, :create, :update, :destroy] do
              resources :stages, only: [:create] do
                collection do
                  patch :batch_update
                end
              end
              member do
                patch :reorder_stages
              end
            end
            resources :stages, only: [:update, :destroy] do
              resource :field_requirements, only: [:update], controller: 'stage_field_requirements'
              member do
                get :deletion_check
              end
            end
            resources :task_statuses, only: [:index, :create, :update, :destroy]
            resources :task_types, only: [:index, :create, :update, :destroy]
            resources :task_outcomes, only: [:index, :create, :update, :destroy]
            resources :field_definitions, only: [:index, :create, :update, :destroy]
            resources :reports, only: [] do
              collection do
                get :deals
                get :funnels
                get :manager_effectiveness
                get :stage_durations
                get :stage_duration_details
                get :task_results
                get :task_result_details
                get :deals_without_next_action
                get :deals_without_next_action_details
              end
            end
            resources :deals, only: [:index, :show, :create, :update, :destroy] do
              collection do
                get :appointment_options
                get :export
                post :bulk_action
              end
              member do
                get :appointments
                post :resume_appointment_automation
              end
              scope module: :deals do
                resources :comments, only: [:index, :create, :update, :destroy]
              end
              member do
                get :timeline
                post :transition_stage
                post :close_won
                post :close_lost
                post :reopen
                post :reorder
                post :undo_transition
                post :set_waiting
                post :clear_waiting
                post :archive
                post :unarchive
              end
            end
            resources :tasks, only: [:index, :show, :create, :update] do
              scope module: :tasks do
                resources :comments, only: [:index, :create, :update, :destroy]
              end
              member do
                get :timeline
                post :change_status
                post :complete
                post :cancel
                post :reopen
                post :reschedule
                post :assign
                post :save_form
                post :archive
                post :unarchive
              end
            end
          end
          namespace :channels do
            resource :twilio_channel, only: [:create]
          end
          resources :communication_threads, only: [:index, :show, :update] do
            collection do
              get :meta
              get :list_search
              get :sidebar_unread_counts
              post :filter
              post :filter_sidebar_unread_counts
            end

            member do
              get :messages
              get 'messages/search', action: :search_messages
              post :messages, action: :create_message
              get :channels
              get :attachments
              get :labels
              post :labels, action: :update_labels
              delete :conversations, action: :destroy_conversations
              post :update_last_seen
              post :unread
            end
          end

          resources :conversations, only: [:index, :create, :show, :update, :destroy] do
            collection do
              get :meta
              get :sidebar_unread_counts
              get :search
              get :list_search
              post :filter
            end
            scope module: :conversations do
              resources :messages, only: [:index, :create, :destroy, :update] do
                get :search, on: :collection
                member do
                  post :translate
                  post :retry
                  post :react
                  post :enrich_media
                end
              end
              resources :assignments, only: [:create]
              resources :labels, only: [:create, :index]
              resource :participants, only: [:show, :create, :update, :destroy]
              resource :direct_uploads, only: [:create]
              resource :draft_messages, only: [:show, :update, :destroy]
            end
            member do
              post :mute
              post :unmute
              post :transcript
              post :toggle_status
              post :toggle_priority
              post :toggle_typing_status
              post :update_last_seen
              post :unread
              post :custom_attributes
              post :destroy_custom_attributes
              get :attachments
              get :inbox_assistant
              post :cancel_captain_response if ChatwootApp.enterprise?
              get :reporting_events if ChatwootApp.enterprise?
            end
          end

          resources :search, only: [:index] do
            collection do
              get :conversations
              get :messages
              get :contacts
              get :articles
            end
          end

          resources :companies, only: [:index, :show, :create, :update, :destroy] do
            collection do
              get :search
            end
            member do
              post :destroy_custom_attributes
              delete :avatar
            end
            scope module: :companies do
              resources :contacts, only: [:index, :create, :destroy] do
                collection do
                  get :search
                end
              end
              resources :conversations, only: [:index]
              resources :notes, only: [:index]
            end
          end
          resources :contacts, only: [:index, :show, :update, :create, :destroy] do
            collection do
              get :active
              get :duplicates, to: 'contacts/duplicates#index'
              post :dismiss_duplicate, to: 'contacts/duplicates#dismiss'
              get :search
              post :filter
              post :import
              post :export
              get :download_export
            end
            member do
              get :contactable_inboxes
              post :destroy_custom_attributes
              delete :avatar
            end
            scope module: :contacts do
              resources :conversations, only: [:index]
              resources :communication_threads, only: [:index]
              resource :dialog, only: [:show] do
                post :messages, to: 'dialogs#create_message'
              end
              resources :contact_inboxes, only: [:create]
              resource :shared_phone, only: [:show] do
                post :promote
                post :dismiss_hint
              end
              resources :phones, only: [:create, :destroy] do
                member do
                  patch :set_primary
                end
              end
              resources :labels, only: [:create, :index]
              resources :notes
              get :attachments, to: 'attachments#index'
              post :call, on: :member, to: 'calls#create' if ChatwootApp.enterprise?
            end
          end
          resources :csat_survey_responses, only: [:index] do
            collection do
              get :metrics
              get :download
            end
            member do
              patch :update if ChatwootApp.enterprise?
            end
          end
          resources :applied_slas, only: [:index] do
            collection do
              get :metrics
              get :download
            end
          end
          resources :reporting_events, only: [:index] if ChatwootApp.enterprise?
          resources :custom_attribute_definitions, only: [:index, :show, :create, :update, :destroy]
          resources :custom_filters, only: [:index, :show, :create, :update, :destroy]
          resources :inboxes, only: [:index, :show, :create, :update, :destroy] do
            get :assignable_agents, on: :member
            get :campaigns, on: :member
            delete :avatar, on: :member
            post :sync_templates, on: :member
            post :sync_emails, on: :member, to: 'email_channels#sync_emails'
            get :health, on: :member
            post :register_webhook, on: :member
            post :reset_secret, on: :member
            post :refresh_whatsapp_web_qr, on: :member
            post :reconnect_whatsapp_web, on: :member
            post :reauthorize_whatsapp_web, on: :member
            post :disconnect_whatsapp_web, on: :member
            post :repair_whatsapp_web, on: :member
            get :whatsapp_web_diagnostics, on: :member
            post :telegram_personal_request_code, on: :member, to: 'telegram_personal_channels#request_code'
            post :telegram_personal_request_qr, on: :member, to: 'telegram_personal_channels#request_qr'
            post :telegram_personal_verify_code, on: :member, to: 'telegram_personal_channels#verify_code'
            post :telegram_personal_verify_password, on: :member, to: 'telegram_personal_channels#verify_password'
            post :telegram_personal_reconnect, on: :member, to: 'telegram_personal_channels#reconnect'
            post :telegram_personal_history_sync, on: :member, to: 'telegram_personal_channels#history_sync'
            post :telegram_personal_contacts_sync, on: :member, to: 'telegram_personal_channels#contacts_sync'
            post :telegram_personal_disconnect, on: :member, to: 'telegram_personal_channels#disconnect'
            post :telegram_personal_enrich_media, on: :member, to: 'telegram_personal_channels#enrich_media'
            get :telegram_personal_diagnostics, on: :member, to: 'telegram_personal_channels#diagnostics'

            post :weixin_request_qr, on: :member, to: 'weixin_channels#request_qr'
            post :weixin_reconnect, on: :member, to: 'weixin_channels#reconnect'
            post :weixin_disconnect, on: :member, to: 'weixin_channels#disconnect'
            get :weixin_diagnostics, on: :member, to: 'weixin_channels#diagnostics'
            if ChatwootApp.enterprise?
              resource :conference, only: %i[create destroy], controller: 'conference' do
                get :token, on: :member
              end
            end

            resource :csat_template, only: [:show, :create], controller: 'inbox_csat_templates' do
              post :analyze, on: :collection
            end

            resources :whatsapp_templates,
                      only: [:create, :update, :destroy],
                      controller: 'inbox_whatsapp_templates',
                      param: :template_name do
              patch :visibility, on: :member
            end

            resources :whatsapp_flows,
                      only: [:index, :create, :destroy],
                      controller: 'inbox_whatsapp_flows' do
              collection do
                post :setup_encryption
                post :sync
                post :provision_booking
              end
              post :publish, on: :member
            end
          end

          get 'voice/calls/export', to: 'telephony/calls#export'
          get 'calls_journal', to: 'calls_journal#index'

          namespace :telephony do
            resource :autodialer, only: [:show, :update], controller: 'autodialer' do
              get :attempts
              get :stats
              get 'clips/:language', action: :preview
              post 'clips/:language/refresh', action: :refresh
            end

            resources :calls, only: [:index, :show], param: :call_ref, constraints: { call_ref: %r{[^/]+} } do
              member do
                get :recording
                post :upload_recording
              end

              collection do
                post :outbound
                get :operator_activity
                get :export
              end
            end

            get :capabilities, to: 'resources#capabilities'
            get 'resources/summary', to: 'resources#summary'
            get 'resources/readiness', to: 'resources#readiness'
            get :applications, to: 'resources#applications'
            get :numbers, to: 'resources#numbers'
            get 'numbers/:number_ref', to: 'resources#number'
            get :trunks, to: 'resources#trunks'
            get :agents, to: 'resources#agents'
            resources :virtual_pbx_channels, only: %i[show create update destroy] do
              get :templates, on: :collection
              get :status, on: :member
              post :readiness_check, on: :member
              post :provisioning_plan, on: :member
              post :provision, on: :member
              post :reconcile, on: :member
              post :probe_channel_capacity, on: :member
              get :provisioning_runs, on: :member
            end

            post 'numbers/:number_ref/route', to: 'routing#update'
            post 'agents/:agent_ref/enabled', to: 'agents#enabled'
            post 'ai/toggle', to: 'routing#toggle_ai'
            post 'webphone/token', to: 'webphone#create'
            post 'webphone/presence', to: 'webphone#presence'
            post 'webphone/release', to: 'webphone#release'
            post 'webphone/incoming', to: 'webphone#incoming'
            post 'webphone/claim', to: 'webphone#claim'
            post 'webphone/answered', to: 'webphone#answered'
            post 'webphone/reject', to: 'webphone#reject'
            get 'webphone/channel_capacity', to: 'webphone#channel_capacity'
            post 'webphone/transfer', to: 'webphone#transfer'
            get 'telegram_softphone', to: 'telegram_softphone#show'
            post 'telegram_softphone/link_token', to: 'telegram_softphone#link_token'
            patch 'telegram_softphone', to: 'telegram_softphone#update'
            delete 'telegram_softphone', to: 'telegram_softphone#destroy'
          end

          resources :inbox_members, only: [:create, :show], param: :inbox_id do
            collection do
              delete :destroy
              patch :update
            end
          end
          resources :labels, only: [:index, :show, :create, :update, :destroy]
          resource :meta_ads_settings, only: [:show, :update]
          resources :lead_forms, only: [:index, :show, :create, :update, :destroy]
          resources :lead_submissions, only: [:index, :show]
          resources :reports, only: [] do
            collection do
              get :calls
              get :leads
              get :ai_agents
              get :daily_response
            end
          end

          resources :notifications, only: [:index, :update, :destroy] do
            collection do
              post :read_all
              get :unread_count
              post :destroy_all
            end
            member do
              post :snooze
              post :unread
            end
          end
          resource :notification_settings, only: [:show, :update] do
            delete :disconnect_telegram
          end

          # Assignment V2 Routes
          resources :assignment_policies do
            resources :inboxes, only: [:index, :create, :destroy], module: :assignment_policies
          end

          resources :inboxes, only: [] do
            resource :assignment_policy, only: [:show, :create, :destroy], module: :inboxes
          end

          namespace :twitter do
            resource :authorization, only: [:create]
          end

          namespace :microsoft do
            resource :authorization, only: [:create]
          end

          namespace :google do
            resource :authorization, only: [:create]
          end

          namespace :instagram do
            resource :authorization, only: [:create]
          end

          namespace :tiktok do
            resource :authorization, only: [:create]
          end

          namespace :notion do
            resource :authorization, only: [:create]
          end

          namespace :whatsapp do
            resource :authorization, only: [:create] do
              post :session, action: :log_session
            end
            resource :embedded_signup_attempt, only: [:create] do
              post :status
            end
            resource :phone_registration, only: [:create]
          end

          resources :whatsapp_calls, only: [:show] do
            collection do
              get :active
              post :initiate
              post :prepare_outbound
            end
            member do
              post :accept
              post :reject
              post :terminate
              post :dial
              post :agent_answer
              post :reconnect
              post :join
              post :play_audio
              post :upload_recording
            end
          end

          resources :telegram_personal_calls, only: [:show] do
            collection do
              get :active
              post :prepare_outbound
            end
            member do
              post :accept
              post :reject
              post :terminate
              post :dial
              post :agent_answer
              post :reconnect
            end
          end

          resources :webhooks, only: [:index, :create, :update, :destroy]
          namespace :integrations do
            resources :apps, only: [:index, :show]
            resources :hooks, only: [:show, :create, :update, :destroy] do
              member do
                post :process_event
                post :run_sync
                get :sync_status
                patch :sync_conflict
                post :resolve_sync_conflict
                post :import_catalog
              end
            end
            resource :slack, only: [:create, :update, :destroy], controller: 'slack' do
              member do
                get :list_all_channels
              end
            end
            resource :dyte, controller: 'dyte', only: [] do
              collection do
                post :create_a_meeting
                post :add_participant_to_meeting
              end
            end
            resource :shopify, controller: 'shopify', only: [:destroy] do
              collection do
                post :auth
                get :orders
              end
            end
            resource :linear, controller: 'linear', only: [] do
              collection do
                delete :destroy
                get :teams
                get :team_entities
                post :create_issue
                post :link_issue
                post :unlink_issue
                get :search_issue
                get :linked_issues
              end
            end
            resource :notion, controller: 'notion', only: [] do
              collection do
                delete :destroy
              end
            end
            resource :kaspi_pay, controller: 'kaspi_pay', only: [] do
              collection do
                get :status
                post :send_otp
                post :verify_otp
                post :check_session
                patch :update_settings
                delete :disconnect
              end
            end
          end

          namespace :kaspi_pay do
            resources :payments, only: [:index, :show, :create] do
              collection do
                post :client_info
              end
              member do
                post :refresh
                post :cancel
                post :refund
              end
            end
          end
          namespace :billing do
            resources :invoices, only: [:index, :show] do
              member do
                get :pdf
              end
            end
          end

          resources :working_hours, only: [:update]

          resources :portals do
            member do
              patch :archive
              delete :logo
              post :send_instructions
              get :ssl_status
            end
            resources :categories do
              post :reorder, on: :collection
            end
            resources :articles do
              post :reorder, on: :collection
            end
          end

          resources :attachments, only: [] do
            member do
              get :preview
            end
          end

          resources :upload, only: [:create]
        end
      end
      # end of account scoped api routes
      # ----------------------------------

      namespace :integrations do
        resources :webhooks, only: [:create]
      end

      # Frontend API endpoint to trigger SAML authentication flow
      post 'auth/saml_login', to: 'auth#saml_login'

      resource :profile, only: [:show, :update] do
        delete :avatar, on: :collection
        member do
          post :availability
          post :auto_offline
          put :set_active_account
          post :resend_confirmation
          post :reset_access_token
        end

        # MFA routes
        scope module: 'profile' do
          resource :mfa, controller: 'mfa', only: [:show, :create, :destroy] do
            post :verify
            post :backup_codes
          end
        end
      end

      resource :notification_subscriptions, only: [:create, :destroy] do
        post :test, action: :test_push
      end

      namespace :owner_finance do
        resource :dashboard, only: [:show]
        resources :accounts, only: [:create, :update, :destroy]
        resources :deadlines, only: [:create, :update, :destroy] do
          member do
            post :complete
          end
          collection do
            post :run_reminders
          end
        end
        resources :transactions, only: [:create, :update, :destroy] do
          member do
            post :hide_personal
          end
        end
        resources :statements, only: [] do
          collection do
            post :import
          end
        end
        resources :contracts, only: [:create, :update, :destroy]
        resources :obligations, only: [:create, :update, :destroy]
        resource :onec_sync, only: [:create]
      end

      namespace :widget do
        resource :booking, only: [:show, :create], controller: 'bookings' do
          get :slots, on: :collection
        end
        resource :availability, only: [:show], controller: 'availability'
        resource :direct_uploads, only: [:create]
        resource :config, only: [:create]
        resources :campaigns, only: [:index]
        resources :events, only: [:create]
        resources :messages, only: [:index, :create, :update]
        resources :conversations, only: [:index, :create] do
          collection do
            post :destroy_custom_attributes
            post :set_custom_attributes
            post :update_last_seen
            post :toggle_typing
            post :transcript
            get  :toggle_status
          end
        end
        resource :contact, only: [:show, :update] do
          collection do
            post :destroy_custom_attributes
            patch :set_user
          end
        end
        resources :inbox_members, only: [:index]
        resources :labels, only: [:create, :destroy]
        namespace :integrations do
          resource :dyte, controller: 'dyte', only: [] do
            collection do
              post :add_participant_to_meeting
            end
          end
        end
      end
    end

    namespace :v2 do
      resources :accounts, only: [:create] do
        scope module: :accounts do
          resources :summary_reports, only: [] do
            collection do
              get :agent
              get :inbox
              get :label
              get :channel
            end
          end
          resources :reports, only: [:index] do
            collection do
              get :summary
              get :bot_summary
              get :agents
              get :inboxes
              get :labels
              get :conversations
              get :conversations_summary
              get :conversation_traffic
              get :bot_metrics
              get :inbox_label_matrix
              get :end_to_end
              get :end_to_end_csv
              get :first_response_time_distribution
              get :outgoing_messages_count
            end
          end
          resource :year_in_review, only: [:show]
          resources :live_reports, only: [] do
            collection do
              get :conversation_metrics
              get :grouped_conversation_metrics
            end
          end
        end
      end
    end
  end

  if ChatwootApp.enterprise?
    namespace :enterprise, defaults: { format: 'json' } do
      namespace :api do
        namespace :v1 do
          resources :accounts do
            member do
              post :checkout
              post :subscription
              get :limits
              post :toggle_deletion
              post :topup_checkout
            end
          end
        end
      end

      post 'webhooks/stripe', to: 'webhooks/stripe#process_payload'
      post 'webhooks/firecrawl', to: 'webhooks/firecrawl#process_payload'
    end
  end

  # ----------------------------------------------------------------------
  # Routes for platform APIs
  namespace :platform, defaults: { format: 'json' } do
    namespace :api do
      namespace :v1 do
        resources :users, only: [:create, :show, :update, :destroy] do
          member do
            get :login
            post :token
          end
        end
        resources :accounts, only: [:index, :create, :show, :update, :destroy] do
          resources :account_users, only: [:index, :create] do
            collection do
              delete :destroy
            end
          end
          resources :email_channel_migrations, only: [:create]
        end
      end
    end
  end

  # ----------------------------------------------------------------------
  # Routes for inbox APIs Exposed to contacts
  namespace :public, defaults: { format: 'json' } do
    namespace :api do
      namespace :v1 do
        resources :inboxes do
          scope module: :inboxes do
            resources :contacts, only: [:create, :show, :update] do
              resources :conversations, only: [:index, :create, :show] do
                member do
                  post :toggle_status
                  post :toggle_typing
                  post :update_last_seen
                end

                resources :messages, only: [:index, :create, :update]
              end
            end
          end
        end

        resources :csat_survey, only: [:show, :update]
      end
    end
  end

  get 'hc/:slug', to: 'public/api/v1/portals#show'
  get 'hc/:slug/sitemap.xml', to: 'public/api/v1/portals#sitemap'
  get 'hc/:slug/:locale', to: 'public/api/v1/portals#show'
  get 'hc/:slug/:locale/articles', to: 'public/api/v1/portals/articles#index'
  get 'hc/:slug/:locale/categories', to: 'public/api/v1/portals/categories#index'
  get 'hc/:slug/:locale/categories/:category_slug', to: 'public/api/v1/portals/categories#show'
  get 'hc/:slug/:locale/categories/:category_slug/articles', to: 'public/api/v1/portals/articles#index'
  get 'hc/:slug/articles/:article_slug.md', to: 'public/api/v1/portals/articles#markdown'
  get 'hc/:slug/articles/:article_slug.png', to: 'public/api/v1/portals/articles#tracking_pixel'
  get 'hc/:slug/articles/:article_slug', to: 'public/api/v1/portals/articles#show'

  # ----------------------------------------------------------------------
  # Used in mailer templates
  resource :app, only: [:index] do
    resources :accounts do
      resources :conversations, only: [:show]
      resources :communication_threads, only: [:show]
    end
  end

  # ----------------------------------------------------------------------
  # Routes for channel integrations
  mount Facebook::Messenger::Server, at: 'bot'
  get 'webhooks/twitter', to: 'api/v1/webhooks#twitter_crc'
  post 'webhooks/twitter', to: 'api/v1/webhooks#twitter_events'
  post 'webhooks/line/:line_channel_id', to: 'webhooks/line#process_payload'
  post 'webhooks/telegram/:bot_token', to: 'webhooks/telegram#process_payload'
  post 'webhooks/telegram_notifications/:webhook_secret', to: 'webhooks/telegram_notifications#process_payload'
  post 'webhooks/telegram_calls_bot', to: 'webhooks/telegram_calls_bot#process_payload'
  post 'webhooks/telegram_calls_bot/:webhook_secret', to: 'webhooks/telegram_calls_bot#process_payload'
  post 'webhooks/telegram_personal/:webhook_identifier', to: 'webhooks/telegram_personal#process_payload'

  post 'webhooks/weixin/:webhook_identifier', to: 'webhooks/weixin#process_payload'
  post 'webhooks/vk/:callback_id', to: 'webhooks/vk#process_payload'
  post 'webhooks/sms/:phone_number', to: 'webhooks/sms#process_payload'
  get 'webhooks/whatsapp', to: 'webhooks/whatsapp#verify'
  post 'webhooks/whatsapp', to: 'webhooks/whatsapp#process_payload'
  post 'webhooks/whatsapp/flows/:endpoint_token', to: 'webhooks/whatsapp_flows#process_payload'
  get 'webhooks/whatsapp/:phone_number', to: 'webhooks/whatsapp#verify'
  post 'webhooks/whatsapp/:phone_number', to: 'webhooks/whatsapp#process_payload'
  post 'webhooks/whatsapp_web/:webhook_identifier', to: 'webhooks/whatsapp_web#process_payload'
  get 'webhooks/instagram', to: 'webhooks/instagram#verify'
  post 'webhooks/instagram', to: 'webhooks/instagram#events'
  get 'webhooks/meta_lead_forms', to: 'webhooks/meta_lead_forms#verify'
  post 'webhooks/meta_lead_forms', to: 'webhooks/meta_lead_forms#events'
  post 'webhooks/tiktok', to: 'webhooks/tiktok#events'
  post 'webhooks/shopify', to: 'webhooks/shopify#events'
  post 'webhooks/autodialer/callback', to: 'webhooks/autodialer#callback'
  get 'webhooks/autodialer/audio.wav', to: 'webhooks/autodialer#audio', format: false
  post 'webhooks/macrocrm/:webhook_key/manager_changed', to: 'webhooks/macrocrm#manager_changed'
  post 'webhooks/bcc_ecom', to: 'webhooks/bcc_ecom#process_payload'
  namespace :twitter do
    resource :callback, only: [:show]
  end

  namespace :linear do
    resource :callback, only: [:show]
  end

  namespace :shopify do
    resource :callback, only: [:show]
  end

  namespace :twilio do
    resources :callback, only: [:create]
    resources :delivery_status, only: [:create]

    if ChatwootApp.enterprise?
      post 'voice/call/:phone', to: 'voice#call_twiml', as: :voice_call
      post 'voice/status/:phone', to: 'voice#status', as: :voice_status
      post 'voice/conference_status/:phone', to: 'voice#conference_status', as: :voice_conference_status
    end
  end

  match 'sipuni/events/:token', to: 'telephony/sipuni_events#create', via: %i[get post]
  post 'binotel/events/:token', to: 'telephony/binotel_events#create'
  match 'beeline/events/:token', to: 'telephony/beeline_events#create', via: %i[get post]
  match 'telephony/beeline/events/:token', to: 'telephony/beeline_events#create', via: %i[get post]
  post 'internal/voice/inbound/route', to: 'telephony/bridge_routes#create'
  post 'internal/voice/inbound/event', to: 'telephony/bridge_events#create'
  get 'internal/voice/janus-ws/authorize', to: 'internal/voice/janus_websocket_authorizations#show'
  get 'internal/voice/ai/context', to: 'internal/voice/ai/context#show'
  post 'internal/voice/ai/context', to: 'internal/voice/ai/context#create'
  post 'internal/voice/ai/transcript', to: 'internal/voice/ai/transcripts#create'
  post 'internal/voice/ai/tools/:name', to: 'internal/voice/ai/tools#create'
  get 'internal/voice/ai/janus-sip/profiles', to: 'internal/voice/ai/janus_sip_profiles#index'
  post 'internal/voice/ai/control', to: 'internal/voice/ai/control#create'
  post 'internal/voice/ai/event', to: 'internal/voice/ai/events#create'
  post 'internal/voice/ai/heartbeat', to: 'internal/voice/ai/heartbeats#create'
  post 'internal/voice/ai/runtime-handoff', to: 'internal/voice/ai/runtime_handoffs#create'
  post 'internal/voice/ai/finalize', to: 'internal/voice/ai/finalizations#create'
  post 'internal/voice/recordings/ready', to: 'internal/voice/recordings#ready'
  post 'internal/voice/recordings/stored', to: 'internal/voice/recordings#stored'
  post 'internal/voice/telegram_softphone/events', to: 'internal/voice/telegram_softphone_events#create'
  put 'internal/whatsapp/webhook_routes', to: 'internal/whatsapp/webhook_routes#update'
  delete 'internal/whatsapp/webhook_routes', to: 'internal/whatsapp/webhook_routes#destroy'

  get 'microsoft/callback', to: 'microsoft/callbacks#show'
  get 'google/callback', to: 'google/callbacks#show'
  get 'instagram/callback', to: 'instagram/callbacks#show'
  get 'tiktok/callback', to: 'tiktok/callbacks#show'
  get 'notion/callback', to: 'notion/callbacks#show'

  # Media server callbacks — authenticated by shared MEDIA_SERVER_AUTH_TOKEN,
  # not a user session. Intentionally top-level and not account-scoped.
  namespace :callbacks do
    namespace :media_server do
      post :agent_disconnected, to: '/media_server/callbacks#agent_disconnected'
      post :recording_ready, to: '/media_server/callbacks#recording_ready'
      post :session_terminated, to: '/media_server/callbacks#session_terminated'
      post :error, to: '/media_server/callbacks#error'
    end
  end

  # ----------------------------------------------------------------------
  # Routes for external service verifications
  get '.well-known/assetlinks.json' => 'android_app#assetlinks'
  get '.well-known/apple-app-site-association' => 'apple_app#site_association'
  get '.well-known/microsoft-identity-association.json' => 'microsoft#identity_association'
  get '.well-known/cf-custom-hostname-challenge/:id', to: 'custom_domains#verify'

  # ----------------------------------------------------------------------
  # Internal Monitoring Routes
  require 'sidekiq/web'
  require 'sidekiq/cron/web'

  # A super admin is never created by the person himself: no sign-up routes (a super admin is added in «Пользователи»)
  devise_for :super_admins, path: 'super_admin', controllers: { sessions: 'super_admin/devise/sessions' }, skip: [:registrations]
  devise_scope :super_admin do
    get 'super_admin/logout', to: 'super_admin/devise/sessions#destroy'
    # The second step of the sign-in of a super admin who has two-factor authentication on
    get 'super_admin/sign_in/two_factor', to: 'super_admin/devise/sessions#two_factor', as: :super_admin_two_factor
    post 'super_admin/sign_in/two_factor', to: 'super_admin/devise/sessions#verify_two_factor'
    namespace :super_admin do
      resources :audits, only: [:index]
      root to: 'dashboard#index'
      # The search box of the header: accounts, users and organizations in one page
      resource :search, only: [:show]
      # «Больше не показывать» under the reminder about the second step of the sign-in on «Сводка», and the way back on the card of the user
      resource :two_factor_notice, only: [] do
        post :hide
        post :restore
      end

      resource :app_config, only: [:show, :create] do
        post :refresh_openrouter_models
        post :refresh_openrouter_key_health
      end
      resource :push_diagnostics, only: [:show, :create] do
        post :destroy_subscriptions, on: :collection
      end
      # Platform switches of the channels clinics may connect (InstallationConfig CHANNEL_VISIBILITY)
      resource :channels, only: [:show, :update]

      # order of resources affect the order of sidebar navigation in super admin
      # The paying parent of accounts; `link_account` / `unlink_account` move accounts in and out of it
      resources :organizations, only: [:index, :new, :create, :show, :edit, :update, :destroy] do
        post :link_account, on: :member
        delete :unlink_account, on: :member
      end
      # A confirmation page («new») and the run («create») of an action on the accounts selected in the list
      resources :account_bulk_actions, only: [:new, :create]
      resources :accounts, only: [:index, :new, :create, :show, :edit, :update, :destroy] do
        post :seed, on: :member
        post :reset_cache, on: :member
        post :extend_trial, on: :member
        post :expire_trial, on: :member
        post :apply_plan, on: :member
        post :sync_limits, on: :member
        get :plan_preview, on: :member
        post :channel_overrides, on: :member
        post :link_organization, on: :member
        # The «Добавить пользователя» form of the card: a user from the list, or a new one with an invitation or a password
        post :add_user, on: :member
        post :cancel_deletion, on: :member
        # «Заблокировать» / «Разблокировать» of the header of the card (asks for a reason first, leaves an entry of the audit log)
        post :suspend, on: :member
        post :activate, on: :member
        post :impersonate, on: :member
        get :export, on: :collection
        if ChatwootApp.enterprise?
          post :reset_captain_responses_usage, on: :member
          post :reset_captain_tokens_usage, on: :member
          post :reset_email_usage, on: :member
        end
      end
      resources :users, only: [:index, :new, :create, :show, :edit, :update, :destroy] do
        delete :avatar, on: :member, action: :destroy_avatar
        # The person lost the phone: the second factor is taken off (asks first, leaves an entry of the audit log)
        post :reset_two_factor, on: :member
      end

      resources :access_tokens, only: [:index, :show]
      # Read-only: the parameters are edited on the settings pages (app_config)
      resources :installation_configs, only: [:index, :show]
      resources :platform_apps, only: [:index, :new, :create, :show, :edit, :update, :destroy] do
        post :reissue_token, on: :member
      end
      resources :platform_banners, only: [:index, :new, :create, :show, :edit, :update, :destroy] do
        # A banner is shown to the operators of every account only by «Показать всем» (it asks first); «Скрыть у всех» takes it off
        post :publish, on: :member
        post :hide, on: :member
      end
      # One page in tabs (?tab=metrics|logs|queues|status); the pages it replaced redirect to their tab
      resource :monitoring, only: [:show]
      get 'logs', to: redirect('/super_admin/monitoring?tab=logs')
      get 'instance_status', to: redirect('/super_admin/monitoring?tab=status')
      resource :captain_observability, only: [:show], controller: 'captain_observability'
      resource :owner_finance, only: [:show], controller: 'owner_finances'

      resource :settings, only: [:show] do
        get :refresh, on: :collection
      end

      # resources that doesn't appear in primary navigation in super admin
      resources :account_users, only: [:new, :create, :show, :destroy]
      # «Новый клиент»: the account, its organization, its plan and its first administrator on one page
      resources :clients, only: [:new, :create]
    end
    authenticated :super_admin, ->(user) { !ENV.fetch('ENFORCE_SUPER_ADMIN_MFA', nil).to_s.strip.casecmp('true').zero? || user.mfa_enabled? } do
      mount Sidekiq::Web => '/monitoring/sidekiq'
    end
  end

  namespace :installation do
    get 'onboarding', to: 'onboarding#index'
    post 'onboarding', to: 'onboarding#create'
  end

  # ---------------------------------------------------------------------
  # Routes for swagger docs
  get '/swagger/*path', to: 'swagger#respond'
  get '/swagger', to: 'swagger#respond'

  # ----------------------------------------------------------------------
  # Routes for testing
  resources :widget_tests, only: [:index] unless Rails.env.production?
end
