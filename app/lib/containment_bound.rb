# frozen_string_literal: true

# The audience a container lets its children reach: its read groups plus its
# edit groups, because an edit grant reads too. A child's read groups, edit
# groups and edit users must all fall inside it. See docs/authorization.md.
class ContainmentBound
  READERS = { 'read' => :read_groups, 'edit' => :edit_groups, 'edit_users' => :edit_users }.freeze

  def initialize(container)
    @container = container
  end

  # Builds the audit fields for a clamp: `<key>_before` and `<key>_after` for
  # each key that narrowed.
  def self.audit_payload(before, resource)
    Hash(before).each_with_object({}) do |(key, groups), payload|
      payload["#{key}_before"] = groups
      payload["#{key}_after"]  = Array(resource.public_send(READERS.fetch(key)))
    end
  end

  def groups
    @groups ||= Array(@container.read_groups) | Array(@container.edit_groups)
  end

  def unbounded?
    groups.include?('public')
  end

  # STAFF_EDIT_GROUP is exempt: the setter puts it on every resource.
  def admits_groups?(candidates)
    TierVisibility.audience_subset?(Array(candidates) - [Permissions::STAFF_EDIT_GROUP], groups)
  end

  def admits_group?(group)
    admits_groups?([group])
  end

  # A person is inside when they already edit the container, or when one of
  # their accounts holds a group in the bound. Groups are the ones Cerberus
  # last provisioned, and a NUID with no account has none, so it is outside.
  def outside_people(nuids)
    nuids = Array(nuids) - container_editors
    return [] if nuids.empty? || unbounded?

    held = User.where(nuid: nuids).each_with_object(Hash.new { |h, k| h[k] = [] }) do |user, by_nuid|
      by_nuid[user.nuid].concat(Array(user.groups))
    end
    nuids.reject { |nuid| held[nuid].intersect?(groups) }
  end

  # A public child narrows to the container's read groups, as it always has,
  # rather than to the whole bound: that would turn edit groups into readers.
  def clamp_read(candidates)
    TierVisibility.audience_intersect(candidates, Array(@container.read_groups)) |
      (Array(candidates) & Array(@container.edit_groups))
  end

  def clamp_edit(candidates)
    Array(candidates).select { |group| admits_group?(group) }
  end

  def clamp_people(nuids)
    Array(nuids) - outside_people(nuids)
  end

  # Answers the narrowed grants for each key the clamp changed, by key, with
  # the value held before. Empty when the resource already fits.
  def clamp!(resource)
    before = READERS.transform_values { |reader| Array(resource.public_send(reader)) }
    after  = { 'read'       => clamp_read(before['read']),
               'edit'       => clamp_edit(before['edit']),
               'edit_users' => clamp_people(before['edit_users']) }
    changed = before.reject { |key, value| value.sort == after[key].sort }
    changed.each_key { |key| resource.public_send(:"#{READERS[key]}=", after[key]) }
    changed
  end

  private

    def container_editors
      Array(@container.edit_users) | Array(@container.depositor).compact_blank
    end
end
