# frozen_string_literal: true

module Corvid
  module Api
    module V1
      # Base class for corvid's headless JSON API. Subclasses inherit
      # authentication, tenant binding and standard error rendering so each
      # endpoint stays focused on its own action.
      #
      # The host must configure `Corvid.configuration.api_authenticator`
      # (#604). Until it does, every request is refused with 401. The tenant
      # comes from the principal the authenticator returns. The
      # `X-Tenant-Identifier` header is optional and only checked for
      # agreement: a header that is present and differs from the principal's
      # tenant is refused with 403.
      class BaseController < ActionController::API
        WWW_AUTHENTICATE = 'Bearer realm="corvid"'
        TENANT_HEADER = "X-Tenant-Identifier"

        before_action :authenticate_api_caller!
        around_action :bind_principal_tenant

        rescue_from ActiveRecord::RecordNotFound, with: :render_not_found
        rescue_from ActiveRecord::RecordInvalid, with: :render_unprocessable
        rescue_from Corvid::MissingTenantContextError, with: :render_missing_tenant

        private

        # Fails closed. Sets @api_tenant_identifier only when the
        # authenticator returned a principal with a non-blank String tenant
        # that agrees with any X-Tenant-Identifier header.
        def authenticate_api_caller!
          authenticator = Corvid.configuration.api_authenticator
          return render_unauthorized("api authentication not configured") if authenticator.nil?

          # No tenant context while the authenticator runs or the principal's
          # tenant is read, so the tenant can only come from the credential.
          principal, tenant = Corvid::TenantContext.with_tenant(nil) do
            found = authenticator.call(request)
            [ found, found.respond_to?(:tenant_identifier) ? found.tenant_identifier : nil ]
          end
          return render_unauthorized("unauthenticated") unless principal

          return render_unauthorized("authentication could not be determined") unless valid_tenant?(tenant)

          if request.headers.key?(TENANT_HEADER) && request.headers[TENANT_HEADER] != tenant
            return render json: { error: "tenant does not match credential" }, status: :forbidden
          end

          @api_tenant_identifier = tenant
        rescue StandardError => e
          # Class only: the message may carry PHI or credential detail.
          Rails.logger.warn("Corvid API authenticator raised #{e.class.name}")
          render_unauthorized("authentication could not be determined")
        end

        # Restores the previous tenant afterward, also on exception. Refuses if
        # authentication did not bind a tenant (for example a subclass that
        # skipped the before_action).
        def bind_principal_tenant(&)
          return render_unauthorized("authentication could not be determined") unless valid_tenant?(@api_tenant_identifier)

          Corvid::TenantContext.with_tenant(@api_tenant_identifier, &)
        end

        def valid_tenant?(tenant)
          tenant.is_a?(String) && tenant.present?
        end

        def render_unauthorized(message)
          response.headers["WWW-Authenticate"] = WWW_AUTHENTICATE
          render json: { error: message }, status: :unauthorized
        end

        def render_not_found(exception)
          render json: { error: exception.message }, status: :not_found
        end

        def render_unprocessable(exception)
          render json: { error: exception.message, details: exception.record&.errors&.full_messages }, status: :unprocessable_entity
        end

        def render_missing_tenant(exception)
          render json: { error: exception.message }, status: :unprocessable_entity
        end
      end
    end
  end
end
