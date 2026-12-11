# frozen_string_literal: true

# Find-or-create a User by email and replace their group memberships with the
# supplied array. Email is the account key: a person's staff and student logins
# share a NUID but present a different email each, so keying on email keeps them
# as distinct accounts instead of collapsing on NUID. Idempotent on email;
# authoritative on groups (full replace, not merge — the IdP's assertion wins).
class UserProvisioner < ApplicationService
  def initialize(email:, nuid: nil, groups: [], name: nil, affiliation: nil, actor_nuid: nil)
    @actor_nuid  = actor_nuid
    @email       = email
    @nuid        = nuid
    @groups      = Array(groups).map(&:to_s).uniq
    @name        = name
    @affiliation = affiliation
  end

  def call
    User.transaction do
      user = User.find_by(email: @email) || User.new(email: @email, role: :standard)
      reassign_nuid(user) if nuid_reassigned?(user)
      user.nuid        = @nuid        if @nuid.present?
      user.name        = @name        if @name.present?
      user.affiliation = @affiliation if @affiliation.present?
      user.password    = SecureRandom.hex(16) if user.new_record?
      user.groups      = @groups
      user.save!
      user
    end
  end

  private

    # A row that had no NUID is gaining its first, not changing hands.
    def nuid_reassigned?(user)
      user.persisted? && user.nuid.present? && @nuid.present? && user.nuid != @nuid
    end

    # The IdP gave this email to another person, as when an address is
    # recycled. Tokens resolve to the row, not the NUID, so the old holder's
    # tokens would act as the new person, with the old person's role. Start
    # the row over as a fresh standard account. See docs/authentication.md.
    def reassign_nuid(user)
      raise ArgumentError, 'actor_nuid required to reassign a NUID' if @actor_nuid.blank?

      old_nuid = user.nuid
      User.revoke_jwt(nil, user)
      user.role      = :standard
      user.preferred = false
      AuditEventWriter.record(
        actor_nuid:   @actor_nuid,
        action:       'reassign_nuid',
        change_type:  'permissions',
        event_source: 'controller',
        payload:      { email: user.email, old_nuid: old_nuid, new_nuid: @nuid, old_role: user.role_was }
      )
    end
end
