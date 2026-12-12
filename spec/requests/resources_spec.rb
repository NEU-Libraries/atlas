# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'Resources', type: :request do
  let(:community)  { CommunityCreator.call }
  let(:collection) { CollectionCreator.call(parent_id: community.noid) }
  let(:work)       { WorkCreator.call(parent_id: collection.noid) }

  after { Atlas.persister.wipe! }

  # Read the projected catalog facet straight off a resource's Solr doc — the
  # reindex endpoints' observable effect (mirrors classification_indexer_spec).
  def classification_in_solr(resource)
    Atlas.index_adapter.connection.get(
      'select', params: { q: %(id:"#{resource.id}"), fl: 'classification_ssim' }
    ).dig('response', 'docs').first&.fetch('classification_ssim', nil)
  end

  path '/resources/{id}' do
    parameter name: :id, in: :path, type: :string,
              description: 'NOID of a Work, Collection, Community, FileSet, Blob, Delegate or Person'

    get 'Resolve a resource by NOID' do
      tags 'Resources'
      response_texts(
        '302' => 'A redirect to the resource\'s typed endpoint, such as `/works/{id}`.'
      )
      produces 'application/json'
      description <<~DESC
        Generic resolver. Issues a 302 redirect to the typed endpoint, keyed
        on the same NOID (e.g. /works/{id}). Resolves Communities,
        Collections, Works, FileSets, Files, Delegates and People only,
        so a Compilation NOID answers 404 here and is served by
        /compilations/{id} instead.
      DESC

      response '302', 'redirect to typed resource' do
        let(:id) { work.noid }
        run_test! do |response|
          expect(URI(response.location).path).to eq("/works/#{work.noid}")
        end
      end
    end

    delete 'Purge a resource' do
      tags 'Resources'
      response_texts(
        '204' => 'The resource is purged.',
        '422' => 'A Community, Collection or Work is still a member of the resource, or the resource is a Community ' \
                 'with no parent.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Permanently removes the resource. This is a purge, not a tombstone: it
        deletes the metadata, cascades into members (a Work's FileSets and
        their Blobs), and removes the OCFL objects that hold the preserved
        bytes — every retained revision, not only the current one. Nothing
        survives but the audit row, which records the NOIDs it removed.

        Use `POST /resources/{id}/tombstone` for the reversible, user-visible
        removal. That one keeps everything and can be reversed.

        Refused with `422 has_children` while any Community, Collection or Work
        is still a member — and unlike tombstone it refuses a member that is
        merely tombstoned, because a purge cannot be undone and a member left
        behind is orphaned for good.

        Refused with `422 top_level_community` for a Community with no parent —
        the repository root or the People Community — whatever it holds. The
        API offers no way to remove a root.

        Admin only.
      DESC

      response '204', 'resource purged' do
        let(:id) { work.noid }
        run_test! do
          expect(Work.find(work.noid)).to be_nil
        end
      end

      response '422', 'container still has members' do
        let(:id) { collection.noid }
        before { work }
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('has_children')
        end
      end

      response '422', 'top-level community' do
        let(:id) { community.noid }
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('top_level_community')
          expect(Community.find(community.noid)).to be_present
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        run_test!
      end
    end
  end

  path '/resources/{id}/permissions' do
    parameter name: :id, in: :path, type: :string

    get 'Permission flags for a resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The resource\'s ACL envelope.',
        '410' => 'The resource is tombstoned, so its permissions are withheld from everyone but admins and delegated ' \
                 'admins.',
        '403' => 'The caller may not read the resource.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        The resource's own ACL envelope, gated on the caller's `:read` right
        over that resource rather than on the class — the envelope names the
        Grouper groups and the depositor's NUID, so handing it to a caller who
        may not read the resource would disclose the rights of something they
        cannot see.

        A caller refused the read gets **403** with the `{ error, action,
        subject }` ability envelope; an id that resolves to nothing gets
        **404**. The two are distinct at the wire, and a client is expected to
        keep them distinct: "may not see it" is a sign-in prompt, "is not
        there" is a dead link.
      DESC
      # Declaring the header makes it a required `let` for every example here,
      # and an rswag-sent value wins over the suite default — so restate the
      # default admin assertion and let the 403 example override it.
      let(:Authorization) { "Bearer #{DefaultAuthHeaders.admin_assertion}" }

      # Wire contract: a resource with no embargo reports null, even though the
      # attribute itself may be holding the setter's '' — clients read one shape
      # for "no embargo", not two.
      response '200', 'permissions returned' do
        let(:id) { work.noid }
        schema '$ref' => '#/components/schemas/Permissions'
        run_test! do |response|
          expect(response.parsed_body.dig('resource', 'embargo')).to be_nil
        end
      end

      # The guest sends no header, which the declared parameter has to allow.
      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
        let(:Authorization) { nil }
      end

      response '403', 'caller may not read the resource' do
        let!(:outsider) do
          User.create!(email: 'outsider@example.edu', password: SecureRandom.hex(16),
                       nuid: '009999998', name: 'Student, Sam', role: :standard)
        end
        let(:id) { work.noid }
        # A real authenticated principal holding no grant on this tree: the
        # fixture Community is born private and WorkCreator copies that down.
        let(:Authorization) { "Bearer #{DefaultAuthHeaders.assertion_for('009999998')}" }
        run_test! do |response|
          expect(response.parsed_body['action']).to eq('read')
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        run_test!
      end
    end

    patch "Adjust a resource's ACL" do
      tags 'Resources'
      response_texts(
        '200' => 'The resource, in its own typed shape, with the adjusted ACL.',
        '404' => 'No resource has that NOID.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Adjusts the resource's ACL. PATCH, and the verb is honoured per key: a
        key the payload omits keeps its stored value, and a key sent explicitly
        empty is cleared. So changing one slot needs no read-the-whole-envelope
        round trip. Accepts `embargo`, `edit_users`, `read` and `edit`;
        anything else is ignored.

        Two rules bound the write. A resource may be no more visible than its
        container, whose audience is its read groups plus its edit groups. A
        read group, or an added edit group or edit user, outside that audience
        is refused with `422 visibility_exceeds_parent` (widen the parent
        instead), because an edit grant reads too. An added edit user must
        already edit the parent or have an account in one of its groups. And a group
        grant may only be removed by a member of that group — admin and the
        devolved-admin tier excepted; a grant the caller cannot remove is
        preserved rather than rejected, so the stored ACL may retain groups the
        request omitted. Read it back with `GET /resources/{id}/permissions`.

        Type-agnostic, and the response is the resource in its own typed shape.
        Descriptive fields are not writable here — MODS has its own path.
      DESC
      parameter name: :payload, in: :body, required: true, schema: {
        type:       :object,
        properties: {
          permissions: {
            type:       :object,
            properties: {
              embargo:        { type: :string, description: 'Release date, or empty to clear' },
              depositor:      { type: :string },
              proxy_uploader: { type: :string },
              edit_users:     { type: :array, items: { type: :string } },
              read:           { type: :array, items: { type: :string } },
              edit:           { type: :array, items: { type: :string } }
            }
          }
        },
        required:   ['permissions']
      }

      response '200', 'acl adjusted' do
        let(:id)      { work.noid }
        let(:payload) { { permissions: { read: [] } } }
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      response '404', 'unknown id' do
        let(:id)      { 'does-not-exist' }
        let(:payload) { { permissions: { read: [] } } }
        run_test!
      end
    end
  end

  path '/resources/{id}/mods' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of any Modsable resource (Work, Collection, Community)'

    get 'Retrieve current MODS metadata for any resource' do
      tags 'Resources'
      response_texts(
        '410' => 'The resource is tombstoned, so its metadata is withheld from everyone but admins and delegated ' \
                 'admins.',
        '200' => 'The resource\'s descriptive metadata: the JSON access copy by default, MODS XML with `.xml`.',
        '404' => 'No resource has that NOID, its type holds no MODS, or it has no MODS document.'
      )
      produces 'application/xml', 'application/json'
      description <<~DESC
        Type-agnostic current MODS: resolves the NOID and returns the resource's
        descriptive MODS without the caller knowing whether it is a Work,
        Collection, or Community. Output is byte-identical to the typed
        /works|collections|communities/{id}/mods routes (same views). Returns
        the JSON projection by default; append the .xml format suffix
        (/resources/{id}/mods.xml) for MODS XML. 404 for an unknown id, a
        non-Modsable resource, or one with no MODS.
      DESC

      withheld_by_tombstone do
        let(:id) { tombstoned_public_work!.noid }
      end

      response '200', 'current mods returned' do
        json_schema :ResourceMods
        let(:id)     { work.noid }
        let(:Accept) { 'application/xml' }
        run_test!
      end

      response '404', 'unknown id / non-Modsable / no MODS' do
        let(:id)     { 'neu:nonexistent' }
        let(:Accept) { 'application/xml' }
        run_test!
      end
    end

    put "Replace a resource's MODS document" do
      tags 'Resources'
      response_texts(
        '200' => 'The resource, in its own typed shape, with its new MODS applied.',
        '404' => 'No resource has that NOID, or its type holds no MODS.',
        '422' => 'No `binary` file is attached.',
        '409' => 'Another write changed the resource first. The conflict is not retried.'
      )
      consumes 'multipart/form-data'
      produces 'application/json'
      description <<~DESC
        Replaces the resource's descriptive metadata with the supplied `binary`
        MODS XML upload. PUT and not PATCH because the caller assembles the
        full document: descriptive merge logic lives in the client, e.g.
        Cerberus, not Atlas.

        Type-agnostic — the NOID is resolved and the write applies to a Work,
        Collection or Community alike. A type that holds no MODS answers 404,
        exactly as the GET on this path does. A request with no `binary`
        attached is a 422.

        A Work's handle survives the replace. If the Work has a handle and the
        document has no `hdl` identifier, Atlas adds it as the resolver URL,
        and it replaces a bare handle with that URL. An identifier naming a
        different handle is kept as sent. So the stored document can differ
        from the upload, and the identifier cannot be removed this way.

        Responds with the resource in its own typed shape, so the body matches
        what `GET /{type}/{id}` returns.
      DESC
      parameter name: :binary, in: :formData, required: false
      parameter name: :origin, in: :formData, required: false
      multipart_request_body(
        {
          binary: { type: :string, format: :binary, description: 'MODS XML to apply to the resource' },
          origin: { type: :string, description: ORIGIN_PARAM_DESCRIPTION }
        }
      )

      response '200', 'mods replaced' do
        let(:id)     { work.noid }
        let(:binary) { Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/files/work-mods.xml')) }
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      response '404', 'unknown id, or a type that holds no MODS' do
        let(:id)     { 'does-not-exist' }
        let(:binary) { Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/files/work-mods.xml')) }
        run_test!
      end

      response '422', 'no document attached' do
        no_body
        let(:id)     { work.noid }
        let(:binary) { nil }
        run_test!
      end

      response '409', 'optimistic-lock conflict (surfaced immediately, not retried)' do
        let(:id)     { work.noid }
        let(:binary) { Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/files/work-mods.xml')) }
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

  # Polymorphic dispatch + per-format output across the three Modsable types.
  # Not rswag (one 200 example already documents the operation); these prove the
  # resolved klass drives the SAME typed view, so output stays byte-identical.
  describe 'GET /resources/:id/mods (polymorphic dispatch)' do
    it 'returns a Collection\'s current MODS XML via the .xml suffix' do
      get "/resources/#{collection.noid}/mods.xml"
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include('xml')
      expect(response.body).to start_with('<?xml')
    end

    it 'returns a Community\'s current MODS XML via the .xml suffix' do
      get "/resources/#{community.noid}/mods.xml"
      expect(response).to have_http_status(:ok)
      expect(response.body).to start_with('<?xml')
    end

    it 'renders the type-keyed JSON projection by default (a Work under the "work" key)' do
      get "/resources/#{work.noid}/mods"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to have_key('work')
    end

    it 'XML output byte-matches the typed collection route (no drift)' do
      get "/resources/#{collection.noid}/mods.xml"
      polymorphic = response.body
      get "/collections/#{collection.noid}/mods.xml"

      expect(polymorphic).to eq(response.body)
    end

    it 'JSON output byte-matches the typed collection route (no drift)' do
      get "/resources/#{collection.noid}/mods.json"
      polymorphic = response.body
      get "/collections/#{collection.noid}/mods.json"

      expect(polymorphic).to eq(response.body)
    end

    it '404s for a non-Modsable resource (FileSet)' do
      file_set = FileSetCreator.call(work_id: work.noid, classification: Classification.image)
      get "/resources/#{file_set.noid}/mods.xml"
      expect(response).to have_http_status(:not_found)
    end

    it '404s for an unknown id' do
      get '/resources/neu:missing/mods'
      expect(response).to have_http_status(:not_found)
    end
  end

  path '/resources/{id}/mods/versions' do
    parameter name: :id, in: :path, type: :string

    get 'List MODS version history for a resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The resource\'s retained MODS versions, newest first.'
      )
      produces 'application/json'
      description <<~DESC
        Reverse-chronological list of retained MODS versions for any Modsable
        resource (Work / Collection / Community). Each descriptor carries the
        OCFL version label and creation time, plus actor attribution correlated
        from the audit log (`actor_nuid` etc. are null when no edit event
        matches — e.g. the seed version a resource is born with).

        Admin-gated, like the File version list, because the descriptors expose
        edit attribution (the devolved-admin tier — :privileged role + the
        repository:admin group — can also reach this, as it can `/history`).
        A resource with no MODS yields `{ "versions": [] }`; an unknown NOID
        answers `404`.

        Only an admin or a delegated admin may call this; anyone else gets
        `403`.
      DESC

      response '200', 'versions listed (newest first)' do
        let(:id) { work.noid }
        schema '$ref' => '#/components/schemas/ModsVersions'
        run_test! do |response|
          body = JSON.parse(response.body)
          expect(body['resource_id']).to eq(work.noid)
          # A freshly created Work carries its seed MODS version. Labels are
          # opaque OCFL vN (the Blob's envelope occupies earlier versions),
          # so assert presence, not a literal label.
          expect(body['versions'].first['version_id']).to match(/\Av\d+\z/)
        end
      end
    end
  end

  path '/resources/{id}/mods/versions/{version_id}' do
    parameter name: :id, in: :path, type: :string
    parameter name: :version_id, in: :path, type: :string, description: 'OCFL version label, e.g. v1'

    get 'Fetch MODS XML as of a specific version' do
      tags 'Resources'
      response_texts(
        '410' => 'The resource is tombstoned, so its metadata is withheld from everyone but admins and delegated ' \
                 'admins.',
        '200' => 'The MODS XML as it stood at that version.',
        '404' => 'No resource has that NOID, it has no MODS, or its MODS has no version with that label.'
      )
      produces 'application/xml'
      description <<~DESC
        Returns the raw historical descMetadata.xml as of the given OCFL
        version. XML only — the JSON access copy is overwritten in place and
        is not version-recoverable. Unknown version or absent MODS → 404.
      DESC

      withheld_by_tombstone do
        let(:id)         { tombstoned_public_work!.noid }
        let(:version_id) { 'v1' }
      end

      response '200', 'historical MODS XML returned' do
        let(:id) { work.noid }
        # The Work's current (head) MODS version — opaque OCFL label.
        let(:version_id) { Work.find(work.noid).mods_blob.latest_revision.to_s.split('/')[-2] }
        run_test!
      end

      response '404', 'unknown version' do
        let(:id)         { work.noid }
        let(:version_id) { 'v9999' }
        run_test!
      end
    end
  end

  path '/resources/{id}/thumbnails' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the resource'

    patch 'Attach thumbnail-family IIIF Delegate URIs to a resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The resource, in its own typed shape, with the thumbnail Delegates and any preview size and ' \
                 'placeholder attached.',
        '422' => '`preview_width`, `preview_height` or `preview_placeholder` is malformed, the width or height is sent ' \
                 'without the other, or any of them is sent without `preview`.',
        '404' => 'No resource has that NOID.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Upserts one or more thumbnail-tier Delegates — the 85px `thumbnail`,
        the 170px `thumbnail_2x`, and the 500px hero `preview`. Each non-blank
        URI is dispatched to its matching Role; a key you omit is left
        untouched.

        `preview_width`, `preview_height` and `preview_placeholder` describe
        the image `preview` serves, and are written only with it. A `preview`
        sent without them clears the stored ones, so a regenerated image never
        keeps the old image's size. Width and height travel together. The
        placeholder is base64 of a JPEG, at most 2048 characters.

        Purpose-specific: machine-set IIIF URLs, a fixed three-key shape, no
        user content. Type-agnostic, and the response is the resource in its
        own typed shape.

        Retry-safe: an optimistic-lock conflict is retried internally, and only
        an exhausted budget surfaces as `409 stale_resource`.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          thumbnail:           { type: :string, description: 'IIIF URI for the ~85px square thumbnail' },
          thumbnail_2x:        { type: :string, description: 'IIIF URI for the ~170px square 2x thumbnail' },
          preview:             { type: :string, description: 'IIIF URI for the ~500px-wide preview' },
          preview_width:       { type: :integer, minimum: 1, description: 'Pixel width of the image `preview` serves' },
          preview_height:      { type: :integer, minimum: 1, description: 'Pixel height of the image `preview` serves' },
          preview_placeholder: { type: :string, format: :byte, maxLength: 2048,
                                 description: 'Base64 of a ~16px-wide JPEG of the preview image' }
        }
      }

      response '200', 'delegate uris attached' do
        let(:id)   { work.noid }
        let(:body) { { thumbnail: 'https://iiif.example/iiif/3/abc.jp2/full/!85,85/0/default.jpg' } }
        schema '$ref' => '#/components/schemas/Work'
        run_test!
      end

      response '200', 'preview attached with its size and placeholder' do
        let(:id)          { work.noid }
        let(:placeholder) { Base64.strict_encode64("\xFF\xD8\xFF\xE0tiny".b) }
        let(:body) do
          { preview: 'https://iiif.example/iiif/3/abc.jp2/full/500,/0/default.jpg',
            preview_width: 500, preview_height: 375, preview_placeholder: placeholder }
        end
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          found = JSON.parse(response.body)['work']
          expect(found.slice('preview_width', 'preview_height', 'preview_placeholder'))
            .to eq('preview_width' => 500, 'preview_height' => 375, 'preview_placeholder' => placeholder)
        end
      end

      response '422', 'preview size or placeholder malformed, or sent without the preview' do
        let(:id)   { work.noid }
        let(:body) { { preview: 'https://iiif.example/500.jpg', preview_width: 0, preview_height: 375 } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('invalid_preview_dimension')
          expect(work.decorate.delegate_for(Role.preview_image.name)).to be_nil
        end
      end

      response '404', 'unknown id' do
        let(:id)   { 'does-not-exist' }
        let(:body) { { thumbnail: 'https://iiif.example/85.jpg' } }
        run_test!
      end
    end
  end

  path '/resources/{id}/parent' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the resource to move'

    patch 'Re-parent a resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The moved resource, in its own typed shape, with its new ancestors.',
        '404' => 'No resource has that NOID.',
        '422' => '`parent_id` is missing or names nothing, the resource is a Community with no parent, or the move is ' \
                 'otherwise structurally invalid.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Moves a resource under a different parent. A Work carries no ancestry
        field and has no descendants, so only its own membership changes; a
        container's moved subtree is re-projected synchronously. The moved
        resource's read groups, edit groups and edit users are narrowed to fit
        the new parent, as a restore narrows them; its descendants are not.
        Nothing moves to or from the top of the tree: a missing
        `parent_id` is a `422 parent_required`, and moving a Community that has
        no parent is a `422 top_level_community`.

        Authorization is TWO-SIDED — the caller needs `:reparent` on the moved
        node AND on the destination. Edit rights do not imply it for anyone but
        admin and the devolved-admin tier.

        A given-but-unresolvable `parent_id` is a `422 parent_not_found`, not a
        404: the parent is request input, not the addressed resource. A
        structurally invalid move (wrong parent type, a cycle, a tombstoned
        node or parent) is also a 422.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: { parent_id: { type: :string, description: 'NOID of the destination' } }
      }

      response '200', 'resource moved' do
        let(:destination) { CollectionCreator.call(parent_id: community.noid) }
        let(:id)          { work.noid }
        let(:body)        { { parent_id: destination.noid } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          ancestors = JSON.parse(response.body).dig('work', 'ancestors')
          expect(ancestors.pluck('noid')).to include(destination.noid)
        end
      end

      response '404', 'unknown id' do
        let(:id)   { 'does-not-exist' }
        let(:body) { { parent_id: collection.noid } }
        run_test!
      end

      response '422', 'destination does not resolve' do
        let(:id)   { work.noid }
        let(:body) { { parent_id: 'does-not-exist' } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('parent_not_found')
        end
      end

      response '422', 'top-level community' do
        let(:id)   { community.noid }
        let(:body) { { parent_id: CommunityCreator.call.noid } }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('top_level_community')
        end
      end

      response '422', 'no parent given' do
        let(:id)   { CommunityCreator.call(parent_id: community.noid).noid }
        let(:body) { {} }
        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('parent_required')
        end
      end
    end
  end

  path '/resources/{id}/tombstone' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the resource'

    post 'Tombstone a resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The tombstoned resource, in its own typed shape.',
        '422' => 'The resource still holds a live Community, Collection or Work, is a Community with no parent, or ' \
                 '`reason` is not one of the allowed removal notes.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Tombstones the resource. Everything stays in storage and the tombstone
        is reversible via `POST /resources/{id}/restore`; reads answer `410`
        with a tombstoned stub. Use `DELETE /resources/{id}` for the
        irreversible purge.

        Refused with `422 top_level_community` for a Community with no parent —
        the repository root or the People Community. The API offers no way to
        tombstone a root.

        Refused with `422 has_live_children` while the resource still holds a
        live Community, Collection or Work, so a tombstone can never orphan a
        readable descendant — empty the tree leaf-first. A Work's FileSets and
        Blobs are not counted and ride along.

        Conflicts surface immediately as `409 stale_resource` rather than being
        retried: the caller decides whether a tombstone still applies.

        A FileSet is accepted too, and answers in the FileSet shape. It drops
        out of `GET /works/{id}/assets` and `/file_sets`, which is how a caption
        or other attached file is tombstoned reversibly. Admins and the
        devolved-admin tier only.

        `reason` is optional. When given, it must be one of the removal notes
        the library's removal policy allows, word for word, or the call
        answers `422 invalid_reason`. It is returned as `tombstone_reason`,
        recorded on the audit event and kept in the preservation envelope.
        It carries no date: a reader takes that from `tombstoned_at`.
      DESC
      consumes 'application/json'
      parameter name: :body, in: :body, required: false, schema: {
        type:       :object,
        properties: { reason: { type: :string, enum: Resource::TOMBSTONE_REASONS } }
      }

      response '200', 'resource tombstoned' do
        let(:id)   { work.noid }
        let(:body) { { reason: Resource::TOMBSTONE_REASONS.last } }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          tombstoned = JSON.parse(response.body)['work']
          expect(tombstoned['tombstoned']).to be(true)
          expect(tombstoned['tombstone_reason']).to eq(Resource::TOMBSTONE_REASONS.last)
        end
      end

      response '422', 'container still holds live children' do
        let(:id)   { collection.noid }
        let(:body) { {} }
        before { work }
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('has_live_children')
        end
      end

      response '422', 'top-level community' do
        let(:id)   { community.noid }
        let(:body) { {} }
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('top_level_community')
          expect(Community.find(community.noid).tombstoned).to be(false)
        end
      end

      response '422', 'reason is not a policy removal note' do
        let(:id)   { work.noid }
        let(:body) { { reason: 'Removed because I felt like it' } }
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('invalid_reason')
          expect(Work.find(work.noid).tombstoned).to be(false)
        end
      end

      response '404', 'unknown id' do
        let(:id)   { 'does-not-exist' }
        let(:body) { {} }
        run_test!
      end
    end
  end

  path '/resources/{id}/restore' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of the resource'

    post 'Restore a tombstoned resource' do
      tags 'Resources'
      response_texts(
        '200' => 'The restored resource, in its own typed shape.',
        '422' => 'The resource\'s parent is still tombstoned.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Reverses a tombstone: reads stop answering `410`, and
        `tombstone_reason` is cleared. Admin only. No confirmation marker —
        restoring is itself reversible, by tombstoning again.

        Refused with `422 tombstoned_parent` while the resource's parent is
        still tombstoned, so a restore can never surface a resource inside a
        tombstoned container — restore the tree root-first. A top-level
        Community has no parent and is never refused.

        The restored resource comes back no wider than its parent: its read
        groups are narrowed to their intersection with the parent's, and the
        restore's audit event records any narrowing as `read_before` and
        `read_after`. A FileSet reads through its Work and is not narrowed.
      DESC

      response '200', 'resource restored' do
        let(:tombstoned) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.tombstone(by: '000000004', reason: Resource::TOMBSTONE_REASONS.first)
          Atlas.persister.save(resource: w)
        end
        let(:id) { tombstoned.noid }
        schema '$ref' => '#/components/schemas/Work'
        run_test! do |response|
          restored = JSON.parse(response.body)['work']
          expect(restored['tombstoned']).to be(false)
          expect(restored['tombstone_reason']).to be_nil
        end
      end

      response '422', 'parent is still tombstoned' do
        let(:tombstoned) do
          w = WorkCreator.call(parent_id: collection.noid)
          w.tombstone(by: '000000004')
          Atlas.persister.save(resource: w)
        end
        let(:id) { tombstoned.noid }
        before do
          parent = Collection.find(tombstoned.parent.noid)
          parent.tombstone(by: '000000004')
          Atlas.persister.save(resource: parent)
        end
        run_test! do |response|
          expect(JSON.parse(response.body)['code']).to eq('tombstoned_parent')
          expect(Work.find(tombstoned.noid).tombstoned).to be(true)
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        run_test!
      end
    end
  end

  # Plain (non-rswag) coverage of who may tombstone a FileSet and what the
  # listings do with it afterwards.
  describe 'POST /resources/:id/tombstone on a FileSet', type: :request do
    let(:fixture)  { Rails.root.join('spec/fixtures/files/example.bin').to_s }
    let(:blob)     { BlobCreator.call(work_id: work.noid, original_filename: 'a.bin', path: fixture) }
    let(:file_set) { blob.parent }
    let!(:delegate) do
      User.create!(email: 'delegate-tombstone@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000052', name: 'Williams, Delegate', role: :privileged,
                   groups: [Permissions::ADMIN_GROUP])
    end
    let!(:standard) do
      User.create!(email: 'standard-tombstone@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000053', name: 'Roe, Sam', role: :standard, groups: [])
    end

    it 'lets the devolved-admin tier tombstone and restore it' do
      post "/resources/#{file_set.noid}/tombstone", headers: signed_auth_headers(delegate.nuid)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('file_set', 'tombstoned')).to be(true)
      expect(FileSet.find(file_set.noid).tombstoned).to be(true)

      post "/resources/#{file_set.noid}/restore", headers: signed_auth_headers(delegate.nuid)
      expect(response).to have_http_status(:ok)
      expect(FileSet.find(file_set.noid).tombstoned).to be(false)
    end

    it 'refuses a standard user with 403, even one who can edit the Work' do
      work.edit_users = [standard.nuid]
      Atlas.persister.save(resource: work)

      post "/resources/#{file_set.noid}/tombstone", headers: signed_auth_headers(standard.nuid)
      expect(response).to have_http_status(:forbidden)
    end

    it 'drops the tombstoned FileSet from the asset listing, and restore brings it back' do
      post "/resources/#{file_set.noid}/tombstone"
      get "/works/#{work.noid}/assets"
      expect(response.parsed_body.pluck('noid')).not_to include(blob.noid)

      post "/resources/#{file_set.noid}/restore"
      get "/works/#{work.noid}/assets"
      expect(response.parsed_body.pluck('noid')).to include(blob.noid)
    end

    it 'records the event on the parent Work as a file event' do
      post "/resources/#{file_set.noid}/tombstone"

      event = AuditEvent.for_resource(work.id).find_by(action: 'tombstone')
      expect(event).to have_attributes(change_type: 'file')
      expect(event.payload).to eq('file_set_noid' => file_set.noid)
    end

    it 'still 404s on the other generic writes' do
      patch "/resources/#{file_set.noid}/permissions", params: { permissions: {} }
      expect(response).to have_http_status(:not_found)
    end
  end

  path '/resources/preview' do
    post 'Render an unsaved metadata draft as HTML' do
      tags 'Resources'
      response_texts(
        '200' => 'The draft rendered through its format\'s display block.',
        '422' => 'The `metadata_format` is not one Atlas previews (`unknown_metadata_format`), no `binary` was ' \
                 'sent (`upload_required`), or a Darwin Core draft breaks a shape rule (`malformed_xml`, ' \
                 '`invalid_root`, `record_count`, `duplicate_term`).'
      )
      consumes 'multipart/form-data'
      produces 'text/html'
      description <<~DESC
        Renders a draft metadata document as the HTML its format's display
        endpoint gives, and saves nothing. A MODS draft renders as
        `/works/{id}/mods.html` does, and a Darwin Core draft as
        `/works/{id}/dwc.html` does. A client validates and previews a draft
        this way before it saves it.

        `metadata_format` defaults to `mods`. `GET /metadata_formats` lists
        every value it takes.
      DESC
      parameter name: :binary, in: :formData, required: true
      parameter name: :metadata_format, in: :formData, required: false
      multipart_request_body(
        { binary:          { type: :string, format: :binary, description: 'The draft document' },
          metadata_format: { type: :string, enum: MetadataRecords.previewable.map(&:token),
                             default: MetadataRecords::MODS.token,
                             description: 'The draft\'s format, a token from GET /metadata_formats' } },
        required: %i[binary]
      )

      def fixture_upload(name)
        Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/files', name), 'application/xml')
      end

      def stored_rows
        [Metadata::MODS.count, Metadata::DarwinCore.count]
      end

      response '200', 'a MODS draft, with no format named' do
        let(:binary) { fixture_upload('work-mods.xml') }
        let!(:rows_before) { stored_rows }

        run_test! do |response|
          expect(response.body).to include('id="mods"')
          expect(stored_rows).to eq(rows_before)
        end
      end

      response '200', 'a Darwin Core draft renders as the stored record does' do
        let(:binary)          { fixture_upload('dwc.xml') }
        let(:metadata_format) { 'dwc' }
        let!(:stored_html) do
          work.darwin_core_xml = Rails.root.join('spec/fixtures/files/dwc.xml').read
          get "/works/#{work.noid}/dwc.html"
          response.body
        end
        let!(:rows_before) { stored_rows }

        run_test! do |response|
          expect(response.body).to include('id="dwc"')
          expect(response.body).to eq(stored_html)
          expect(stored_rows).to eq(rows_before)
        end
      end

      response '422', 'a format Atlas does not preview' do
        let(:binary)          { fixture_upload('dwc.xml') }
        let(:metadata_format) { 'vra' }

        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('unknown_metadata_format')
        end
      end

      response '422', 'no draft sent' do
        let(:binary)          { nil }
        let(:metadata_format) { 'dwc' }

        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('upload_required')
        end
      end

      response '422', 'a Darwin Core draft that breaks a shape rule saves nothing' do
        let(:binary)          { fixture_upload('dwc-two-records.xml') }
        let(:metadata_format) { 'dwc' }
        let!(:rows_before)    { stored_rows }

        run_test! do |response|
          expect(JSON.parse(response.body)['error']).to eq('record_count')
          expect(stored_rows).to eq(rows_before)
        end
      end
    end
  end

  path '/metadata_formats' do
    get 'List the metadata formats Atlas previews' do
      tags 'Resources'
      response_texts(
        '200' => 'Every format POST /resources/preview renders, MODS first.'
      )
      operationId 'metadata_formats_index'
      produces 'application/json'
      description <<~DESC
        The formats a client can offer for a metadata draft, so it builds its
        list from Atlas rather than its own copy. Each `token` is a value of
        `metadata_format` on POST /resources/preview. A Work's own
        `metadata_formats` lists the additional records it holds, by the same
        tokens; every Work holds MODS. Any caller may read it, a guest
        included.
      DESC

      response '200', 'the formats' do
        schema '$ref' => '#/components/schemas/MetadataFormats'

        run_test! do |response|
          expect(JSON.parse(response.body).pluck('id')).to eq(%w[mods dwc])
        end
      end
    end
  end

  path '/resources/find_many' do
    post 'Resolve many resources by id in one round-trip' do
      tags 'Resources'
      response_texts(
        '200' => 'A digest for each resolvable id, unordered, with tombstoned resources flagged. An empty `ids` list ' \
                 'gives an empty array.'
      )
      consumes 'application/json'
      produces 'application/json'
      description <<~DESC
        Batch resolver. Takes a list of NOIDs and returns a lightweight digest
        per resolvable resource in a single index-backed query, collapsing a
        per-id find fan-out into one request.

        The result is **unordered** and **may be shorter than the input**:
        unresolvable ids are dropped silently. Tombstoned resources are kept
        but flagged (`tombstoned: true`) so callers can render a placeholder.
        Callers should index the result by `noid`.
      DESC
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          ids: { type: :array, items: { type: :string }, description: 'NOIDs to resolve' }
        },
        required:   %w[ids]
      }

      response '200', 'digests for the resolvable subset' do
        let(:body) { { ids: [community.noid, collection.noid, 'does-not-exist'] } }
        before do
          set_mods_primary_title!(community,  'Root Community')
          set_mods_primary_title!(collection, 'Child Collection')
        end
        schema '$ref' => '#/components/schemas/ResourceDigests'
        run_test! do |response|
          digests = JSON.parse(response.body)
          by_noid = digests.index_by { |d| d['noid'] }
          expect(by_noid.keys).to contain_exactly(community.noid, collection.noid)
          expect(by_noid[community.noid]).to include(
            'id' => community.noid, 'klass' => 'Community', 'title' => 'Root Community', 'tombstoned' => false
          )
          expect(by_noid[collection.noid]).to include('klass' => 'Collection', 'title' => 'Child Collection')
        end
      end

      response '200', 'tombstoned resources are kept but flagged' do
        let(:body) { { ids: [work.noid] } }
        before do
          work.tombstoned = true
          Atlas.persister.save(resource: work)
        end
        schema '$ref' => '#/components/schemas/ResourceDigests'
        run_test! do |response|
          digests = JSON.parse(response.body)
          expect(digests.size).to eq(1)
          expect(digests.first).to include('noid' => work.noid, 'tombstoned' => true)
        end
      end

      response '200', 'empty id list returns an empty array' do
        let(:body) { { ids: [] } }
        schema '$ref' => '#/components/schemas/ResourceDigests'
        run_test! do |response|
          expect(JSON.parse(response.body)).to eq([])
        end
      end
    end
  end

  path '/resources/{id}/reindex', openapi_spec: OpenapiDocument::INTERNAL do
    parameter name: :id, in: :path, type: :string, description: 'NOID of any resource'

    post 'Re-project a resource\'s Solr doc (system-only)' do
      tags 'Resources'
      response_texts(
        '204' => 'The resource\'s Solr document is re-projected from its current state.',
        '404' => 'No resource has that NOID.',
        '403' => 'The caller is neither the system user nor an admin.'
      )
      produces 'application/json'
      description <<~DESC
        Operational, **system-gated** Solr re-projection. Re-derives the
        resource's Solr doc from the current Postgres/OCFL source of truth — no
        lifecycle transition, no audit event, no optimistic-lock bump. This is
        the supported lever after an indexer ships or changes (e.g.
        `classification_ssim`) and an already-finalized resource carries a
        stale/empty projection; previously the only option was to abuse a
        lifecycle transition (`POST /works/{id}/complete`). Idempotent.

        Requires the system bearer token paired with the system `User:` NUID
        header; any non-system caller is rejected (401/403). Unknown id → 404.
      DESC

      let!(:system_user) do
        User.create!(email: 'system@example.com', password: SecureRandom.hex(16),
                     nuid: '000000000', role: :system)
      end
      let(:system_token) { 'test-system-token' }
      before do
        allow(Rails.application.credentials).to receive(:system_token).and_return(system_token)
      end
      let(:Authorization) { "Bearer #{system_token}" }
      let(:User) { "NUID #{system_user.nuid}" }

      response '204', 'resource re-projected from current state' do
        let(:id) { work.noid }
        before do
          # Manufacture drift: add a page FileSet to the still-in-progress Work.
          # FileSetCreator only re-projects a *completed* Work, so the Work's
          # own Solr doc keeps an empty classification_ssim — exactly the
          # stale-projection case this endpoint repairs.
          FileSetCreator.call(work_id: work.noid, classification: Classification.image)
          expect(classification_in_solr(work)).to be_nil
        end
        run_test! do |response|
          expect(response.body).to be_blank
          expect(classification_in_solr(work)).to contain_exactly('Image')
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        run_test!
      end

      response '403', 'non-system caller is rejected' do
        let!(:standard) do
          User.create!(email: 'sue@example.edu', password: SecureRandom.hex(16),
                       nuid: '009999999', role: :standard)
        end
        let(:id) { work.noid }
        # A real, authenticated non-system principal (signed Cerberus assertion,
        # verified against the suite's default keyset stub). Authorized for
        # reads/writes but not the :system-only :reindex action.
        let(:Authorization) { "Bearer #{DefaultAuthHeaders.assertion_for('009999999')}" }
        let(:User) { nil }
        run_test!
      end
    end
  end

  path '/resources/{id}/reindex_subtree', openapi_spec: OpenapiDocument::INTERNAL do
    parameter name: :id, in: :path, type: :string, description: 'NOID of any resource (subtree root)'

    post 'Re-project a resource and its full descendant subtree (system-only)' do
      tags 'Resources'
      response_texts(
        '200' => 'The number of resources re-projected: the root, its descendant containers and the Works beneath them.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Operational, **system-gated** subtree Solr re-projection. Gathers the
        resource plus its full descendant subtree — descendant containers
        (Collection/Community) **and the Works beneath them**, a deliberate
        superset of the re-parent cascade so Work-level projections like
        `classification_ssim` refresh too — and re-derives each doc from the
        current Postgres/OCFL source of truth (no lifecycle/audit/lock bump).

        Rooted at a Collection it refreshes that Collection's contents; rooted
        at the top Community it backfills the whole repository. **Synchronous**
        by design — for a pathologically large subtree the caller roots lower or
        drives the cascade in chunks. Idempotent. Returns the count re-projected.
        Non-system callers are rejected (401/403); unknown id → 404.
      DESC

      let!(:system_user) do
        User.create!(email: 'system@example.com', password: SecureRandom.hex(16),
                     nuid: '000000000', role: :system)
      end
      let(:system_token) { 'test-system-token' }
      before do
        allow(Rails.application.credentials).to receive(:system_token).and_return(system_token)
      end
      let(:Authorization) { "Bearer #{system_token}" }
      let(:User) { "NUID #{system_user.nuid}" }

      response '200', 'subtree re-projected; descendant Works refreshed' do
        let(:id) { collection.noid }
        before do
          # Drift the descendant Work (see single-reindex note). The subtree
          # gather must reach this Work, not just the Collection container.
          FileSetCreator.call(work_id: work.noid, classification: Classification.image)
          expect(classification_in_solr(work)).to be_nil
        end
        schema type: :object, properties: { reindexed: { type: :integer } }, required: %w[reindexed]
        run_test! do |response|
          # Collection (root container) + its member Work.
          expect(JSON.parse(response.body)['reindexed']).to eq(2)
          expect(classification_in_solr(work)).to contain_exactly('Image')

          # Idempotent: a re-run converges to the same set and same projection.
          post "/resources/#{collection.noid}/reindex_subtree",
               headers: { 'Authorization' => "Bearer #{system_token}", 'User' => "NUID #{system_user.nuid}" }
          expect(JSON.parse(response.body)['reindexed']).to eq(2)
          expect(classification_in_solr(work)).to contain_exactly('Image')
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        run_test!
      end
    end
  end

  path '/resources/{id}/descendant_works' do
    parameter name: :id, in: :path, type: :string, description: 'NOID of any resource (subtree root)'

    get 'Every Work beneath a resource, flattened (gated, paginated)' do
      tags 'Resources'
      response_texts(
        '200' => 'One page of the Works beneath the resource that the caller may read.',
        '404' => 'No resource has that NOID.'
      )
      produces 'application/json'
      description <<~DESC
        Resolves a resource's full descendant subtree to the Works it contains,
        at any depth — the structural counterpart to
        `GET /compilations/{id}/contents`. Same row shape, but the Works come
        from the resource's own subtree rather than a Set.

        Gated per-Work to what the caller may read: public, one of the caller's
        read or edit groups, the caller as an edit user, or the caller as the
        depositor. Admins see everything. So a restricted Work never leaks via
        the subtree, and one the caller can edit is never hidden. Tombstoned
        works are dropped. Only Works that sit in the subtree count; pass
        `include_linked=true` to add Works linked into it from elsewhere
        (`GET /works/{id}/linked_members`). Paged with `page` and `per_page`
        (default 25, at most 100).
      DESC
      paginated per_page: true, shape: :search
      parameter name: :include_linked, in: :query, type: :boolean, required: false,
                description: 'Also include Works linked into the subtree from elsewhere; false by default'

      response '200', 'descendant works (transitively flattened, gated, paginated)' do
        schema '$ref' => '#/components/schemas/DescendantWorks'
        let(:id) { community.noid }
        let(:page) { nil }
        let(:per_page) { nil }
        let(:include_linked) { nil }
        before { work } # materialize community → collection → work
        run_test! do |response|
          payload = JSON.parse(response.body)
          expect(payload['works'].pluck('noid')).to include(work.noid)
          expect(payload['works'].first).to include('klass' => 'Work')
          expect(payload['pagination']).to include('page' => 1)
        end
      end

      response '404', 'unknown id' do
        let(:id) { 'does-not-exist' }
        let(:page) { nil }
        let(:per_page) { nil }
        let(:include_linked) { nil }
        run_test!
      end
    end
  end

  # Gating + structure — driven with an explicit principal matrix (guest /
  # read-group member), so the per-Work ACL and the structural-vs-linked
  # distinction are proven directly rather than through the admin-bypass
  # default. Fixtures mirror the /compilations/{id}/contents contents spec.
  describe 'GET /resources/:id/descendant_works (gating + structure)', default_auth: false do
    let(:reader_group) { 'northeastern:drs:test-readers' }

    let!(:guest_user) do
      User.create!(email: 'guest@example.com', password: SecureRandom.hex(16), role: :guest)
    end
    let!(:reader) do
      User.create!(email: 'reader@example.com', password: SecureRandom.hex(16),
                   nuid: '000000002', role: :standard, groups: [reader_group])
    end

    # The containers are public: the endpoint gates the ROOT on :read before it
    # flattens, so a caller who cannot see the container cannot enumerate what
    # is inside it. Per-Work gating below is what these examples exercise.
    let!(:community) { Atlas.persister.save(resource: Community.new(read_groups: ['public'])) }
    let!(:collection) do
      Atlas.persister.save(resource: Collection.new(a_member_of: community.id, read_groups: ['public']))
    end
    let!(:nested) do
      Atlas.persister.save(resource: Collection.new(a_member_of: collection.id, read_groups: ['public']))
    end
    let!(:other_collection) do
      Atlas.persister.save(resource: Collection.new(a_member_of: community.id, read_groups: ['public']))
    end

    let!(:work_in_collection) do
      Atlas.persister.save(resource: Work.new(a_member_of: collection.id, read_groups: ['public']))
    end
    let!(:nested_work) do
      Atlas.persister.save(resource: Work.new(a_member_of: nested.id, read_groups: ['public']))
    end
    let!(:private_work) do
      Atlas.persister.save(resource: Work.new(a_member_of: collection.id, read_groups: [reader_group]))
    end
    let!(:tombstoned_work) do
      Atlas.persister.save(resource: Work.new(a_member_of: collection.id, read_groups: ['public'],
                                              tombstoned: true))
    end
    let!(:stray_work) do
      Atlas.persister.save(resource: Work.new(a_member_of: other_collection.id, read_groups: ['public']))
    end
    let!(:linked_work) do
      Atlas.persister.save(resource: Work.new(a_member_of:        other_collection.id,
                                              a_linked_member_of: [collection.id],
                                              read_groups:        ['public']))
    end

    def descendant_noids(response)
      JSON.parse(response.body)['works'].pluck('noid')
    end

    it 'flattens the subtree transitively, gated to the caller, minus tombstones' do
      get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(reader.nuid)
      expect(response).to have_http_status(:ok)
      expect(descendant_noids(response)).to contain_exactly(
        work_in_collection.noid, # direct member of the root collection
        nested_work.noid,        # transitive: under a nested sub-collection
        private_work.noid        # visible via the reader's group
      )
      expect(descendant_noids(response))
        .not_to include(tombstoned_work.noid, stray_work.noid, linked_work.noid)
    end

    it 'hides works the caller may not read (guest sees public only)' do
      get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(nil)
      expect(response).to have_http_status(:ok)
      noids = descendant_noids(response)
      expect(noids).to contain_exactly(work_in_collection.noid, nested_work.noid)
      expect(noids).not_to include(private_work.noid)
    end

    describe 'edit rights imply read' do
      let(:staff) do
        User.create!(email: 'staff@example.com', password: SecureRandom.hex(16),
                     nuid: '000000003', role: :privileged, groups: [Permissions::STAFF_EDIT_GROUP])
      end
      let(:depositor) do
        User.create!(email: 'depositor@example.com', password: SecureRandom.hex(16),
                     nuid: '000000005', role: :standard, groups: [])
      end
      # Readable by nobody's read group: reachable only through an edit grant.
      let!(:staff_edited_work) do
        Atlas.persister.save(resource: Work.new(a_member_of: collection.id, read_groups: [],
                                                edit_groups: [Permissions::STAFF_EDIT_GROUP]))
      end
      let!(:deposited_work) do
        Atlas.persister.save(resource: Work.new(a_member_of: collection.id, read_groups: [],
                                                depositor: depositor.nuid))
      end

      it 'lists a Work to a caller whose group may only edit it' do
        get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(staff.nuid)
        expect(descendant_noids(response)).to include(staff_edited_work.noid)
        expect(descendant_noids(response)).not_to include(deposited_work.noid)
      end

      it "lists a depositor's own private Work to them" do
        get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(depositor.nuid)
        expect(descendant_noids(response)).to include(deposited_work.noid)
        expect(descendant_noids(response)).not_to include(staff_edited_work.noid)
      end

      it 'still hides both from a caller with neither' do
        get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(reader.nuid)
        expect(descendant_noids(response)).not_to include(staff_edited_work.noid, deposited_work.noid)
      end
    end

    it 'is structural by default; ?include_linked=true unions linked members' do
      get "/resources/#{collection.noid}/descendant_works", headers: signed_auth_headers(nil)
      expect(descendant_noids(response)).not_to include(linked_work.noid)

      get "/resources/#{collection.noid}/descendant_works?include_linked=true", headers: signed_auth_headers(nil)
      expect(descendant_noids(response)).to include(linked_work.noid)
    end

    it 'paginates Solr-side (page/per_page)' do
      get "/resources/#{collection.noid}/descendant_works?per_page=2&page=1",
          headers: signed_auth_headers(reader.nuid)
      payload = response.parsed_body
      expect(payload['works'].length).to eq(2)
      expect(payload['pagination']).to eq('total' => 3, 'page' => 1, 'per_page' => 2, 'pages' => 2)
    end
  end
end
