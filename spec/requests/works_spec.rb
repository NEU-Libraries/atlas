# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'Works', type: :request do
  let(:community)  { CommunityCreator.call }
  let(:collection) { CollectionCreator.call(parent_id: community.noid) }

  # The personal access token Hyperion signs in with: POST /nuid minted with
  # read_only, which reaches only READ_ONLY_TOKEN_ACTIONS.
  def read_only_headers(user)
    payload = Warden::JWTAuth::PayloadUserHelper.payload_for_user(user, :user).merge('aud' => nil)
    payload['read_only'] = true
    { 'Authorization' => "Bearer #{Warden::JWTAuth::TokenEncoder.new.call(payload)}" }
  end
  # Idempotency-Key replay scopes records to the guest user when no other
  # auth context is present; seed one so the rswag examples can persist
  # their setup IdempotencyKey rows.
  let!(:guest) do
    User.find_by(role: :guest) ||
      User.create!(email: 'guest@example.com', password: SecureRandom.hex(16), role: :guest)
  end

  after { Atlas.persister.wipe! }

  path '/works' do
    get 'List works' do
      tags 'Works'
      response_texts(
        '200' => 'One page of Works, narrowed by `in_progress` and `incomplete` when either is given.'
      )
      produces 'application/json'
      paginated
      description <<~DESC
        Paginated list of all works.

        Pass `?in_progress=true` to see only Works that Cerberus has not
        yet marked complete (operator-friendly "what's stuck?" view).
        Pass `?in_progress=false` to see only completed Works.

        Pass `?incomplete=true` for the other operator list: Works whose
        enrichment pipeline gave up after its retries (see
        `POST /works/{id}/incomplete`). The two filters are independent and
        combine, so `?in_progress=false&incomplete=true` reads as "finished,
        but degraded".

        Only an admin may call this; anyone else gets `403`.
      DESC
      parameter name: :in_progress, in: :query, type: :boolean, required: false,
                description: 'Filter by in_progress state. Omit for no filtering.'
      parameter name: :incomplete, in: :query, type: :boolean, required: false,
                description: 'Filter by incomplete state. Omit for no filtering.'

      # Each response below overrides only the filter it exercises. These
      # defaults keep the other one out of the query string.
      let(:in_progress) { nil }
      let(:incomplete)  { nil }

      # Both filters are blank here, which is also how a caller that builds the
      # query string from an unset variable spells "no filter" — it must list
      # every Work rather than silently matching none.
      response '200', 'works listed' do
        before { 2.times { WorkCreator.call(parent_id: collection.noid) } }
        schema '$ref' => '#/components/schemas/WorksIndex'
        run_test! do |response|
          expect(JSON.parse(response.body).fetch('works').size).to eq(2)
        end
      end

      response '200', 'in-progress works listed' do
        let(:in_progress) { true }
        before do
          # one in-progress (default), one completed
          WorkCreator.call(parent_id: collection.noid)
          w = WorkCreator.call(parent_id: collection.noid)
          w.in_progress = false
          Atlas.persister.save(resource: w)
        end
        schema '$ref' => '#/components/schemas/WorksIndex'
        run_test! do |response|
          works = JSON.parse(response.body).fetch('works')
          expect(works.size).to eq(1)
          expect(works.first['in_progress']).to be true
        end
      end

      response '200', 'completed works listed' do
        let(:in_progress) { false }
        before do
          WorkCreator.call(parent_id: collection.noid)
          w = WorkCreator.call(parent_id: collection.noid)
          w.in_progress = false
          Atlas.persister.save(resource: w)
        end
        schema '$ref' => '#/components/schemas/WorksIndex'
        run_test! do |response|
          works = JSON.parse(response.body).fetch('works')
          expect(works.size).to eq(1)
          expect(works.first['in_progress']).to be false
        end
      end

      response '200', 'incomplete works listed with their reason' do
        let(:incomplete) { true }
        before do
          WorkCreator.call(parent_id: collection.noid)
          w = WorkCreator.call(parent_id: collection.noid)
          w.incomplete        = true
          w.incomplete_reason = 'pdf_rendition_gave_up'
          Atlas.persister.save(resource: w)
        end
        schema '$ref' => '#/components/schemas/WorksIndex'
        run_test! do |response|
          works = JSON.parse(response.body).fetch('works')
          expect(works.size).to eq(1)
          expect(works.first['incomplete']).to be true
          expect(works.first['incomplete_reason']).to eq('pdf_rendition_gave_up')
        end
      end

      response '200', 'the two filters combine — finished but degraded' do
        let(:in_progress) { false }
        let(:incomplete)  { true }
        before do
          # Three Works, one per class: still depositing, finished and clean,
          # finished but degraded. Only the last matches both filters.
          WorkCreator.call(parent_id: collection.noid)
          clean = WorkCreator.call(parent_id: collection.noid)
          clean.in_progress = false
          Atlas.persister.save(resource: clean)
          degraded = WorkCreator.call(parent_id: collection.noid)
          degraded.in_progress       = false
          degraded.incomplete        = true
          degraded.incomplete_reason = 'media_rendition_gave_up'
          Atlas.persister.save(resource: degraded)
        end
        schema '$ref' => '#/components/schemas/WorksIndex'
        run_test! do |response|
          works = JSON.parse(response.body).fetch('works')
          expect(works.size).to eq(1)
          expect(works.first['incomplete_reason']).to eq('media_rendition_gave_up')
        end
      end
    end

    post 'Create a work' do
      tags 'Works'
      response_texts(
        '200' => 'The new Work, or the Work an earlier request with the same `Idempotency-Key` created.',
        '410' => 'The `Idempotency-Key` replays a create whose Work has since been tombstoned; the body is the ' \
                 'tombstone payload that `GET /works/{id}` returns.',
        '403' => 'The caller holds no edit rights on the parent Collection, sent a `handle` without being an ' \
                 'admin or delegated admin, or sent a `legacy_pid` without being an admin.',
        '404' => 'The `collection_id` is blank or names nothing.',
        '409' => 'Another Work, live or tombstoned, already holds the `handle`, or another resource holds the ' \
                 '`legacy_pid`.',
        '422' => 'The parent Collection is tombstoned, the `handle` is not `<prefix>/<suffix>`, or the ' \
                 '`legacy_pid` is not a v1 pid.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Creates a new Work as a child of the given Collection.

        The caller must hold edit rights on that Collection — a Grouper edit
        grant, or ownership of it (its `depositor`, which is what makes a
        deposit into one's own workspace work). Otherwise `403`.
        `collection_id` is required: a blank or unresolvable one is `404`.
        A tombstoned Collection refuses the create with `422
        tombstoned_parent`, after the edit-rights check.

        Idempotent on the optional `Idempotency-Key` header: a repeat
        request from the same caller with the same key returns the
        originally-created Work instead of creating a new one. If the
        underlying Work has since been tombstoned, the replay returns
        410 with the tombstone payload (same body shape as GET).

        Optional `depositor` is the NUID to stamp as the intellectual owner.
        A depositor holds edit rights, so below the admin and `:system` it
        may only be the caller's own NUID, the Collection's depositor (a
        proxy deposit) or the unowned NUID `000000099`; anything else is
        `403` and no Work is created.

        `handle` is for a Work that already owns a registered handle, such as
        a migrated v1 record. Only an admin or a delegated admin may send
        it; anyone else gets `403` and no Work is created. Atlas strips a
        resolver host, records the bare handle as supplied, and never mints
        or re-points it, so `POST /works/{id}/complete` registers nothing.
        Atlas does not contact the handle server to check it. A value that
        is not `<prefix>/<suffix>` is `422 invalid_handle`; a handle another
        Work holds is `409 handle_taken`. There is no way to change it
        after the create.

        `legacy_pid` is the v1 pid a migrated Work came from, such as
        `neu:1234`. Only an admin may send it. A value that is not a v1 pid is
        `422 invalid_legacy_pid`. A pid any resource holds, live or
        tombstoned, is `409 legacy_pid_taken`, and the body's `resource_id`
        names the holder. There is no way to change it after the create.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          collection_id: { type: :string, description: 'NOID of the parent Collection' },
          depositor:     { type: :string, description: 'NUID to stamp as the Work depositor (optional) — limited below the admin, see above' },
          handle:        { type: :string, example: '2047/d20001234',
                           description: 'A handle the Work already owns. Admin and delegated admin only.' },
          legacy_pid:    { type: :string, example: 'neu:1234',
                           description: 'The v1 pid the Work migrated from. Admin only.' }
        },
        required:   %w[collection_id]
      }
      parameter name: :'Idempotency-Key', in: :header, type: :string, required: false,
                description: 'Client-supplied UUID; repeats return the existing resource.'

      response '200', 'work created' do
        let(:body) { { collection_id: collection.noid } }
        let(:'Idempotency-Key') { nil }
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      response '200', 'idempotent replay returns existing work' do
        let(:body) { { collection_id: collection.noid } }
        let(:idempotency_key) { SecureRandom.uuid }
        let(:'Idempotency-Key') { idempotency_key }
        let!(:existing) do
          w = WorkCreator.call(parent_id: collection.noid)
          IdempotencyKey.create!(user: User.find_by(nuid: '000000004'), key: idempotency_key,
                                 resource_type: 'Work', resource_noid: w.noid)
          w
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('work', 'id')).to eq(existing.noid)
        end
      end

      response '410', 'idempotent replay on a tombstoned work' do
        let(:body) { { collection_id: collection.noid } }
        let(:idempotency_key) { SecureRandom.uuid }
        let(:'Idempotency-Key') { idempotency_key }
        let!(:existing) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.tombstoned = true
          w = Atlas.persister.save(resource: w)
          IdempotencyKey.create!(user: User.find_by(nuid: '000000004'), key: idempotency_key,
                                 resource_type: 'Work', resource_noid: w.noid)
          w
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      response '403', 'caller holds no edit rights on the parent Collection' do
        let!(:outsider) do
          User.create!(email: 'outsider-work@example.invalid', password: SecureRandom.hex(16),
                       nuid: '009999997', name: 'Outsider, Ola', role: :standard,
                       groups: ['northeastern:drs:library:dsg_students'])
        end
        let(:body)              { { collection_id: collection.noid } }
        let(:'Idempotency-Key') { nil }
        let(:Authorization)     { "Bearer #{DefaultAuthHeaders.assertion_for('009999997')}" }
        run_test!
      end

      response '200', 'work created with a handle it already owns' do
        let(:body)              { { collection_id: collection.noid, handle: 'https://hdl.handle.net/2047/d20001234' } }
        let(:'Idempotency-Key') { nil }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          work = Work.find(response.parsed_body.dig('work', 'id'))
          expect(response.parsed_body.dig('work', 'handle')).to eq('2047/d20001234')
          expect(work.handle_source).to eq('supplied')
        end
      end

      response '200', 'a delegated admin may supply a handle' do
        let!(:delegate) do
          User.create!(email: 'delegate-handle@example.invalid', password: SecureRandom.hex(16),
                       nuid: '000000043', name: 'Delegate, Handle', role: :privileged,
                       groups: [Permissions::ADMIN_GROUP, Permissions::STAFF_EDIT_GROUP])
        end
        let(:body)              { { collection_id: collection.noid, handle: '2047/d20001235' } }
        let(:'Idempotency-Key') { nil }
        let(:Authorization)     { "Bearer #{DefaultAuthHeaders.assertion_for('000000043')}" }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(response.parsed_body.dig('work', 'handle')).to eq('2047/d20001235')
        end
      end

      response '200', 'an idempotent replay ignores a handle and returns the original work unchanged' do
        let(:body) { { collection_id: collection.noid, handle: '2047/d20001236' } }
        let(:idempotency_key) { SecureRandom.uuid }
        let(:'Idempotency-Key') { idempotency_key }
        let!(:existing) do
          w = WorkCreator.call(parent_id: collection.noid)
          IdempotencyKey.create!(user: User.find_by(nuid: '000000004'), key: idempotency_key,
                                 resource_type: 'Work', resource_noid: w.noid)
          w
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(response.parsed_body.dig('work', 'id')).to eq(existing.noid)
          expect(Work.find(existing.id).handle).to be_nil
        end
      end

      # The caller can create Works here, so the 403 is the handle gate's alone.
      response '403', 'a handle from a caller who is not an admin or delegated admin' do
        let!(:staff) do
          User.create!(email: 'staff-handle@example.invalid', password: SecureRandom.hex(16),
                       nuid: '009999996', name: 'Staff, Handle', role: :standard,
                       groups: [Permissions::STAFF_EDIT_GROUP])
        end
        let(:body)              { { collection_id: collection.noid, handle: '2047/d20001237' } }
        let(:'Idempotency-Key') { nil }
        let(:Authorization)     { "Bearer #{DefaultAuthHeaders.assertion_for('009999996')}" }
        run_test! do |response|
          expect(response.parsed_body['action']).to eq('supply_handle')
          expect(collection.children.grep(Work)).to be_empty
        end
      end

      response '409', 'another work already holds the handle' do
        let(:body)              { { collection_id: collection.noid, handle: '2047/d20001238' } }
        let(:'Idempotency-Key') { nil }
        before { WorkCreator.call(parent_id: collection.noid, handle: '2047/d20001238') }
        run_test! do |response|
          expect(response.parsed_body['error']).to eq('handle_taken')
          expect(collection.children.grep(Work).size).to eq(1)
        end
      end

      response '422', 'the handle is not <prefix>/<suffix>' do
        let(:body)              { { collection_id: collection.noid, handle: 'd20001239' } }
        let(:'Idempotency-Key') { nil }
        run_test! do |response|
          expect(response.parsed_body['error']).to eq('invalid_handle')
          expect(collection.children.grep(Work)).to be_empty
        end
      end

      response '200', 'work created with the v1 pid it migrated from' do
        let(:body)              { { collection_id: collection.noid, legacy_pid: 'neu:1234' } }
        let(:'Idempotency-Key') { nil }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(response.parsed_body.dig('work', 'legacy_pid')).to eq('neu:1234')
        end
      end

      # A delegated admin may supply a handle, but not a pid.
      response '403', 'a legacy_pid from a caller who is not an admin' do
        let!(:delegate) do
          User.create!(email: 'delegate-pid@example.invalid', password: SecureRandom.hex(16),
                       nuid: '000000044', name: 'Delegate, Pid', role: :privileged,
                       groups: [Permissions::ADMIN_GROUP, Permissions::STAFF_EDIT_GROUP])
        end
        let(:body)              { { collection_id: collection.noid, legacy_pid: 'neu:1235' } }
        let(:'Idempotency-Key') { nil }
        let(:Authorization)     { "Bearer #{DefaultAuthHeaders.assertion_for('000000044')}" }
        run_test! do |response|
          expect(response.parsed_body['action']).to eq('supply_legacy_pid')
          expect(collection.children.grep(Work)).to be_empty
        end
      end

      response '409', 'another resource already holds the legacy_pid' do
        let(:body)              { { collection_id: collection.noid, legacy_pid: 'neu:1236' } }
        let(:'Idempotency-Key') { nil }
        let!(:holder)           { CommunityCreator.call(legacy_pid: 'neu:1236') }
        schema '$ref' => '#/components/schemas/LegacyPidRefusal'
        run_test! do |response|
          expect(response.parsed_body).to include('error' => 'legacy_pid_taken', 'resource_id' => holder.noid)
          expect(collection.children.grep(Work)).to be_empty
        end
      end

      response '422', 'the legacy_pid is not a v1 pid' do
        let(:body)              { { collection_id: collection.noid, legacy_pid: '1237' } }
        let(:'Idempotency-Key') { nil }
        schema '$ref' => '#/components/schemas/LegacyPidRefusal'
        run_test! do |response|
          expect(response.parsed_body).to include('error' => 'invalid_legacy_pid', 'resource_id' => nil)
        end
      end

      response '404', 'collection_id missing or unresolvable' do
        let(:body)              { { collection_id: '' } }
        let(:'Idempotency-Key') { nil }
        run_test!
      end

      response '422', 'the parent Collection is tombstoned' do
        let(:body)              { { collection_id: collection.noid } }
        let(:'Idempotency-Key') { nil }
        before do
          collection.tombstone(by: '000000004')
          Atlas.persister.save(resource: collection)
        end
        run_test! do |response|
          expect(response.parsed_body['code']).to eq('tombstoned_parent')
          expect(collection.children.grep(Work)).to be_empty
        end
      end
    end
  end

  path '/works/{id}' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'Retrieve a work' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with its ancestors root-first, its depositor and proxy uploader, and its thumbnails.',
        '410' => 'The Work is tombstoned or purged. An admin or delegated admin gets the full record of a tombstoned ' \
                 'Work, everyone else a stub.'
      )
      produces 'application/json'
      description <<~DESC
        Returns a Work's record: its title and description, its ancestors, its
        thumbnails and its state. List its files with `GET /works/{id}/assets`.

        A tombstoned Work answers `410`: an admin or delegated admin gets the full
        record, and everyone else gets a stub. A purged NOID answers `410` with a
        stub that names the Work as purged, to every caller.
      DESC

      response '200', 'work found' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      tombstoned_record_responses(full: 'Work', withheld: 'WorkTombstone', purged: true) do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'depositor and proxy_uploader project onto the Work JSON' do
        let(:work) do
          WorkCreator.call(
            parent_id:      collection.noid,
            proxy_uploader: '000000002', # librarian on the keyboard
            depositor:      '900000001', # named faculty depositor
            actor_nuid:     '000000002'
          )
        end
        let(:id) { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          body = JSON.parse(response.body).fetch('work')
          expect(body['depositor']).to      eq('900000001')
          expect(body['proxy_uploader']).to eq('000000002')
        end
      end

      response '200', 'all three thumbnail tiers project onto the Work JSON when Delegates exist' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          DelegateCreator.call(resource_id: work.id, use: Role.thumbnail_image.name,    uri: 'https://iiif.example/85.jpg')
          DelegateCreator.call(resource_id: work.id, use: Role.thumbnail_image_2x.name, uri: 'https://iiif.example/170.jpg')
          DelegateCreator.call(resource_id: work.id, use: Role.preview_image.name,      uri: 'https://iiif.example/500.jpg')
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          body = JSON.parse(response.body).fetch('work')
          expect(body['thumbnail']).to    eq('https://iiif.example/85.jpg')
          expect(body['thumbnail_2x']).to eq('https://iiif.example/170.jpg')
          expect(body['preview']).to      eq('https://iiif.example/500.jpg')
        end
      end

      response '200', 'ancestors carry each ancestor noid, klass and title (root-first)' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          set_mods_primary_title!(community,  'Root Community')
          set_mods_primary_title!(collection, 'Parent Collection')
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          chain = JSON.parse(response.body).fetch('work').fetch('ancestors')
          expect(chain).to eq([
                                { 'noid' => community.noid, 'klass' => 'Community', 'title' => 'Root Community',
                                  'system_container' => false, 'personal_root' => false },
                                { 'noid' => collection.noid, 'klass' => 'Collection', 'title' => 'Parent Collection',
                                  'system_container' => false, 'personal_root' => false }
                              ])
        end
      end

      response '200', 'ancestors flag the People Community and the personal root' do
        let(:root)      { PersonalRootCreator.call(nuid: '001234567') }
        let(:workspace) { CollectionCreator.call(parent_id: root.noid) }
        let(:work)      { WorkCreator.call(parent_id: workspace.noid) }
        let(:id)        { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          chain = JSON.parse(response.body).fetch('work').fetch('ancestors')
          flags = chain.map { |a| a.values_at('title', 'system_container', 'personal_root') }
          expect(flags).to eq([
                                ['People',        true,  false],
                                ['Personal Root', false, true],
                                ['',              false, false]
                              ])
        end
      end
    end
  end

  path '/works/{id}/mods' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'Retrieve MODS metadata for a work' do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s descriptive metadata: the JSON access copy by default, MODS XML with `.xml`, or the ' \
                 'rendered display with `.html`.',
        '410' => 'The Work is tombstoned, so its metadata is withheld from everyone but admins and delegated admins.'
      )
      produces 'application/xml', 'application/json'
      description <<~DESC
        Returns the Work's descriptive metadata. By default the body is the
        JSON access copy, the `WorkMods` schema. Append `.xml`
        (`/works/{id}/mods.xml`) for the MODS XML, which is the preservation
        copy, or `.html` for the rendered display. The `Accept` header does
        not change the format.

        The HTML form marks each browse candidate with `data-browse-axis`
        (the MODS-side axis, never a Solr field name), `data-browse-value`
        (the exact indexed string, which is not always the rendered text) and
        `data-browse-authority` (the vocabulary the term came from, absent
        when the record declares none). A consumer turns a marked value into
        a search link; which axes it links is its own policy.
      DESC

      # No `schema` here: rswag applies one schema to every media type an
      # operation produces, so declaring it would document the XML body as
      # JSON. spec/requests/works_mods_json_spec.rb validates the JSON body
      # against the same registered WorkMods entry instead.

      response '200', 'mods returned' do
        json_schema :WorkMods
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:Accept) { 'application/xml' }
        run_test!
      end

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end
    end
  end

  path '/works/{id}/citation' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'Cite a work' do
      tags 'Works'
      response_texts(
        '200' => 'The Work as a CSL-JSON item. Facts the record does not give are left out.',
        '410' => 'The Work is tombstoned, so its citation is withheld from everyone but admins and delegated admins.'
      )
      produces 'application/json'
      description <<~DESC
        The Work's citation as a CSL-JSON item (Citation Style Language), which
        reference managers and citation formatters read directly: pass it to a
        CSL processor for APA, Chicago or any other style. Built from the
        descriptive metadata. Creators and the year follow the same rules as
        search's `creators` and `year`. A fact the record does not give is left
        out rather than sent as null.
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'citation from the full MODS fixture' do
        json_schema :Citation
        let(:id) do
          cited = WorkCreator.call(parent_id: collection.noid)
          Work.find(cited.noid).mods_xml = file_fixture('work-mods.xml').read
          cited.noid
        end
        run_test! do |response|
          body = response.parsed_body
          expect(body['id']).to eq(id)
          expect(body['type']).to eq('song')
          expect(body['title']).to start_with("What's New")
          expect(body['author']).to all(include('literal'))
          expect(body['issued']).to eq('date-parts' => [[2017, 9, 19]])
          expect(body['keyword']).to include('Emergency management')
        end
      end

      response '200', 'a template Work gives only what it holds' do
        json_schema :Citation
        let(:id) { WorkCreator.call(parent_id: collection.noid).noid }
        run_test! do |response|
          expect(response.parsed_body.keys).to include('id', 'type', 'title')
          expect(response.parsed_body).not_to have_key('issued')
        end
      end
    end
  end

  path '/works/{id}/mets' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'Retrieve METS structural metadata for a work' do
      tags 'Works'
      response_texts(
        '410' => 'The Work is tombstoned, so its METS is withheld from everyone but admins and delegated admins.',
        '200' => 'The Work\'s METS structural metadata, with its page order under `mets.pages`.',
        '404' => 'The Work has never been completed, so it has no METS yet.'
      )
      produces 'application/json'
      description <<~DESC
        JSON projection of the Work-level structural (METS) metadata. The
        physical structMap records page order (surfaced under mets.pages);
        it is built when the Work is completed (POST /works/:id/complete)
        and rebuilt eagerly on page changes thereafter. 404 for Works that
        have never been completed.
      DESC

      withheld_by_tombstone do
        let(:id) do
          work = public_work!
          WorkMETSRebuilder.call(work: work)
          tombstoned!(Work.find(work.noid)).noid
        end
      end

      # Never completed, so it has no METS: the tombstone still answers first.
      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'work mets returned' do
        json_schema :WorkMets
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 1)
          WorkMETSRebuilder.call(work: work)
        end
        run_test! do |response|
          pages = JSON.parse(response.body).dig('work', 'mets', 'pages')
          expect(pages.pluck('order')).to eq([1])
        end
      end

      response '404', 'work never completed — no METS yet' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        run_test!
      end
    end
  end

  path '/works/{id}/assets' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'List downloadable assets attached to a work' do
      tags 'Works'
      response_texts(
        '410' => 'The Work is tombstoned, so its assets are withheld from everyone but admins and delegated admins.',
        '200' => 'The Work\'s downloadable Blobs and Delegates, each with its `kind` and its effective `gated` and ' \
                 '`permission`; thumbnails are left out.'
      )
      produces 'application/json'
      description <<~DESC
        Returns a polymorphic array of downloadable assets attached to the
        Work: held binaries (Blob entries with size + original_filename)
        and external pointer-only derivatives (Delegate entries with
        use + uri, e.g. IIIF-served sized image variants). Thumbnails and the
        descriptive-metadata files are left out.

        Each element names its model in `kind`, `Blob` or `Delegate`. Match on
        `kind`, not on whether `uri` is present: an embargo answers `uri: null`
        for a gated Delegate.

        A tombstoned Work answers `410 tombstoned` to everyone but admins and
        delegated admins, as do `/file_sets` and `/file_revisions`.
      DESC

      response '410', 'work tombstoned', default_auth: false do
        let(:community) { public_community! }
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          w.tombstone(by: '000000004')
          Atlas.persister.save(resource: w)
        end
        let(:id) { work.noid }
        before { signed_auth_headers(nil) }
        schema '$ref' => '#/components/schemas/Tombstoned'
        run_test! do |response|
          expect(JSON.parse(response.body)).to include('error' => 'tombstoned', 'tombstoned_resource_id' => work.noid)
        end
      end

      response '200', 'assets listed' do
        let(:work)     { WorkCreator.call(parent_id: collection.noid) }
        let(:id)       { work.noid }
        let(:file_set) { FileSetCreator.call(work_id: work.noid, classification: Classification.image) }
        before do
          BlobCreator.call(path:              Rails.root.join('spec/fixtures/files/example.png').to_s,
                           file_set_id:       file_set.noid,
                           original_filename: 'page1.png')
        end
        schema '$ref' => '#/components/schemas/WorkAssets'
        run_test! do |response|
          blob = JSON.parse(response.body).find { |a| a['original_filename'] == 'page1.png' }
          # Labeled, consumer-facing name: <Label#prefix><noid>.<ext> —
          # distinct from the deposited original_filename.
          expect(blob['filename']).to match(/\.png\z/)
          expect(blob).to include('kind' => 'Blob', 'file_set' => file_set.noid)
        end
      end

      response '200', 'thumbnail Delegate is excluded; non-thumbnail Delegate is included' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          DelegateCreator.call(
            resource_id: work.id,
            use:         Role.thumbnail_image.name,
            uri:         'https://iiif.example/thumb.jpg'
          )
          # Sized derivative — Role.downloadable? returns true since it's
          # not in the blocklist. Acts as a stand-in for a future
          # small/medium/large_image role.
          DelegateCreator.call(
            resource_id: work.id,
            use:         Role.service_file.name,
            uri:         'https://iiif.example/service.jpg'
          )
        end
        schema '$ref' => '#/components/schemas/WorkAssets'
        run_test! do |response|
          assets = JSON.parse(response.body)
          uses = assets.pluck('use').compact
          expect(uses).to include(Role.service_file.name)
          expect(uses).not_to include(Role.thumbnail_image.name)
          # `role` is the stable token Cerberus matches on — the Role key, not
          # the human `use` label. Its serialization is decoupled from wording.
          service = assets.find { |a| a['use'] == Role.service_file.name }
          expect(service).to include('kind' => 'Delegate', 'role' => 'service_file')
        end
      end

      response '200', 'per-tier gate (gated / permission) surfaces on Delegate entries' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id) { work.noid }
        before do
          DelegateCreator.call(resource_id: work.id, use: Role.small_image.name, uri: 'https://iiif.example/small.jpg')
          DelegateCreator.call(resource_id: work.id, use: Role.large_image.name, uri: 'https://iiif.example/large.jpg')
          DerivativePermissionsUpdater.call(work: Work.find(work.noid), policy: { large: ['northeastern:drs:x:archives'] })
        end
        schema '$ref' => '#/components/schemas/WorkAssets'
        run_test! do |response|
          by_use = JSON.parse(response.body).index_by { |a| a['use'] }
          expect(by_use[Role.small_image.name]).to include('gated' => false, 'permission' => ['public'])
          # `large` gated to a group; the default request principal is admin, so
          # the group list is disclosed (it is withheld only from guests).
          expect(by_use[Role.large_image.name]).to include('gated'      => true,
                                                           'permission' => ['northeastern:drs:x:archives'])
        end
      end

      response '200', 'the gate also surfaces on held Blob entries (original / pdf)' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id)       { work.noid }
        let(:file_set) { FileSetCreator.call(work_id: work.noid, classification: Classification.image) }
        before do
          # An image original Blob is the `original` tier; gate it to a group.
          BlobCreator.call(path:              Rails.root.join('spec/fixtures/files/example.png').to_s,
                           file_set_id:       file_set.noid,
                           original_filename: 'original.png')
          DerivativePermissionsUpdater.call(work: Work.find(work.noid), policy: { original: ['northeastern:drs:x:archives'] })
        end
        schema '$ref' => '#/components/schemas/WorkAssets'
        run_test! do |response|
          original = JSON.parse(response.body).find { |a| a['original_filename'] == 'original.png' }
          expect(original).to include('gated' => true, 'permission' => ['northeastern:drs:x:archives'])
        end
      end
    end
  end

  path '/works/{id}/tombstoned_assets' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get "List the assets of a work's tombstoned FileSets" do
      tags 'Works'
      response_texts(
        '200' => 'The assets of the Work\'s tombstoned FileSets, each with its `file_set`, `tombstoned_at` and ' \
                 '`tombstoned_by`.',
        '404' => 'No Work has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        The assets of the Work's tombstoned FileSets, which `/works/{id}/assets`
        and `/works/{id}/file_sets` drop. Each entry has the `/assets` shape,
        including `file_set` — the id `POST /resources/{id}/restore` takes —
        plus that FileSet's `tombstoned_at` and `tombstoned_by`.

        Admin and devolved-admin tiers only, the tiers that may tombstone and
        restore a FileSet. Anyone else gets 403, including a user with edit
        rights on the Work. Not response-cached.

        Only an admin or a delegated admin may call this; anyone else gets
        `403`.
      DESC

      response '200', 'tombstoned assets listed' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:fixture)    { Rails.root.join('spec/fixtures/files/example.bin').to_s }
        let(:tombstoned) { BlobCreator.call(work_id: work.noid, original_filename: 'es.vtt', path: fixture) }
        let(:live)       { BlobCreator.call(work_id: work.noid, original_filename: 'live.bin', path: fixture) }
        before do
          live
          file_set = tombstoned.parent
          file_set.tombstone(by: '000000004')
          Atlas.persister.save(resource: file_set)
        end
        schema '$ref' => '#/components/schemas/TombstonedAssets'
        run_test! do |response|
          entries = JSON.parse(response.body)
          expect(entries.pluck('noid')).to eq([tombstoned.noid])
          expect(entries.first).to include('file_set' => tombstoned.parent.noid, 'tombstoned_by' => '000000004')
          expect(entries.first['tombstoned_at']).to be_present
        end
      end

      response '404', 'work not found' do
        let(:id) { 'doesnotexist' }
        run_test!
      end
    end
  end

  # Plain (non-rswag) coverage of who may read the tombstoned listing.
  describe 'GET /works/:id/tombstoned_assets tiers', type: :request do
    let(:work)    { WorkCreator.call(parent_id: collection.noid) }
    let(:fixture) { Rails.root.join('spec/fixtures/files/example.bin').to_s }
    let(:blob)    { BlobCreator.call(work_id: work.noid, original_filename: 'a.bin', path: fixture) }
    let!(:delegate) do
      User.create!(email: 'delegate-tombstoned@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000054', name: 'Williams, Delegate', role: :privileged,
                   groups: [Permissions::ADMIN_GROUP])
    end
    let!(:standard) do
      User.create!(email: 'standard-tombstoned@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000055', name: 'Roe, Sam', role: :standard, groups: [])
    end

    it 'lists a FileSet the delegate tombstoned, and drops it again on restore' do
      post "/resources/#{blob.parent.noid}/tombstone", headers: signed_auth_headers(delegate.nuid)
      get "/works/#{work.noid}/tombstoned_assets", headers: signed_auth_headers(delegate.nuid)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.pluck('file_set')).to eq([blob.parent.noid])
      expect(response.parsed_body.first['tombstoned_by']).to eq(delegate.nuid)

      post "/resources/#{blob.parent.noid}/restore", headers: signed_auth_headers(delegate.nuid)
      get "/works/#{work.noid}/tombstoned_assets", headers: signed_auth_headers(delegate.nuid)
      expect(response.parsed_body).to eq([])
    end

    it 'refuses a standard user with 403, even one who can edit the Work' do
      work.edit_users = [standard.nuid]
      Atlas.persister.save(resource: work)

      get "/works/#{work.noid}/tombstoned_assets", headers: signed_auth_headers(standard.nuid)
      expect(response).to have_http_status(:forbidden)
    end

    it "lists them for an admin's and a delegated admin's read-only token" do
      post "/resources/#{blob.parent.noid}/tombstone", headers: signed_auth_headers(delegate.nuid)

      [User.find_by!(nuid: DefaultAuthHeaders::ADMIN_NUID), delegate].each do |user|
        get "/works/#{work.noid}/tombstoned_assets", headers: read_only_headers(user)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.pluck('file_set')).to eq([blob.parent.noid])
      end
    end

    it "refuses a standard user's read-only token on the tier gate, not the token" do
      get "/works/#{work.noid}/tombstoned_assets", headers: read_only_headers(standard)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include('action' => 'read_tombstoned')
      expect(response.parsed_body['error']).not_to match(/read-only token/)
    end

    it 'leaves the metadata FileSet out even if it is tombstoned' do
      metadata = work.children.find { |fs| Classification.metadata?(fs.type) }
      metadata.tombstone(by: delegate.nuid)
      Atlas.persister.save(resource: metadata)

      get "/works/#{work.noid}/tombstoned_assets", headers: signed_auth_headers(delegate.nuid)
      expect(response.parsed_body).to eq([])
    end
  end

  path '/works/{id}/file_revisions' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get "List the revision dates of a work's replaced files" do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s replaced Blobs, each with its revisions newest first; an empty array when no file was ever ' \
                 'replaced.',
        '404' => 'No Work has that NOID.',
        '410' => 'The Work is tombstoned, so its files are withheld from everyone but admins and delegated admins.'
      )
      produces 'application/json'
      description <<~DESC
        One entry per Blob on the Work that has been replaced at least once,
        each listing its content revisions newest first. A revision carries
        only its `revision` ordinal and its `created` date. The Blobs are the
        ones `/works/{id}/assets` lists, so tombstoned files stay out.

        Gated by `:read` on the Work, so anyone who can read the Work can read
        this. The attributed history, with actor, digest, size and filename,
        is `GET /files/{id}/versions` and stays admin-gated.

        A Work whose files were never replaced answers `[]`.
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'replaced files listed' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:blob) do
          BlobCreator.call(work_id: work.noid, original_filename: 'a.bin',
                           path:    Rails.root.join('spec/fixtures/files/example.bin').to_s)
        end
        before do
          BlobRevisionAppender.call(blob:        blob,
                                    source_path: Rails.root.join('spec/fixtures/files/example.png').to_s,
                                    name:        'a.png')
          BlobCreator.call(work_id: work.noid, original_filename: 'never-replaced.bin',
                           path:    Rails.root.join('spec/fixtures/files/example.bin').to_s)
        end
        schema '$ref' => '#/components/schemas/WorkFileRevisions'
        run_test! do |response|
          entries = response.parsed_body
          expect(entries.pluck('blob_id')).to eq([blob.noid])
          expect(entries.first['revisions'].pluck('revision')).to eq([2, 1])
        end
      end

      response '200', 'no file was ever replaced' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          BlobCreator.call(work_id: work.noid, original_filename: 'a.bin',
                           path:    Rails.root.join('spec/fixtures/files/example.bin').to_s)
        end
        schema '$ref' => '#/components/schemas/WorkFileRevisions'
        run_test! do |response|
          expect(response.parsed_body).to eq([])
        end
      end

      response '404', 'work not found' do
        let(:id) { 'nonexistent' }
        run_test!
      end
    end
  end

  # Plain (non-rswag) coverage of who may read the revision dates, and of the
  # files the listing leaves out.
  describe 'GET /works/:id/file_revisions gate and scope', type: :request, default_auth: false do
    let(:community)  { public_community! }
    let(:fixture)    { Rails.root.join('spec/fixtures/files/example.bin').to_s }
    let(:replacement) { Rails.root.join('spec/fixtures/files/example.png').to_s }

    def work_with_replaced_file(visibility)
      work = WorkCreator.call(parent_id: collection.noid)
      work.public_send(visibility)
      work = Atlas.persister.save(resource: work)
      blob = BlobCreator.call(work_id: work.noid, original_filename: 'a.bin', path: fixture)
      BlobRevisionAppender.call(blob: blob, source_path: replacement, name: 'a.png')
      [work, blob]
    end

    it 'serves a guest the dates of a public Work, and nothing that attributes them' do
      work, blob = work_with_replaced_file(:publicize)

      get "/works/#{work.noid}/file_revisions"
      expect(response).to have_http_status(:ok)
      entry = response.parsed_body.sole
      expect(entry['blob_id']).to eq(blob.noid)
      expect(entry['revisions']).to all(match('revision' => Integer, 'created' => String))
      expect(entry['revisions'].map(&:keys)).to all(contain_exactly('revision', 'created'))
    end

    it 'refuses a guest a private Work with 403' do
      work, = work_with_replaced_file(:privatize)

      get "/works/#{work.noid}/file_revisions"
      expect(response).to have_http_status(:forbidden)
    end

    it 'leaves out a replaced file whose FileSet is tombstoned' do
      work, blob = work_with_replaced_file(:publicize)
      file_set = blob.parent
      file_set.tombstone(by: DefaultAuthHeaders::ADMIN_NUID)
      Atlas.persister.save(resource: file_set)

      get "/works/#{work.noid}/file_revisions"
      expect(response.parsed_body).to eq([])
    end
  end

  path '/works/{id}/health_check' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get "Grade a work's health green, yellow or red" do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s health grade, its findings and its fixity summary.',
        '404' => 'No Work has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Whether the Work is viable, needs repair, or has lost bytes. `green` is
        viable; `yellow` is broken or degraded with nothing lost, so it can be
        repaired in place; `red` has bytes missing or corrupt, so it needs a
        restore or a re-deposit. Each finding names its `severity` (`advisory`,
        `repairable`, `fatal`), a machine-readable `code`, and the NOID of the
        object it is about. The codes are an open vocabulary: show an unknown
        one rather than failing on it.

        The check reads Postgres, Solr and the Work's OCFL objects on disk. It
        never re-hashes the bytes, so `fixity_checked` is always false; fixity
        is the job of `atlas:health:work FIXITY=1` and `bin/ocfl-health`.

        `fixity` summarizes the checks a checker recorded through
        `POST /fixity_checks` over the objects the Work reaches. A Work is only
        as verified as its least recently checked object, so `last_checked_at`
        is the oldest of their latest checks, and null while any object has
        never been checked. `result` is the worst outcome recorded, or null
        when none has been.

        Admin and devolved-admin tiers only. Anyone else gets 403, including a
        user with edit rights on the Work. Not response-cached.

        Only an admin or a delegated admin may call this; anyone else gets
        `403`.
      DESC

      response '200', 'health graded' do
        let(:id) { WorkCreator.call(parent_id: collection.noid).noid }
        schema '$ref' => '#/components/schemas/WorkHealthCheck'
        run_test! do |response|
          body = JSON.parse(response.body)
          expect(body).to include('noid' => id, 'fixity_checked' => false)
          expect(body['fixity']).to include('last_checked_at' => nil, 'result' => nil,
                                            'never_checked' => body['fixity']['objects'])
          # A Work with no content file and no depositor is repairable.
          expect(body['grade']).to eq('yellow')
          expect(body['findings'].pluck('code')).to include('no_content', 'no_depositor')
        end
      end

      response '404', 'work not found' do
        let(:id) { 'doesnotexist' }
        run_test!
      end
    end
  end

  # Plain (non-rswag) coverage of who may read the grade.
  describe 'GET /works/:id/health_check tiers', type: :request do
    let(:work) do
      WorkCreator.call(parent_id: collection.noid, depositor: '000000057',
                       mods_xml: Rails.root.join('spec/fixtures/files/work-mods.xml').read)
    end
    let!(:delegate) do
      User.create!(email: 'delegate-health@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000056', name: 'Health, Delegate', role: :privileged,
                   groups: [Permissions::ADMIN_GROUP])
    end
    let!(:standard) do
      User.create!(email: 'standard-health@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000057', name: 'Health, Depositor', role: :standard, groups: [])
    end

    before do
      BlobCreator.call(work_id: work.noid, original_filename: 'a.bin',
                       path: Rails.root.join('spec/fixtures/files/example.bin').to_s)
    end

    it 'grades a whole Work green for the devolved-admin tier' do
      get "/works/#{work.noid}/health_check", headers: signed_auth_headers(delegate.nuid)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['grade']).to eq('green')
    end

    it 'refuses the depositor with 403, though they can edit the Work' do
      get "/works/#{work.noid}/health_check", headers: signed_auth_headers(standard.nuid)

      expect(response).to have_http_status(:forbidden)
    end

    it 'refuses a guest with 403' do
      get "/works/#{work.noid}/health_check", headers: { 'Authorization' => '' }

      expect(response).to have_http_status(:forbidden)
    end

    it "grades a Work for an admin's and a delegated admin's read-only token" do
      [User.find_by!(nuid: DefaultAuthHeaders::ADMIN_NUID), delegate].each do |user|
        get "/works/#{work.noid}/health_check", headers: read_only_headers(user)

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body['grade']).to eq('green')
      end
    end

    it "refuses a standard user's read-only token on the tier gate, not the token" do
      get "/works/#{work.noid}/health_check", headers: read_only_headers(standard)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include('action' => 'read_health')
      expect(response.parsed_body['error']).not_to match(/read-only token/)
    end

    # The same allowlist is the maintenance floor, and a window is when an
    # admin most wants the grade.
    it 'answers during a maintenance window' do
      MaintenanceMode.open!(source: 'operator')
      MaintenanceMode::Cache.reset

      get "/works/#{work.noid}/health_check", headers: signed_auth_headers(delegate.nuid)

      expect(response).to have_http_status(:ok)
    ensure
      MaintenanceMode.delete_all
      MaintenanceMode::Cache.reset
    end
  end

  path '/works/{id}/file_sets' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get "List a work's page FileSets in order" do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s page FileSets in order, each with its downloadable assets nested under it.',
        '404' => 'No Work has that NOID.',
        '410' => 'The Work is tombstoned, so its files are withheld from everyone but admins and delegated admins.'
      )
      produces 'application/json'
      description <<~DESC
        Ordered page listing for multipage Works: one entry per page-bearing
        FileSet (descriptive/structural-metadata and derivative FileSets are
        excluded), sorted position ASC with unordered (null) FileSets last,
        creation-order tie-break. Each entry nests its downloadable assets —
        the page's content Blobs plus any per-page IIIF Delegates living in
        a derivative FileSet under the page. Unpaginated by design: manifest
        assembly needs the whole sequence in one read.
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'page file sets listed in order' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          # created out of order on purpose — position drives the sort
          FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 2)
          FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 1)
          FileSetCreator.call(work_id: work.noid, classification: Classification.image) # legacy/unordered
        end
        schema '$ref' => '#/components/schemas/WorkFileSets'
        run_test! do |response|
          pages = JSON.parse(response.body)
          expect(pages.length).to eq(3)
          expect(pages.pluck('position')).to eq([1, 2, nil])
          expect(pages.pluck('type')).not_to include(Classification.descriptive_metadata.name)
        end
      end

      response '200', 'assets stay grouped under their page' do
        let(:work)     { WorkCreator.call(parent_id: collection.noid) }
        let(:id)       { work.noid }
        let(:page_one) { FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 1) }
        let(:page_two) { FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 2) }
        before do
          BlobCreator.call(path:              Rails.root.join('spec/fixtures/files/example.png').to_s,
                           file_set_id:       page_one.noid,
                           original_filename: 'page1.png')
          # Per-page IIIF Delegate — lands in a derivative FileSet nested
          # under the page, and must surface as that page's asset.
          DelegateCreator.call(resource_id: page_two.noid, use: Role.service_file.name,
                               uri: 'https://iiif.example/page2.jpg')
          # Work-level derivative container must not surface as a page entry.
          DelegateCreator.call(resource_id: work.id, use: Role.service_file.name,
                               uri: 'https://iiif.example/work.jpg')
        end
        schema '$ref' => '#/components/schemas/WorkFileSets'
        run_test! do |response|
          pages = JSON.parse(response.body)
          expect(pages.length).to eq(2)
          expect(pages[0]['assets'].pluck('original_filename')).to include('page1.png')
          expect(pages[1]['assets'].pluck('uri')).to include('https://iiif.example/page2.jpg')
          expect(pages.map { |page| page['assets'].pluck('kind').uniq }).to eq([%w[Blob], %w[Delegate]])
        end
      end

      response '404', 'work not found' do
        let(:id) { 'nonexistent' }
        run_test!
      end
    end
  end

  path '/works/{id}/image_derivatives' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    patch 'Attach sized-image IIIF Delegate URIs to a work' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with the given image-derivative Delegates stored.',
        '409' => 'The Work kept changing under concurrent writes until the internal retries ran out.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Upserts one or more downloadable image-derivative Delegates on
        the Work — `small`, `medium`, and `large` IIIF URLs. Each
        non-blank URI is dispatched to DelegateUpdater against its
        matching Role (small_image / medium_image / large_image);
        missing keys are left untouched.

        Sibling of `/thumbnails`. These derivatives surface in
        `/works/{id}/assets` and are intended to be downloaded directly
        rather than rendered as UI chrome.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          small:  { type: :string, description: 'IIIF URL for the small image tier' },
          medium: { type: :string, description: 'IIIF URL for the medium image tier' },
          large:  { type: :string, description: 'IIIF URL for the large image tier' }
        }
      }

      response '200', 'all three image-derivative keys land in one PATCH' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id) { work.noid }
        let(:body) do
          {
            small:  'https://iiif.example/iiif/3/abc.jp2/full/800,/0/default.jpg',
            medium: 'https://iiif.example/iiif/3/abc.jp2/full/1600,/0/default.jpg',
            large:  'https://iiif.example/iiif/3/abc.jp2/full/full/0/default.jpg'
          }
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do
          reloaded = Work.find(work.noid)
          deriv_fs = reloaded.children.find { |c| c.is_a?(FileSet) && c.type == Classification.derivative.name }
          members = Atlas.query.find_members(resource: deriv_fs).to_a.grep(Delegate)
          uris_by_use = members.to_h { |m| [m.use, m.uri] }
          expect(uris_by_use).to eq(
            Role.small_image.name  => 'https://iiif.example/iiif/3/abc.jp2/full/800,/0/default.jpg',
            Role.medium_image.name => 'https://iiif.example/iiif/3/abc.jp2/full/1600,/0/default.jpg',
            Role.large_image.name  => 'https://iiif.example/iiif/3/abc.jp2/full/full/0/default.jpg'
          )
        end
      end

      response '409', 'optimistic-lock conflict survived the internal retry budget' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { small: 'https://iiif.example/iiif/3/abc.jp2/full/800,/0/default.jpg' } }
        before do
          allow_any_instance_of(WorksController).to receive(:sleep)
          allow(DelegateUpdater).to receive(:call).and_raise(Valkyrie::Persistence::StaleObjectError)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('stale_resource')
        end
      end
    end
  end

  path '/works/{id}/derivative_permissions' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    patch "Set a work's per-asset derivative-visibility policy" do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with the stored policy under `derivative_permissions`.',
        '422' => 'The policy makes a tier more visible than the Work, widens visibility as image resolution grows, or ' \
                 'names an unknown tier.',
        '409' => 'The Work changed under a concurrent write; permission edits are not retried.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Replaces the Work's per-asset read policy for its downloadable renditions —
        which Grouper groups may fetch each binary. Two media families: the image
        ladder `small` / `medium` / `large` / `service` (deep-zoom) / `original` (the
        original image), and the independent media `audio` / `video` / `pdf`. Each
        tier is an array of read-group tokens (the resource vocabulary: `public`,
        Grouper group names, `[]` = private).

        Whole-object replace: the body is the complete policy; omitted tiers
        inherit by cascade WITHIN the image ladder (an absent tier inherits the
        next lower-resolution tier; `small` inherits the Work). Independent media
        do not cascade — an absent `audio`/`video`/`pdf` key rides the Work.
        Invariants are enforced (422 on violation): a tier may not be more visible
        than the Work (`tier_exceeds_resource`); within the image ladder visibility
        must narrow as resolution grows —
        `original` ⊆ `service` ⊆ `large` ⊆ `medium` ⊆ `small` (`tier_ordering_violation`;
        independent media impose no ordering); an unrecognized tier key is
        `unknown_tier`.

        The gate is advisory — Cerberus and the IIIF auth layer enforce it (image
        tiers via signed IIIF URLs, held binaries via Cerberus's download :read
        check). The effective per-asset gate surfaces on `GET /works/{id}/assets`
        (`gated` / `permission`) for both Delegate and Blob entries, and the stored
        map echoes back under `derivative_permissions`.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          small:           { type: :array, items: { type: :string }, description: 'Read groups for the small image tier' },
          medium:          { type: :array, items: { type: :string }, description: 'Read groups for the medium image tier' },
          large:           { type: :array, items: { type: :string }, description: 'Read groups for the large image tier' },
          service:         { type: :array, items: { type: :string }, description: 'Read groups for the service (deep-zoom) image tier' },
          original:        { type: :array, items: { type: :string }, description: 'Read groups for the original image — the image-ladder floor. `master` is accepted as an alias for one release and stored as `original`' },
          audio:           { type: :array, items: { type: :string }, description: 'Read groups for audio renditions (independent)' },
          video:           { type: :array, items: { type: :string }, description: 'Read groups for video renditions (independent)' },
          pdf:             { type: :array, items: { type: :string }, description: 'Read groups for PDF renditions (independent)' },
          archive:         { type: :array, items: { type: :string }, description: 'Read groups for zip and tar files (independent)' },
          spreadsheet:     { type: :array, items: { type: :string }, description: 'Read groups for Excel files (independent)' },
          structured_text: { type: :array, items: { type: :string }, description: 'Read groups for CSV, TSV, XML and JSON files (independent)' },
          presentation:    { type: :array, items: { type: :string }, description: 'Read groups for PowerPoint files (independent)' },
          text:            { type: :array, items: { type: :string }, description: 'Read groups for Word, EPUB and plain-text files (independent)' },
          generic:         { type: :array, items: { type: :string }, description: 'Read groups for any other file (independent). Captions are never tiered; they follow the Work' }
        }
      }

      response '200', 'policy stored (echoed under derivative_permissions)' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id)   { work.noid }
        let(:body) { { large: ['northeastern:drs:x:archives'], service: ['northeastern:drs:x:archives'] } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          dp = JSON.parse(response.body).dig('work', 'derivative_permissions')
          expect(dp['large']).to eq(['northeastern:drs:x:archives'])
          expect(dp['service']).to eq(['northeastern:drs:x:archives'])
        end
      end

      response '200', 'accepts the widened vocabulary (original + independent media)' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id)   { work.noid }
        let(:body) { { original: ['northeastern:drs:x:archives'], pdf: ['northeastern:drs:x:pdf'] } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          dp = JSON.parse(response.body).dig('work', 'derivative_permissions')
          expect(dp['original']).to eq(['northeastern:drs:x:archives'])
          expect(dp['pdf']).to eq(['northeastern:drs:x:pdf'])
        end
      end

      response '200', 'accepts the per-classification tiers' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id)   { work.noid }
        let(:body) { TierVisibility::INDEPENDENT_MEDIA.index_with { |t| ["northeastern:drs:x:#{t}"] } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          dp = JSON.parse(response.body).dig('work', 'derivative_permissions')
          expect(dp).to include('spreadsheet' => ['northeastern:drs:x:spreadsheet'],
                                'generic'     => ['northeastern:drs:x:generic'])
        end
      end

      response '422', 'a tier more visible than the Work is rejected' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.read_groups = ['northeastern:drs:x:groupA']
          Atlas.persister.save(resource: w)
        end
        let(:id)   { work.noid }
        let(:body) { { small: ['northeastern:drs:x:groupB'] } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('tier_exceeds_resource')
        end
      end

      response '422', 'visibility that widens with resolution is rejected' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.publicize
          Atlas.persister.save(resource: w)
        end
        let(:id)   { work.noid }
        # medium public while small is restricted — a wider tier at higher
        # resolution.
        let(:body) { { small: ['northeastern:drs:x:archives'], medium: ['public'] } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('tier_ordering_violation')
        end
      end

      response '422', 'an unknown tier key is rejected' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { huge: ['public'] } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('unknown_tier')
        end
      end

      response '409', 'optimistic-lock conflict surfaces (permission edits are not retried)' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { large: [] } }
        before do
          work # persist before stubbing so the creator's saves don't hit the stub
          allow(Atlas.persister).to receive(:save).and_raise(Valkyrie::Persistence::StaleObjectError)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('stale_resource')
        end
      end
    end
  end

  path '/works/{id}/full_text' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    patch 'Store a work’s derived full-document text' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, without the stored text.',
        '409' => 'The Work kept changing under concurrent writes until the internal retries ran out.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Stores the Work-level aggregate of Cerberus-extracted document text
        beside the Work. FullTextIndexer projects it onto the Work's Solr doc
        as the dedicated `full_text_tesimv` field for body-text search and the
        "Full Text Match" snippet. An empty `text` clears it.

        Same "machine-set derived metadata" seam as `/thumbnails` — a
        regenerable search aid re-sent on any re-ingest, never user-authored.
        Cerberus's FullTextExtractionJob is the primary caller. The response
        omits the text (a long PDF is MBs); it's read back only through Solr.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          text: { type: :string, description: 'Extracted plain text (Work-level aggregate of content FileSets)' }
        },
        required:   %w[text]
      }

      response '200', 'full text stored and projected to full_text_tesimv' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { text: 'Running Boston Jon Masters DESCRIPTION: I have a good friend' } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do
          # Stored on the Work (source of truth)...
          expect(Work.find(work.noid).full_text).to include('Running Boston')
          # ...and projected onto the Work's Solr doc (dedicated full_text_tesimv).
          doc = Atlas.index_adapter.connection.get(
            'select', params: { q: %(id:"#{work.id}"), fl: 'id' }
          ).dig('response', 'docs').first
          expect(doc).not_to be_nil
        end
      end

      response '409', 'optimistic-lock conflict survived the internal retry budget' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { text: 'some text' } }
        before do
          work # materialize before stubbing so creation isn't caught by the stub
          allow_any_instance_of(WorksController).to receive(:sleep)
          allow(Atlas.persister).to receive(:save).and_raise(Valkyrie::Persistence::StaleObjectError)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('stale_resource')
        end
      end
    end
  end

  path '/works/{id}/linked_members' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'List the collections a work is linked into' do
      tags 'Works'
      response_texts(
        '410' => 'The Work is tombstoned, so its linked Collections are withheld from everyone but admins and delegated ' \
                 'admins.',
        '200' => 'The NOIDs of the Collections the Work is linked into.'
      )
      produces 'application/json'
      description <<~DESC
        Returns the NOIDs of the Collections this Work is a *linked* member of
        (the DAG overlay — additional placements beyond its one structural
        home). Powers Cerberus's provenance panel. Does not include the
        structural parent (that's `a_member_of`, surfaced via ancestors).
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'linked collections listed' do
        let(:destination) { CollectionCreator.call(parent_id: community.noid) }
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          LinkedMemberCreator.call(work: w, collection: destination)
          w
        end
        let(:id) { work.noid }
        schema type: :array, items: { type: :string }
        run_test! do |response|
          expect(JSON.parse(response.body)).to include(destination.noid)
        end
      end
    end

    post 'Link a work into an additional collection' do
      tags 'Works'
      response_texts(
        '200' => 'The NOIDs of the Collections the Work is now linked into.',
        '422' => 'The target is not a Collection, the Work or the target is tombstoned, or the target is already the ' \
                 'Work\'s structural home.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Adds the Work as a linked member of the target Collection — placement
        only, never a permission change. Admin-only for edit-rights holders:
        linking a Work into additional Collections is a structural mutation of
        the content graph, so edit rights are not sufficient. The :system
        principal has one narrow exception (Cerberus's "Publish to my
        community" deposit flow): given an `On-Behalf-Of` header naming the
        Work's own depositor, it may link that Work into a *featured* showcase
        Collection only. Rejects a non-Collection target, a tombstoned
        work/target, and a target that is already the Work's structural home,
        with a 422. Returns the updated list of linked collection NOIDs.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        required:   %w[collection_id],
        properties: { collection_id: { type: :string, description: 'NOID of the Collection to link into' } }
      }

      response '200', 'work linked into the collection' do
        let(:destination) { CollectionCreator.call(parent_id: community.noid) }
        let(:work)        { WorkCreator.call(parent_id: collection.noid) }
        let(:id)          { work.noid }
        let(:body)        { { collection_id: destination.noid } }
        schema type: :array, items: { type: :string }
        run_test! do |response|
          expect(JSON.parse(response.body)).to include(destination.noid)
        end
      end

      response '422', 'rejects a non-Collection target' do
        let(:other_community) { CommunityCreator.call }
        let(:work)            { WorkCreator.call(parent_id: collection.noid) }
        let(:id)              { work.noid }
        let(:body)            { { collection_id: other_community.noid } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('invalid_target_type')
        end
      end
    end
  end

  path '/works/{id}/linked_members/{collection_id}' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'
    parameter name: :collection_id, in: :path, type: :string, description: 'NOID of the linked Collection to remove'

    delete 'Unlink a work from a collection' do
      tags 'Works'
      response_texts(
        '200' => 'The NOIDs of the Collections the Work is still linked into.'
      )
      produces 'application/json'
      description <<~DESC
        Removes a linked membership (idempotent — removing an absent link is a
        no-op). Same authorization as the add (admin, or :system scoped to its
        own on_behalf_of depositor plus a featured Collection). Returns the
        updated list of linked collection NOIDs. Permissions are never changed.
      DESC

      response '200', 'work unlinked from the collection' do
        let(:destination) { CollectionCreator.call(parent_id: community.noid) }
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          LinkedMemberCreator.call(work: w, collection: destination)
          w
        end
        let(:id)            { work.noid }
        let(:collection_id) { destination.noid }
        schema type: :array, items: { type: :string }
        run_test! do |response|
          expect(JSON.parse(response.body)).not_to include(destination.noid)
        end
      end
    end
  end

  path '/works/{id}/associations' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    get 'List a work\'s associations' do
      tags 'Works'
      response_texts(
        '410' => 'The Work is tombstoned, so its associations are withheld from everyone but admins and delegated ' \
                 'admins.',
        '200' => 'The Work\'s associations, `outbound` and `inbound`, keyed by predicate.'
      )
      produces 'application/json'
      description <<~DESC
        Returns the typed relationships between this Work and other Works
        (DRS v1's "associated works"), read from both ends and keyed by
        predicate.

        `outbound` is what this Work asserts — "I am the codebook for that
        dataset". `inbound` is what other Works assert about it — "those
        Works say they are figures for me". The edge is stored once, on the
        asserting Work; the inbound direction is derived, never stored, so
        the two can never disagree. Predicates with no edges are omitted.

        The five predicates are `is_codebook_for`, `is_figure_for`,
        `is_instructional_material_for`, `is_supplemental_material_for` and
        `is_transcription_of`.

        Not part of the Work show payload — fetch it here when you need it.
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'associations listed' do
        let(:dataset) { WorkCreator.call(parent_id: collection.noid) }
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          WorkAssociationCreator.call(work: w, target: dataset, type: 'is_codebook_for')
          w
        end
        let(:id) { work.noid }
        schema '$ref' => '#/components/schemas/WorkAssociations'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('outbound', 'is_codebook_for')).to eq([dataset.noid])
        end
      end
    end

    post 'Associate a work with another work' do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s associations after the new one, `outbound` and `inbound`.',
        '422' => 'The `type` is not one of the five relationship predicates.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Asserts a typed, directed relationship from this Work to another —
        "this is the codebook for that dataset". Both Works stay separate
        records; nothing moves in the containment tree and no ACL changes.

        The edge is stored only on this Work. `GET` on the target reports the
        same edge under `inbound`, so there is no reciprocal edge to keep in
        step.

        Asserting an edge that already exists is a no-op. Two Works can hold
        several different edges at once.

        A cycle is permitted and meaningful: "A is a transcription of B" and
        "B is a figure for A" can both be true.

        Admin and devolved-admin only. The assertion renders on the target's
        page too, and the asserter may hold no rights over it, so this is an
        operator action rather than an edit-rights one.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        required:   %w[work_id type],
        properties: {
          work_id: { type: :string, description: 'NOID of the Work this one is subordinate to' },
          type:    { type: :string, description: 'One of the five relationship predicates',
                     enum: Work::ASSOCIATION_TYPES.map(&:to_s) }
        }
      }

      response '200', 'work associated' do
        let(:dataset) { WorkCreator.call(parent_id: collection.noid) }
        let(:work)    { WorkCreator.call(parent_id: collection.noid) }
        let(:id)      { work.noid }
        let(:body)    { { work_id: dataset.noid, type: 'is_codebook_for' } }
        schema '$ref' => '#/components/schemas/WorkAssociations'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('outbound', 'is_codebook_for')).to eq([dataset.noid])
        end
      end

      response '422', 'rejects an unknown relationship type' do
        let(:dataset) { WorkCreator.call(parent_id: collection.noid) }
        let(:work)    { WorkCreator.call(parent_id: collection.noid) }
        let(:id)      { work.noid }
        let(:body)    { { work_id: dataset.noid, type: 'is_sequel_to' } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('invalid_type')
        end
      end
    end
  end

  path '/works/{id}/associations/{type}/{work_id}' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the asserting Work'
    parameter name: :type, in: :path, type: :string, description: 'The relationship predicate to retract'
    parameter name: :work_id, in: :path, type: :string, description: 'NOID of the associated Work'

    delete 'Remove an association between two works' do
      tags 'Works'
      response_texts(
        '200' => 'The Work\'s remaining associations, `outbound` and `inbound`.'
      )
      produces 'application/json'
      description <<~DESC
        Retracts one typed relationship. Idempotent — retracting an edge that
        was never asserted is a no-op.

        The type is in the path rather than a query parameter because it is
        part of the edge's identity: retracting the figure claim leaves a
        transcription claim between the same two Works standing.

        Same authorization as the POST (admin and devolved admin). Returns
        the updated associations from both ends.
      DESC

      response '200', 'association removed' do
        let(:dataset) { WorkCreator.call(parent_id: collection.noid) }
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          WorkAssociationCreator.call(work: w, target: dataset, type: 'is_codebook_for')
          w
        end
        let(:id)      { work.noid }
        let(:type)    { 'is_codebook_for' }
        let(:work_id) { dataset.noid }
        schema '$ref' => '#/components/schemas/WorkAssociations'
        run_test! do |response|
          expect(JSON.parse(response.body)['outbound']).to eq({})
        end
      end
    end
  end

  path '/works/{id}/complete' do
    parameter name: :id, in: :path, type: :string

    post 'Mark a work complete' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with `in_progress` false; its METS structMap is built from its pages.',
        '409' => 'The Work or its METS kept changing under concurrent writes until the internal retries ran ' \
                 'out. The Work may already be complete, with its handle and audit row; call again to finish ' \
                 'the METS.'
      )
      produces 'application/json'
      description <<~DESC
        Flips `in_progress` to false, builds the Work's METS structMap from
        its pages, and mints its handle. Cerberus calls this after its
        per-record Solid Queue job confirms all expected children
        (FileSets / Blobs) are deposited. Idempotent — calling on an
        already-complete Work re-saves it, rebuilds the METS only if it
        changed, and mints nothing new.

        A 409 does not always mean nothing changed. When the METS write
        loses a race with a concurrent rebuild, such as a caption FileSet
        landing during the deposit, the Work is already complete, and Atlas
        still mints the handle and records the audit row before it answers.
        A retry is required, not just safe: it is what finishes the METS.
      DESC

      response '200', 'work marked complete' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('work', 'in_progress')).to be false
        end
      end

      response '200', 'completing builds the Work-level METS structMap' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          # created out of order — the structMap sorts by position
          FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 2)
          FileSetCreator.call(work_id: work.noid, classification: Classification.image, position: 1)
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do
          record = Metadata::METS.find_by(valkyrie_id: work.noid)
          expect(record).not_to be_nil
          expect(record.pages.map(&:order)).to eq([1, 2])
        end
      end

      response '409', 'optimistic-lock conflict survived the internal retry budget' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        before do
          work # persist before stubbing so the creator's saves don't hit the stub
          allow_any_instance_of(WorksController).to receive(:sleep)
          allow(Atlas.persister).to receive(:save).and_raise(Valkyrie::Persistence::StaleObjectError)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('stale_resource')
        end
      end
    end
  end

  path '/works/{id}/incomplete' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the Work'

    post 'Flag a work whose pipeline gave up' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with `incomplete` true and `incomplete_reason` set to the latest reason, or null when none ' \
                 'was sent.',
        '404' => 'No Work has that NOID.',
        '409' => 'The Work kept changing under concurrent writes until the internal retries ran out.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Sets `incomplete` to true and records `incomplete_reason`. Cerberus
        calls this from a work-scoped job's give-up handler — the PDF or media
        rendition, the derivatives, the full-text extraction — once that job
        has exhausted its retries.

        This state **flags; it never hides**. A Work with its file, title and
        metadata but one missing derivative is degraded, not broken, and stays
        readable. `MODSIndexer` projects both fields onto the Work's Solr
        document (`incomplete_bsi`, `incomplete_reason_ssi`) so a result row
        can render a pill without a per-row fetch.

        `reason` is a machine token (`pdf_rendition_gave_up`,
        `media_rendition_gave_up`, `ingest_gave_up`, …). Atlas stores it as an
        opaque string and does **not** validate it against a list: the
        vocabulary belongs to the caller, so a new token must not need an
        Atlas release. A blank or absent reason still sets the flag — the
        caller is a job already on its failure path.

        Idempotent; the last reason wins. `DELETE` on the same path clears
        both fields when a later run of the job succeeds.
      DESC
      parameter name: :body, in: :body, required: false, schema: {
        type:       :object,
        properties: {
          reason: { type: :string, description: 'Machine token naming the cause (e.g. pdf_rendition_gave_up)' }
        }
      }

      response '200', 'work flagged incomplete' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { reason: 'pdf_rendition_gave_up' } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json.dig('work', 'incomplete')).to be true
          expect(json.dig('work', 'incomplete_reason')).to eq('pdf_rendition_gave_up')
          # Flags, never hides: the deposit is untouched otherwise.
          expect(json.dig('work', 'tombstoned')).to be false
        end
      end

      response '200', 'the last reason wins on a replay' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { reason: 'media_rendition_gave_up' } }
        before do
          post "/works/#{work.noid}/incomplete",
               params: { reason: 'pdf_rendition_gave_up' }, as: :json
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('work', 'incomplete_reason')).to eq('media_rendition_gave_up')
        end
      end

      response '200', 'a body-less call still sets the flag, with a null reason' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { {} }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json.dig('work', 'incomplete')).to be true
          expect(json.dig('work', 'incomplete_reason')).to be_nil
        end
      end

      response '404', 'no such work' do
        let(:id)   { 'nonexistent' }
        let(:body) { { reason: 'ingest_gave_up' } }
        run_test!
      end

      response '409', 'optimistic-lock conflict survived the internal retry budget' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        let(:body) { { reason: 'ingest_gave_up' } }
        before do
          work # persist before stubbing so the creator's saves don't hit the stub
          allow_any_instance_of(WorksController).to receive(:sleep)
          allow(Atlas.persister).to receive(:save).and_raise(Valkyrie::Persistence::StaleObjectError)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('stale_resource')
        end
      end
    end

    delete 'Clear the incomplete flag' do
      tags 'Works'
      response_texts(
        '200' => 'The Work, with `incomplete` false and `incomplete_reason` null.',
        '404' => 'No Work has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Clears `incomplete` and `incomplete_reason` together. Cerberus calls
        this when a later run of the same job succeeds, which makes the state
        self-healing; an operator repairing a Work by hand can call it too.

        Idempotent — clearing a Work that was never flagged is a no-op.
      DESC

      response '200', 'flag cleared' do
        let(:work) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.incomplete        = true
          w.incomplete_reason = 'pdf_rendition_gave_up'
          Atlas.persister.save(resource: w)
        end
        let(:id) { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json.dig('work', 'incomplete')).to be false
          expect(json.dig('work', 'incomplete_reason')).to be_nil
        end
      end

      response '200', 'clearing a work that was never flagged is a no-op' do
        let(:work) { WorkCreator.call(parent_id: collection.noid) }
        let(:id)   { work.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          expect(JSON.parse(response.body).dig('work', 'incomplete')).to be false
        end
      end

      response '404', 'no such work' do
        let(:id) { 'nonexistent' }
        run_test!
      end
    end
  end

  # An ACL-only metadata PATCH must preserve provenance — see collections_spec
  # / permissions_spec for the full rationale.
  describe 'PATCH /works/:id with ACL-only metadata preserves provenance' do
    # Public root: the PATCH below grants a public read, which the containment
    # rule allows only under a public container.
    let(:community) { public_community! }

    it 'leaves depositor/proxy_uploader intact when metadata[permissions] omits them' do
      work = WorkCreator.call(
        parent_id:      collection.noid,
        proxy_uploader: '000000002',
        depositor:      '900000001',
        actor_nuid:     '000000002'
      )
      expect(work.depositor).to      eq('900000001')
      expect(work.proxy_uploader).to eq('000000002')

      patch "/resources/#{work.noid}/permissions",
            params: { permissions: { read: ['public'], edit: [], edit_users: [] } }

      expect(response).to have_http_status(:ok)
      reloaded = Work.find(work.noid)
      expect(reloaded.depositor).to      eq('900000001')
      expect(reloaded.proxy_uploader).to eq('000000002')
      expect(reloaded.read_groups.to_a).to eq(['public'])
    end
  end
end
