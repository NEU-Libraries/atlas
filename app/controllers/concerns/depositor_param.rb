# frozen_string_literal: true

# Who may name the depositor of a new resource with `params[:depositor]`. A
# depositor holds edit rights, so naming one is a grant. See
# docs/authorization.md.
module DepositorParam
  extend ActiveSupport::Concern

  # Recorded on containers nobody personally owns, such as Cerberus's showcase
  # Collections; it grants edit to no one.
  UNOWNED_NUID = '000000099'

  private

    # The requested depositor, nil when none was sent. Raises before the
    # creator runs, so a refused request writes nothing.
    def requested_depositor(parent)
      requested = params[:depositor].presence
      return requested if requested.nil? || depositor_assignable?(requested, parent)

      raise CanCan::AccessDenied.new(
        'depositor must be the caller, the parent’s depositor or the unowned NUID', :create, parent || Resource
      )
    end

    def depositor_assignable?(requested, parent)
      return true if @current_user&.admin? || @current_user&.system?

      [@current_user&.nuid, parent&.depositor, UNOWNED_NUID].compact.include?(requested)
    end
end
