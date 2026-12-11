# frozen_string_literal: true

# Works
# rubocop:disable Metrics/ClassLength
# Slightly over the class-length bar because of the depositor-resolution
# helpers (proxy_uploader_nuid, depositor_nuid). Extracting them to a separate
# object would overweight the indirection vs. the work they do.
class WorksController < ApplicationController
  include LazyPagination
  include IdempotentCreate
  include DelegateUris
  include StaleObjectRetry
  include LinkedMembers
  include WorkAssociations
  include Auditable
  include ParentScopedCreate
  include CachedResponses
  include SuppliedLegacyPid

  # The operator monitoring filters on GET /works, each an exact match on a
  # Work lifecycle flag. An absent param means "no filtering" on that flag, so
  # ?in_progress=false stays distinguishable from omitting it; supplying both
  # narrows to the Works that satisfy each.
  INDEX_FILTER_FLAGS = %i[in_progress incomplete].freeze

  # The unfiltered roll of every Work, operator monitoring only (see
  # INDEX_FILTER_FLAGS). :index_all is granted to nobody but :admin, via the
  # manage :all wildcard — a paginated list cannot honour the per-resource read
  # gate without resolving the ACL of every row, and no caller needs it to.
  # Callers wanting a scoped list use /resources/:id/descendant_works, which is
  # gated in Solr.
  def index
    authorize! :index_all, Work
    @pagination, @works = paginate_model(Work, filters: index_filters)
    MODSPreloader.call(resources: @works)
  end

  def show
    work = Work.find(params.expect(:id))
    authorize! :read, work || Work
    return render_absent(Work, root: :work) if work.nil?
    return render_tombstone_stub(work, root: :work) if tombstone_withheld?(work)

    cached_render('works.show', work, audience: caller_audience) do
      @work = work.decorate
      render :show, status: (@work.tombstoned ? :gone : :ok)
    end
  end

  # A Work always has a parent Collection, so a blank or unresolvable
  # collection_id is a 404. The container check runs only on the branch that
  # actually creates: a replay writes nothing and can only return a resource
  # this same caller already created (keys are scoped per user), so making it
  # depend on the parent still being there would add a failure mode to the
  # retry path bulk deposit relies on.
  def create
    authorize! :create, Work

    if (record = find_idempotency_record(Work))
      @work = Work.find(record.resource_noid)&.decorate
      return render_idempotent_resource(@work)
    end

    handle     = supplied_handle
    legacy_pid = supplied_legacy_pid(Work)
    parent     = authorized_create_parent(params[:collection_id])
    return head(:not_found) if parent.nil?

    @work = create_work(parent, handle, legacy_pid)
    record_idempotency_key!(@work.noid, Work)
  end

  def mods
    work = Work.find(params.expect(:id))
    authorize! :read, work || Work
    return head(:not_found) if work.nil? || work.mods.nil?

    refuse_tombstoned!(work)
    cached_render(format_scope('works.mods'), work) do
      @work = work.decorate
      render :mods
    end
  end

  # CSL-JSON, from the access copy and never the XML: an MCP client asks for it
  # often. See docs/citation.md.
  def citation
    work = Work.find(params.expect(:id))
    authorize! :read, work || Work
    return head(:not_found) if work.nil?

    refuse_tombstoned!(work)
    cached_render('works.citation', work) do
      @work = work
      @citation = Citation.new(work)
      render :citation
    end
  end

  # Work-level METS (physical structMap — the preservation record of page
  # order). Built at /complete; 404 until then.
  def mets
    work = Work.find(params.expect(:id))
    authorize! :read, work || Work
    return head(:not_found) if work.nil?

    # The tombstone first, as on FileSet METS: a withdrawn Work answers 410
    # whether or not it was ever completed.
    refuse_tombstoned!(work)
    return head(:not_found) if work.mets.nil?

    cached_render('works.mets', work) do
      @work = work
      render :mets
    end
  end

  def assets
    @work = Work.find(params.expect(:id))
    authorize! :read, @work || Work
    return head(:not_found) if @work.nil?

    refuse_tombstoned!(@work)

    cached_render('works.assets', @work, audience: asset_audience) do
      render_assets
    end
  end

  # Sibling of #assets that preserves FileSet grouping and order — the read
  # a IIIF manifest assembler needs. #assets flattens; this returns one
  # entry per page-bearing FileSet, position ASC.
  def file_sets
    @work = Work.find(params.expect(:id))
    authorize! :read, @work || Work
    return head(:not_found) if @work.nil?

    refuse_tombstoned!(@work)

    cached_render('works.file_sets', @work, audience: asset_audience) do
      render_file_sets
    end
  end

  # Revision dates without attribution, under the Work's own read gate; the
  # attributed history stays behind :read_versions. Uncached: a replace saves
  # the Blob, not the Work, so nothing would evict a body keyed on the Work.
  def file_revisions
    @work = Work.find(params.expect(:id))
    authorize! :read, @work || Work
    return head(:not_found) if @work.nil?

    refuse_tombstoned!(@work)

    @revisions = DownloadableAssetsQuery.call(work: @work).filter_map do |asset, _file_set|
      next unless asset.is_a?(Blob) && asset.file_identifiers.size > 1

      [asset, BinaryVersionHistory.revision_dates(blob: asset)]
    end
  end

  # The only read that names a tombstoned FileSet, so Restore stays reachable
  # after the page that tombstoned it is gone. A separate route rather than a
  # flag on #assets keeps tombstoned files off the public download listing and
  # out of its response cache; the gate is the tier that may tombstone one.
  def tombstoned_assets
    @work = Work.find(params.expect(:id))
    authorize! :read_tombstoned, @work || Work
    return head(:not_found) if @work.nil?

    render_assets(tombstoned: true)
  end

  # Never re-hashes the bytes: on a large file that would hold a worker for
  # minutes. Fixity is the rake task's and bin/ocfl-health's job; see
  # docs/work-health.md. Not response-cached, because a repair changes it.
  def health_check
    work = Work.find(params.expect(:id))
    authorize! :read_health, work || Work
    return head(:not_found) if work.nil?

    @report = WorkHealthCheck.call(noid: work.noid, fixity: false)
    render :health_check
  end

  def update_image_derivatives
    with_stale_object_retry do
      @work = Work.find(params.expect(:id))
      authorize! :update_image_derivatives, @work
      return head(:not_found) if @work.nil?

      refuse_tombstoned!(@work)

      apply_image_derivative_uris(resource_id: @work.id)
    end

    @work = Work.find(@work.id).decorate
    render :show
  end

  # Replace the Work's per-tier derivative-visibility policy (see
  # TierVisibility) — which Grouper groups may fetch the small / medium / large
  # / service (deep-zoom) renditions. Unlike its Delegate-URI siblings this is a
  # rights edit, so it is NOT wrapped in with_stale_object_retry (silently
  # retrying would clobber a concurrent operator's different intent — the 409
  # surfaces instead) and it emits a `permissions` audit row. The updater
  # validates the two invariants (tier ⊆ Work, and visibility narrows with
  # resolution) and 422s on violation before persisting.
  def update_derivative_permissions
    @work = Work.find(params.expect(:id))
    authorize! :update_derivative_permissions, @work
    return head(:not_found) if @work.nil?

    refuse_tombstoned!(@work)

    before = @work.derivative_permissions_map
    @work  = DerivativePermissionsUpdater.call(work: @work, policy: derivative_permissions_body)
    audit!(resource: @work, action: 'update', change_type: 'permissions',
           payload: { before: before, after: @work.derivative_permissions_map, source: 'derivative_permissions' })
    @work = @work.decorate
    render :show
  end

  # Receive the Work-level aggregate of Cerberus-extracted document text and
  # store it in WorkFullText, beside the Work rather than in it. The save that
  # follows re-projects it onto the Work's Solr doc through FullTextIndexer and
  # evicts the cached responses. Empty or absent text clears it. The response
  # omits the text (a long PDF is MBs): it is read back only through Solr.
  def update_full_text
    with_stale_object_retry do
      @work = Work.find(params.expect(:id))
      authorize! :update_full_text, @work
      return head(:not_found) if @work.nil?

      refuse_tombstoned!(@work)

      WorkFullText.store(work_id: @work.id, text: params[:text].to_s)
      @work = Atlas.persister.save(resource: @work)
    end

    @work = Work.find(@work.id).decorate
    render :show
  end

  def complete
    with_stale_object_retry do
      @work = Work.find(params.expect(:id))
      authorize! :complete, @work
      return head(:not_found) if @work.nil?

      refuse_tombstoned!(@work)

      @work.in_progress = false
      @work = Atlas.persister.save(resource: @work).decorate
    end
    # The Work is saved complete from here on, so a METS conflict must not
    # abandon the handle and the audit row: it is held and raised last, and a
    # second call rebuilds the METS. See docs/write-safety.md.
    mets_conflict = rebuild_mets_holding_conflict
    # Mint the persistent identifier last, and reassign because the response
    # renders the handle. HandleMinter is best-effort: it reloads past the
    # METS write, skips a Work that already has a handle, and swallows a
    # handle-server outage — /complete cannot be allowed to fail on an
    # external service it does not need to have succeeded.
    @work = HandleMinter.call(work: @work).decorate
    audit!(resource: @work, action: 'complete', change_type: 'lifecycle')
    raise mets_conflict if mets_conflict
  end

  # Flag a Work whose enrichment pipeline gave up (see Work#incomplete). The
  # reason is a machine token Atlas stores unvalidated; a blank or absent one
  # still sets the flag, because the caller is a job already on its own
  # failure path and a 422 here would fail that failure handler. Idempotent —
  # the last reason wins — so it is safe under the retry wrapper. No audit
  # row: this is machine-set derived state that a later successful run clears
  # by itself, like the thumbnail and full-text setters.
  def mark_incomplete
    with_stale_object_retry do
      @work = Work.find(params.expect(:id))
      authorize! :mark_incomplete, @work
      return head(:not_found) if @work.nil?

      refuse_tombstoned!(@work)

      @work.incomplete        = true
      @work.incomplete_reason = params[:reason].presence
      @work = Atlas.persister.save(resource: @work).decorate
    end
    render :show
  end

  # Clear the flag and its reason together — the repair half of the pair,
  # called when a later run of the same job succeeds.
  def clear_incomplete
    with_stale_object_retry do
      @work = Work.find(params.expect(:id))
      authorize! :clear_incomplete, @work
      return head(:not_found) if @work.nil?

      refuse_tombstoned!(@work)

      @work.incomplete        = false
      @work.incomplete_reason = nil
      @work = Atlas.persister.save(resource: @work).decorate
    end
    render :show
  end

  private

    def rebuild_mets_holding_conflict
      WorkMETSRebuilder.call(work: @work)
      nil
    rescue Valkyrie::Persistence::StaleObjectError => e
      e
    end

    # Pair each downloadable member with its FileSet so the flattened view can
    # surface the FileSet's NOID and classification per asset. Members come
    # from one batched read for every FileSet at once: a many-page Work would
    # otherwise cost a query per page.
    def render_assets(tombstoned: false)
      @embargo_withheld = uri_withheld?(@work)
      @assets = DownloadableAssetsQuery.call(work: @work, tombstoned: tombstoned)
      render(tombstoned ? :tombstoned_assets : :assets)
    end

    def render_file_sets
      @embargo_withheld = uri_withheld?(@work)
      pages  = @work.page_file_sets.reject(&:tombstoned)
      assets = PageAssetsQuery.call(file_sets: pages)
      @pages = pages.map { |fs| [fs, assets.fetch(fs.id.to_s, [])] }
      render :file_sets
    end

    # The submitted tier policy, read straight from the JSON body rather than
    # `params` — ParamsWrapper mirrors the body under a `work` key that would
    # otherwise look like an unknown tier. Reading raw keeps unknown tier keys
    # visible to the updater (so a typo is rejected, not silently dropped).
    def derivative_permissions_body
      JSON.parse(request.raw_post.presence || '{}')
    rescue JSON::ParserError
      {}
    end

    # A blank value counts as absent, not as "match works whose flag is nil".
    # `?in_progress=` is what a caller sends when it builds the query string
    # from an unset variable, and casting that empty string gives nil, which
    # matches no Work at all — an empty list reads as "nothing is stuck" and
    # would be a lie. `to_s` keeps a literal false readable as false.
    def index_filters
      INDEX_FILTER_FLAGS.each_with_object({}) do |flag, filters|
        next if params[flag].to_s.blank?

        filters[flag] = ActiveModel::Type::Boolean.new.cast(params[flag])
      end
    end

    # The hands-on-keyboard actor for this create. Under acting-as the
    # On-Behalf-Of header is present and there is NO hands-on-keyboard
    # stamp — the deposit reads as pure impersonation (proxy_uploader left
    # null, admin recorded only in the AuditEvent). Otherwise the
    # authenticated caller is the proxy_uploader. (The creator also nulls it
    # defensively to defeat parent-permission inheritance.)
    # TODO: XML
    def create_work(parent, handle, legacy_pid)
      WorkCreator.call(
        parent_id:         parent.noid,
        proxy_uploader:    proxy_uploader_nuid,
        depositor:         depositor_nuid(parent),
        actor_nuid:        @current_user&.nuid,
        on_behalf_of_nuid: @on_behalf_of,
        handle:            handle,
        legacy_pid:        legacy_pid
      )
    end

    # A handle is an identity claim, so sending one is gated on its own verb,
    # before anything is created. Present but blank still reaches WorkCreator,
    # which refuses it rather than leaving the Work to be minted. See
    # docs/handles.md.
    def supplied_handle
      return nil unless params.key?(:handle)

      authorize! :supply_handle, Work
      params[:handle].to_s
    end

    def proxy_uploader_nuid
      return nil if @on_behalf_of.present?

      @current_user&.nuid
    end

    # The intellectual owner. Resolution order:
    #   1. explicit form param, within DepositorParam's allow-list (the in-band proxy radio supplies the
    #      parent collection's depositor; acting-as sends depositor = target).
    #   2. acting-as target (On-Behalf-Of) — the deposit is attributed to T.
    #   3. parent collection's default depositor (the anonymous-batch
    #      shape — points the collection at the :anonymous user and
    #      every Work inherits).
    #   4. proxy_uploader (self-deposit fallback).
    def depositor_nuid(parent)
      requested = requested_depositor(parent)
      return requested if requested
      return @on_behalf_of      if @on_behalf_of.present?
      return parent.depositor   if parent&.depositor.present?

      proxy_uploader_nuid
    end
end
# rubocop:enable Metrics/ClassLength
