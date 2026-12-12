# frozen_string_literal: true

require 'rails_helper'

# The two rules that need context Permissions#permissions= doesn't have: the
# structural parent (containment) and the acting user (grant removal). Both are
# exercised end-to-end over HTTP in spec/requests/permissions_write_rules_spec.rb;
# this file pins the predicate behaviour, including shapes that are awkward to
# drive through a controller.
RSpec.describe PermissionsWriteGuard do
  after { Atlas.persister.wipe! }

  let(:archives) { 'northeastern:drs:library:archives' }
  let(:marcom)   { 'northeastern:drs:library:marcom' }

  def build_user(role:, groups: [])
    User.new(role: role, nuid: '000000777', groups: groups)
  end

  # Removal-exempt, so the containment examples below isolate that one rule.
  let(:operator) { build_user(role: :admin) }

  def public_root
    community = CommunityCreator.call
    community.publicize
    Atlas.persister.save(resource: community)
  end

  def restricted_root(read:)
    community = CommunityCreator.call
    community.read_groups = read
    Atlas.persister.save(resource: community)
  end

  describe 'containment against the parent' do
    it 'allows a read audience that is a subset of the parent’s' do
      collection = CollectionCreator.call(parent_id: restricted_root(read: [archives, marcom]).noid)

      result = described_class.call(resource: collection, actor: operator, incoming: { 'read' => [archives] })

      expect(result['read']).to eq([archives])
    end

    it 'allows anything under a public parent' do
      collection = CollectionCreator.call(parent_id: public_root.noid)

      expect(described_class.call(resource: collection, actor: operator,
                                  incoming: { 'read' => ['public'] })['read']).to eq(['public'])
    end

    it 'refuses a public read under a restricted parent' do
      collection = CollectionCreator.call(parent_id: restricted_root(read: [archives]).noid)

      expect { described_class.call(resource: collection, actor: operator, incoming: { 'read' => ['public'] }) }
        .to raise_error(Exceptions::PermissionsError) { |e| expect(e.code).to eq(:visibility_exceeds_parent) }
    end

    it 'refuses a group the parent does not grant' do
      collection = CollectionCreator.call(parent_id: restricted_root(read: [archives]).noid)

      expect do
        described_class.call(resource: collection, actor: operator, incoming: { 'read' => [archives, marcom] })
      end.to raise_error(Exceptions::PermissionsError)
    end

    it 'allows narrowing to private regardless of the parent' do
      collection = CollectionCreator.call(parent_id: restricted_root(read: [archives]).noid)

      expect(described_class.call(resource: collection, actor: operator, incoming: { 'read' => [] })['read'])
        .to eq([])
    end

    it 'leaves a parentless root Community unconstrained' do
      community = CommunityCreator.call

      expect(described_class.call(resource: community, actor: operator,
                                  incoming: { 'read' => ['public'] })['read']).to eq(['public'])
    end

    it 'admits a read group the parent grants only as an edit group' do
      root = restricted_root(read: [marcom])
      root.edit_groups = [archives]
      collection = CollectionCreator.call(parent_id: Atlas.persister.save(resource: root).noid)

      result = described_class.call(resource: collection, actor: operator, incoming: { 'read' => [archives] })

      expect(result['read']).to eq([archives])
    end
  end

  # An edit grant reads too, so an edit grant wider than the parent is the
  # same leak as a read grant wider than the parent.
  describe 'containment of edit grants' do
    let(:collection) { CollectionCreator.call(parent_id: restricted_root(read: [archives]).noid) }

    def add_person(nuid, groups)
      User.create!(email: "#{nuid}@example.invalid", password: SecureRandom.hex(16), nuid: nuid, groups: groups)
    end

    def guard(incoming)
      described_class.call(resource: collection, actor: operator, incoming: incoming)
    end

    it 'refuses an added edit group the parent does not grant' do
      expect { guard('edit' => [marcom]) }
        .to raise_error(Exceptions::PermissionsError) { |e| expect(e.code).to eq(:visibility_exceeds_parent) }
    end

    it 'admits an edit group the parent grants' do
      expect(guard('edit' => [archives])['edit']).to eq([archives])
    end

    it 'admits the staff edit group, which every resource carries' do
      expect(guard('edit' => [Permissions::STAFF_EDIT_GROUP])['edit']).to eq([Permissions::STAFF_EDIT_GROUP])
    end

    it 'admits any edit group under a public parent' do
      public_child = CollectionCreator.call(parent_id: public_root.noid)

      expect(described_class.call(resource: public_child, actor: operator,
                                  incoming: { 'edit' => [marcom] })['edit']).to eq([marcom])
    end

    # Cerberus's narrowing cascade clamps read alone, and its form resends the
    # stored edit grants, so a check on the full list would trap the resource.
    it 'does not re-check an edit group the resource already holds' do
      collection.edit_groups = [marcom]
      Atlas.persister.save(resource: collection)

      expect(guard('edit' => [marcom])['edit']).to eq([marcom])
    end

    it 'admits a person whose provisioned groups meet the parent' do
      add_person('000000901', [archives])

      expect(guard('edit_users' => ['000000901'])['edit_users']).to eq(['000000901'])
    end

    it 'refuses a person whose provisioned groups miss the parent' do
      add_person('000000902', [marcom])

      expect { guard('edit_users' => ['000000902']) }.to raise_error(Exceptions::PermissionsError)
    end

    it 'refuses a NUID with no account, which has no groups to judge' do
      expect { guard('edit_users' => ['000000903']) }.to raise_error(Exceptions::PermissionsError)
    end

    it 'admits a person who already edits the parent' do
      parent = collection.parent
      parent.edit_users = ['000000904']
      Atlas.persister.save(resource: parent)

      expect(guard('edit_users' => ['000000904'])['edit_users']).to eq(['000000904'])
    end

    it 'admits the parent’s depositor' do
      child = CollectionCreator.call(parent_id: CollectionCreator.call(parent_id: collection.parent.noid,
                                                                       depositor: '000000905').noid)

      expect(described_class.call(resource: child, actor: operator,
                                  incoming: { 'edit_users' => ['000000905'] })['edit_users']).to eq(['000000905'])
    end
  end

  describe 'grant removal' do
    # Both groups granted read and edit. STAFF_EDIT_GROUP rides along on every
    # resource (the setter re-prepends it unconditionally), so edit assertions
    # below speak to archives/marcom only.
    let(:collection) do
      c = CollectionCreator.call(parent_id: public_root.noid)
      c.permissions = { read: ['public', archives], edit: [archives, marcom], edit_users: [] }
      Atlas.persister.save(resource: c)
    end

    it 'merges back a group the actor is not a member of' do
      actor  = build_user(role: :standard, groups: [marcom])
      result = described_class.call(resource: collection, actor: actor,
                                    incoming: { 'read' => ['public'], 'edit' => [marcom] })

      expect(result['read']).to contain_exactly('public', archives)
      expect(result['edit']).to include(archives, marcom)
    end

    it 'lets the actor remove a group they belong to' do
      actor  = build_user(role: :standard, groups: [archives])
      result = described_class.call(resource: collection, actor: actor,
                                    incoming: { 'read' => ['public'], 'edit' => [marcom] })

      expect(result['read']).to contain_exactly('public')
      expect(result['edit']).to     include(marcom)
      expect(result['edit']).not_to include(archives)
    end

    # `public` is a visibility token, not a group — nobody is a member of it, so
    # treating it like one would freeze a resource permanently open and take the
    # depositor's own visibility away from them.
    it 'always allows removing the public token' do
      actor  = build_user(role: :standard, groups: [archives])
      result = described_class.call(resource: collection, actor: actor,
                                    incoming: { 'read' => [], 'edit' => [archives, marcom] })

      expect(result['read']).to eq([])
    end

    it 'exempts an admin' do
      result = described_class.call(resource: collection, actor: build_user(role: :admin),
                                    incoming: { 'read' => ['public'], 'edit' => [] })

      expect(result['read']).to eq(['public'])
      expect(result['edit']).to eq([])
    end

    it 'exempts the devolved-admin tier' do
      actor  = build_user(role: :privileged, groups: [Permissions::ADMIN_GROUP])
      result = described_class.call(resource: collection, actor: actor,
                                    incoming: { 'read' => ['public'], 'edit' => [] })

      expect(result['edit']).to eq([])
    end

    it 'does not constrain additions' do
      actor  = build_user(role: :standard, groups: [archives, marcom])
      result = described_class.call(resource: collection, actor: actor,
                                    incoming: { 'read' => ['public', archives],
                                                'edit' => [archives, marcom, 'northeastern:drs:new'] })

      expect(result['edit']).to include('northeastern:drs:new')
    end

    # A group outside the parent's bound is already a leak; keeping it would
    # only keep the leak open.
    it 'lets any editor remove a group the parent no longer grants' do
      root = restricted_root(read: [archives])
      child = CollectionCreator.call(parent_id: root.noid)
      child.permissions = { read: [archives, marcom], edit: [archives, marcom] }
      child = Atlas.persister.save(resource: child)

      result = described_class.call(resource: child, actor: build_user(role: :standard, groups: [archives]),
                                    incoming: { 'read' => [archives], 'edit' => [archives] })

      expect(result['read']).to eq([archives])
      expect(result['edit']).not_to include(marcom)
    end

    # edit_users carries individual NUIDs, not groups; the rule is about group
    # membership and says nothing about them.
    it 'leaves edit_users alone' do
      c = CollectionCreator.call(parent_id: public_root.noid)
      c.permissions = { read: ['public'], edit: [], edit_users: ['000000999'] }
      c = Atlas.persister.save(resource: c)

      result = described_class.call(resource: c, actor: build_user(role: :standard),
                                    incoming: { 'read' => ['public'], 'edit' => [], 'edit_users' => [] })

      expect(result['edit_users']).to eq([])
    end
  end

  # depositor carries edit rights, and Permissions#permissions= writes any key
  # the payload carries, so an editor could otherwise claim or reassign
  # ownership through the ACL PATCH.
  describe 'ownership keys' do
    let(:collection) { CollectionCreator.call(parent_id: public_root.noid, depositor: '000000777') }

    it 'drops depositor and proxy_uploader from the payload' do
      result = described_class.call(resource: collection, actor: operator,
                                    incoming: { 'read' => ['public'], 'depositor' => 'system',
                                                'proxy_uploader' => '000000999' })

      expect(result.keys).to contain_exactly('read')
    end

    it 'leaves the stored ownership untouched when the result is written' do
      before = [collection.depositor, collection.proxy_uploader]
      collection.permissions = described_class.call(resource: collection, actor: operator,
                                                    incoming: { 'read' => ['public'], 'depositor' => 'system' })

      expect([collection.depositor, collection.proxy_uploader]).to eq(before)
    end
  end
end
