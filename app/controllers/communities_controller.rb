# frozen_string_literal: true

# Communities
class CommunitiesController < ApplicationController
  include LazyPagination
  include CachedResponses
  include ParentScopedCreate
  include SuppliedLegacyPid
  include ScopedSearchParams

  # Container creation is intentionally left open to :system so the seed task
  # can bootstrap Communities + Collections. The :system carve-out for :create
  # lives in Ability#apply_role_abilities; it can be retired once a dedicated
  # container-creation role exists.

  # The unfiltered roll of every Community. :index_all is admin-only (via the
  # manage :all wildcard) for the same reason as WorksController#index — a
  # paginated list cannot honour the per-resource read gate row by row.
  def index
    authorize! :index_all, Community
    @pagination, @communities = paginate_model(Community)
    MODSPreloader.call(resources: @communities)
  end

  def show
    resource = Community.find(params.expect(:id))
    authorize! :read, resource || Community
    return render_absent(Community, root: :community) if resource.nil?
    return render_tombstone_stub(resource, root: :community) if tombstone_withheld?(resource)

    cached_render('communities.show', resource, audience: caller_audience) do
      @community = resource.decorate

      render :show, status: (@community.tombstoned ? :gone : :ok)
    end
  end

  # A Community may legitimately be parentless (top of tree), so a blank
  # parent_id creates a root; a given-but-unresolvable one is still a 404.
  def create
    authorize! :create, Community
    legacy_pid = supplied_legacy_pid(Community)
    parent     = authorized_create_parent(params[:parent_id])
    return head(:not_found) if parent.nil? && params[:parent_id].present?

    # TODO: XML
    @community = CommunityCreator.call(
      parent_id:         parent&.noid,
      proxy_uploader:    proxy_uploader_nuid,
      depositor:         depositor_nuid(parent),
      actor_nuid:        @current_user&.nuid,
      on_behalf_of_nuid: @on_behalf_of,
      legacy_pid:        legacy_pid
    )
  end

  def mods
    # TODO: support raw XML, in addition to JSON and HTML
    community = Community.find(params.expect(:id))
    authorize! :read, community || Community
    return head(:not_found) if community.nil? || community.mods.nil?

    refuse_tombstoned!(community)
    cached_render(format_scope('communities.mods'), community) do
      @community = community.decorate
      render :mods
    end
  end

  # Child NOIDs, filtered to the ones this caller may read. A public container
  # can hold a restricted child, and listing that child's NOID here would hand
  # back the id the gated single-resource route refuses to serve.
  def children
    resource = Community.find(params.expect(:id))
    authorize! :read, resource || Community
    return head(:not_found) if resource.nil?
    return render_tombstone_stub(resource, root: :community) if tombstone_withheld?(resource)

    @community = resource.decorate
    return render(:show, status: :gone) if @community.tombstoned

    @children = readable(@community.filtered_child_resources).map { |child| child.noid.to_s }
  end

  # Every Work and Collection beneath the Community, searched, filtered and faceted. See
  # docs/search.md#searching-within-a-scope.
  def search
    resource = Community.find(params.expect(:id))
    authorize! :read, resource || Community
    return head(:not_found) if resource.nil?
    return render_tombstone_stub(resource, root: :community) if tombstone_withheld?(resource)

    @community = resource.decorate
    return render(:show, status: :gone) if @community.tombstoned

    render_scoped_search(DescendantWorksQuery.call(
                           resource: resource, user: @current_user,
                           page: params[:page], per_page: params[:per_page],
                           include_linked: ActiveModel::Type::Boolean.new.cast(params[:include_linked]),
                           include_collections: true, search: scoped_search
                         ))
  end

  private

    # Mirror of WorksController's provenance helpers — see that file for
    # the full rationale. Communities are roots, so there's no parent
    # depositor to inherit; depositor falls back directly to the
    # proxy_uploader.
    def proxy_uploader_nuid
      return nil if @on_behalf_of.present?

      @current_user&.nuid
    end

    def depositor_nuid(parent)
      requested = requested_depositor(parent)
      return requested if requested
      return @on_behalf_of if @on_behalf_of.present?

      proxy_uploader_nuid
    end
end
