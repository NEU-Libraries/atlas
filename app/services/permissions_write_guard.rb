# frozen_string_literal: true

# Vets an incoming ACL envelope before it reaches Permissions#permissions= and
# returns the payload that should actually be written. Two rules -- containment
# and grant removal -- both needing context the setter doesn't have: the
# structural parent, and the acting user. See docs/authorization.md for the
# argument behind each.
class PermissionsWriteGuard < ApplicationService
  # A visibility token, not a Grouper group: nobody is a member of it, so under
  # the removal rule it would be permanently unremovable, which would stop a
  # depositor making their own resource private.
  ALWAYS_REMOVABLE = ['public'].freeze

  # `edit_users` is deliberately absent: the removal rule is about group
  # membership and says nothing about individual grants.
  GROUP_KEYS = { 'read' => :read_groups, 'edit' => :edit_groups }.freeze

  # The keys an ACL write may carry. Permissions#permissions= also writes
  # depositor and proxy_uploader when they are present, and the creators rely
  # on that, so the guard must drop them: depositor carries edit rights.
  ACL_KEYS = %w[read edit edit_users embargo].freeze

  def initialize(resource:, incoming:, actor: nil)
    @resource = resource
    @incoming = incoming
    @actor    = actor
  end

  def call
    payload = normalized_payload
    validate_containment!(payload)
    preserve_locked_groups(payload)
  end

  private

    # Both callers normalize to indifferent access, which is what
    # Permissions#permissions= reads through.
    def normalized_payload
      payload = @incoming.respond_to?(:to_unsafe_h) ? @incoming.to_unsafe_h : @incoming.to_h.with_indifferent_access
      payload.slice(*ACL_KEYS)
    end

    # Read is validated as submitted -- the caller's stated intent -- so a
    # pre-existing violation preserved by the removal rule can't fail an
    # otherwise legitimate write. Edit grants are validated only where the
    # payload adds them: a narrowing cascade clamps read alone, and a form that
    # resends the stored edit grants must still save.
    def validate_containment!(payload)
      return if bound.nil?
      return if bound.admits_groups?(Array(payload['read'])) &&
                bound.admits_groups?(added(payload, 'edit', :edit_groups)) &&
                bound.outside_people(added(payload, 'edit_users', :edit_users)).empty?

      raise Exceptions::PermissionsError.new(
        :visibility_exceeds_parent, 'a resource cannot be more visible than its parent'
      )
    end

    def added(payload, key, reader)
      Array(payload[key]) - Array(@resource.public_send(reader))
    end

    def bound
      return @bound if defined?(@bound)

      parent = @resource.parent
      @bound = parent && ContainmentBound.new(parent)
    end

    def preserve_locked_groups(payload)
      return payload if exempt_from_removal_rule?

      GROUP_KEYS.each do |key, reader|
        # A key the PATCH omits keeps its stored value in Permissions#permissions=;
        # writing one here would replace that slot with only its locked groups.
        next unless payload.key?(key)

        incoming = Array(payload[key])
        locked   = (Array(@resource.public_send(reader)) - incoming).reject { |group| removable?(group) }
        payload[key] = incoming + locked if locked.any?
      end
      payload
    end

    # A group outside the parent's bound already breaks containment, so
    # protecting it would only keep the leak open.
    def removable?(group)
      ALWAYS_REMOVABLE.include?(group) ||
        Array(@actor&.groups).include?(group) ||
        (bound.present? && !bound.admits_group?(group))
    end

    # A nil actor is NOT exempt: it has no group membership to appeal to, so it
    # keeps the conservative behaviour.
    def exempt_from_removal_rule?
      @actor&.admin? || @actor&.admin_delegate? || false
    end
end
