# frozen_string_literal: true

require 'rails_helper'

# The ACL write rules over the wire, on the shared `PATCH /{resource}/:id`
# metadata funnel (Auditable -> PermissionsWriteGuard). Two rules:
#
#   * a resource may be no more visible than its container (422), and
#   * a group grant may only be removed by a member of that group (merged back).
#
# Atlas is the boundary here: Cerberus scopes its own permissions form, but a
# crafted PATCH that simply omits a row would otherwise remove the grant.
#
# default_auth: false — these examples switch principals per case.
RSpec.describe 'Permissions write rules', type: :request, default_auth: false do
  let(:archives) { 'northeastern:drs:library:archives' }
  let(:marcom)   { 'northeastern:drs:library:marcom' }

  let!(:admin) do
    User.create!(email: 'admin-acl@example.invalid', password: SecureRandom.hex(16),
                 nuid: '000000004', name: 'User, Admin', role: :admin)
  end
  # Devolved admin who also curates archives — the group is what gets them
  # :update on the fixture at all, the tier is what exempts them from the
  # grant-removal rule.
  let!(:delegate) do
    User.create!(email: 'delegate-acl@example.invalid', password: SecureRandom.hex(16),
                 nuid: '000000042', name: 'Williams, Delegate', role: :privileged,
                 groups: [Permissions::ADMIN_GROUP, archives])
  end
  # An archives curator: edit rights via Grouper on the fixtures below.
  let!(:curator) do
    User.create!(email: 'curator-acl@example.invalid', password: SecureRandom.hex(16),
                 nuid: '000000010', name: 'Reader, Archives', role: :standard,
                 groups: [archives])
  end

  after { Atlas.persister.wipe! }

  def json_headers(nuid)
    signed_auth_headers(nuid).merge('Content-Type' => 'application/json')
  end

  # One path for every type, so these rules are asserted once rather than per
  # type. The containment and grant-removal rules were always type-agnostic.
  def patch_permissions(noid, nuid, permissions)
    patch "/resources/#{noid}/permissions",
          params: { permissions: permissions }.to_json, headers: json_headers(nuid)
  end

  # A root Community whose read audience is `read`, with a Collection under it
  # carrying the same ACL plus an archives edit grant.
  def restricted_tree(read:)
    community = CommunityCreator.call
    community.read_groups = read
    community = Atlas.persister.save(resource: community)

    collection = CollectionCreator.call(parent_id: community.noid)
    collection.permissions = { read: read, edit: [archives], edit_users: [] }
    [community, Atlas.persister.save(resource: collection)]
  end

  describe 'visibility containment' do
    it 'refuses a public read on a Collection inside a restricted Community (422)' do
      _community, collection = restricted_tree(read: [archives])

      patch_permissions(collection.noid, admin.nuid, { read: ['public'], edit: [archives] })

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('error' => 'visibility_exceeds_parent')
      expect(Collection.find(collection.noid).read_groups).not_to include('public')
    end

    it 'refuses a Work made public inside a restricted Collection (422)' do
      _community, collection = restricted_tree(read: [archives])
      work = WorkCreator.call(parent_id: collection.noid)

      patch_permissions(work.noid, admin.nuid, { read: ['public'], edit: [archives] })

      expect(response).to have_http_status(:unprocessable_content)
      expect(Work.find(work.noid).read_groups).not_to include('public')
    end

    it 'refuses a read group the container does not grant (422)' do
      _community, collection = restricted_tree(read: [archives])

      patch_permissions(collection.noid, admin.nuid,
                        { read: [archives, marcom], edit: [archives] })

      expect(response).to have_http_status(:unprocessable_content)
    end

    it 'permits narrowing, and permits any audience under a public container' do
      _community, collection = restricted_tree(read: [archives])
      patch_permissions(collection.noid, admin.nuid, { read: [], edit: [archives] })
      expect(response).to have_http_status(:ok)

      public_community = CommunityCreator.call
      public_community.publicize
      public_community = Atlas.persister.save(resource: public_community)
      child = CollectionCreator.call(parent_id: public_community.noid)

      patch_permissions(child.noid, admin.nuid, { read: ['public'], edit: [] })
      expect(response).to have_http_status(:ok)
      expect(Collection.find(child.noid).read_groups).to include('public')
    end

    # A data invariant, not an authorization tier: the examples above show an
    # admin refused, and an edit-rights curator is refused identically. A public
    # child in a restricted container is discoverable and downloadable while its
    # parent 403s, so the correct fix is always to widen the parent.
    it 'refuses an edit-rights curator the same way it refuses an admin' do
      _community, collection = restricted_tree(read: [archives])

      patch_permissions(collection.noid, curator.nuid, { read: ['public'], edit: [archives] })

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('error' => 'visibility_exceeds_parent')
    end

    it 'leaves a root Community unconstrained' do
      community = CommunityCreator.call

      patch_permissions(community.noid, admin.nuid, { read: ['public'], edit: [] })

      expect(response).to have_http_status(:ok)
      expect(Community.find(community.noid).read_groups).to include('public')
    end
  end

  # An edit grant reads too, so it is bounded by the container like a read
  # grant. See docs/authorization.md.
  describe 'edit grants and containment' do
    let(:work) do
      _community, collection = restricted_tree(read: [archives])
      WorkCreator.call(parent_id: collection.noid)
    end

    it 'refuses an edit group the container does not grant (422)' do
      patch_permissions(work.noid, curator.nuid, { read: [archives], edit: [archives, marcom] })

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('error' => 'visibility_exceeds_parent')
      expect(Work.find(work.noid).edit_groups).not_to include(marcom)
    end

    it 'refuses a named editor outside the container (422)' do
      User.create!(email: 'marcom-acl@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000988', role: :standard, groups: [marcom])

      patch_permissions(work.noid, curator.nuid, { edit_users: ['000000988'] })

      expect(response).to have_http_status(:unprocessable_content)
      expect(Work.find(work.noid).edit_users).to be_empty
    end

    it 'admits a named editor inside the container' do
      User.create!(email: 'archivist-acl@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000989', role: :standard, groups: [archives])

      patch_permissions(work.noid, curator.nuid, { edit_users: ['000000989'] })

      expect(response).to have_http_status(:ok)
      expect(Work.find(work.noid).edit_users).to eq(['000000989'])
    end

    # A narrowing cascade clamps read alone, so a stale edit group is left
    # behind; the form that resends it must still save.
    it 'saves a form that resends an edit group the Work already holds' do
      stale = Work.find(work.noid)
      stale.edit_groups = [Permissions::STAFF_EDIT_GROUP, archives, marcom]
      Atlas.persister.save(resource: stale)

      patch_permissions(work.noid, curator.nuid, { read: [archives], edit: [archives, marcom] })

      expect(response).to have_http_status(:ok)
    end

    it 'lets an editor outside a stale group remove it' do
      stale = Work.find(work.noid)
      stale.edit_groups = [Permissions::STAFF_EDIT_GROUP, archives, marcom]
      Atlas.persister.save(resource: stale)

      patch_permissions(work.noid, curator.nuid, { read: [archives], edit: [archives] })

      expect(response).to have_http_status(:ok)
      expect(Work.find(work.noid).edit_groups).not_to include(marcom)
    end
  end

  describe 'grant removal' do
    # Public tree so the read assertions aren't entangled with containment.
    let(:collection) do
      community = CommunityCreator.call
      community.publicize
      community = Atlas.persister.save(resource: community)

      c = CollectionCreator.call(parent_id: community.noid)
      c.permissions = { read: ['public', archives], edit: [archives, marcom], edit_users: [] }
      Atlas.persister.save(resource: c)
    end

    it 'preserves a grant the caller is not a member of, rather than 403ing' do
      patch_permissions(collection.noid, curator.nuid,
                        { read: ['public', archives], edit: [archives] })

      expect(response).to have_http_status(:ok)
      saved = Collection.find(collection.noid)
      expect(saved.edit_groups).to include(marcom)
    end

    # The rule guards the keys a PATCH carries. A key it omits keeps its stored
    # value, so the caller's own group is not stripped from a slot they never
    # sent, and a slot they never sent is not rebuilt from the locked groups.
    it 'keeps the edit groups when the PATCH carries only read' do
      patch_permissions(collection.noid, curator.nuid, { read: ['public', archives] })

      expect(response).to have_http_status(:ok)
      expect(Collection.find(collection.noid).edit_groups).to include(archives, marcom)
    end

    it 'keeps the read groups when the PATCH carries only edit' do
      patch_permissions(collection.noid, admin.nuid, { read: ['public', archives, marcom] })
      patch_permissions(collection.noid, curator.nuid, { edit: [archives, marcom] })

      expect(response).to have_http_status(:ok)
      expect(Collection.find(collection.noid).read_groups).to include('public', archives, marcom)
    end

    it 'lets the caller remove a grant for their own group' do
      patch_permissions(collection.noid, curator.nuid,
                        { read: ['public'], edit: [marcom] })

      expect(response).to have_http_status(:ok)
      saved = Collection.find(collection.noid)
      expect(saved.edit_groups).not_to include(archives)
      expect(saved.read_groups).not_to include(archives)
    end

    it 'lets the devolved-admin tier remove a grant for a group it is not in' do
      patch_permissions(collection.noid, delegate.nuid,
                        { read: ['public'], edit: [archives] })

      expect(response).to have_http_status(:ok)
      expect(Collection.find(collection.noid).edit_groups).not_to include(marcom)
    end

    it 'lets an admin remove any grant' do
      patch_permissions(collection.noid, admin.nuid, { read: ['public'], edit: [] })

      expect(response).to have_http_status(:ok)
      saved = Collection.find(collection.noid)
      expect(saved.edit_groups).not_to include(archives, marcom)
    end

    # A preserved grant means the effective ACL didn't change, so the no-op
    # suppression in Auditable must leave the Rights history clean.
    it 'writes no permissions audit row when the only difference was preserved' do
      collection # create before counting

      expect do
        patch_permissions(collection.noid, curator.nuid,
                          { read: ['public', archives], edit: [archives] })
      end.not_to change { AuditEvent.for_resource(collection.id).where(change_type: 'permissions').count }
    end
  end
end
