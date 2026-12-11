# frozen_string_literal: true

# Projects a Work's derived full-document text onto its own Solr doc as the
# dedicated `full_text_tesimv` field, so Cerberus's catalog can match body-text
# queries and render the "Full Text Match" result snippet.
#
# The text is extracted Cerberus-side (pdftotext / Tika in a Solid Queue job)
# and handed to Atlas via PATCH /works/:id/full_text, which stores it in
# WorkFullText, beside the Work. This indexer is the storage→Solr half:
# it re-reads that stored value on every Work save, so the projection survives
# reset:data / reindex (Atlas is the source of truth; Cerberus never writes Solr
# directly). Mirrors ClassificationIndexer / ThumbnailIndexer's "project a
# stored value onto the Work doc" pattern; Atlas and Cerberus share one Solr
# core, so this Atlas-side write is the whole indexing path.
#
# `full_text_tesimv` is a DEDICATED extracted-text field — it carries the
# document body and nothing else. This deliberately replaces the original
# `all_text_timv` target: that name is a *catch-all* in Atlas's v2 schema (it
# concatenates ACL group names, depositor NUIDs, ids, labels, IIIF URLs, …), so
# routing body text there leaked internal data into public snippets and made
# infrastructure tokens match user searches. With a dedicated field, resources
# with no document text (Communities/Collections/Delegates/FileSets) get no
# field at all and never false-match or render a snippet.
#
# The `*_tesimv` dynamic field is text_en, stored, multi-valued, with
# termVectors/termPositions/termOffsets, so any of Solr's highlighters can use
# it. Cerberus's "Full Text Match" snippet names it in `hl.fl` and sets no
# `hl.method`. For
# body-text *search* the field must be in the request handler's `qf` (the
# blacklight-solr image owns that; it is not a copyField destination like the
# catch-all was).
#
# Empty hash for non-Works and for a Work whose text hasn't been extracted yet
# (the field appears once Cerberus PATCHes it and the Work is next saved).
class FullTextIndexer
  # Tiers whose files carry no extractable text, so a reservation on them
  # withholds nothing the field holds.
  TEXTLESS_TIERS = %i[original audio video].freeze

  attr_reader :resource

  def initialize(resource:)
    @resource = resource
  end

  def to_solr
    return {} unless resource.is_a?(Work)

    text = resource.full_text
    # An active embargo keeps the text out of the index, or a search would
    # report which words an embargoed file contains. The release sweep
    # reindexes the Work once the embargo lapses.
    return {} if text.blank? || resource.embargoed?
    # The field answers searches under the Work's read gate, so a file reserved
    # to a narrower audience would leak its words. The text does not record
    # which file it came from, so any reserved text-bearing file withholds it.
    return {} if reserved_text_file?

    { full_text_tesimv: text }
  end

  private

    def reserved_text_file?
      DownloadableAssetsQuery.call(work: resource).map(&:first).any? do |asset|
        asset.is_a?(Blob) &&
          TEXTLESS_TIERS.exclude?(TierVisibility.media_tier(asset.mime_type)) &&
          !TierVisibility.audience_subset?(Array(resource.read_groups), resource.derivative_gate_for(asset))
      end
    end
end
