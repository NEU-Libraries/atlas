# frozen_string_literal: true

require 'rails_helper'

# A replay authorizes the target the request names, which need not be the
# resource the key recorded, so the replay itself must answer as that
# resource's show would.
RSpec.describe 'Idempotent replay of a stored resource', type: :request do
  after { Atlas.persister.wipe! }

  let(:caller_nuid) { '000000081' }
  let!(:standard) do
    User.create!(email: 'replay@example.invalid', password: SecureRandom.hex(16),
                 nuid: caller_nuid, name: 'Replay, Rae', role: :standard, groups: [])
  end

  # Where the caller can still write, so the request's own check passes.
  let(:own_collection) do
    c = CollectionCreator.call(parent_id: public_community!.noid)
    c.edit_users = [caller_nuid]
    Atlas.persister.save(resource: c)
  end

  # A private Work the caller no longer has any grant on.
  let(:lost_work) do
    w = WorkCreator.call(parent_id: CollectionCreator.call(parent_id: public_community!.noid).noid)
    w.read_groups = []
    Atlas.persister.save(resource: w)
  end

  def key_for(resource)
    IdempotencyKey.create!(user: standard, key: SecureRandom.uuid,
                           resource_type: resource.class.name, resource_noid: resource.noid).key
  end

  def replay(path, body, key)
    post path, params:  body.to_json,
               headers: signed_auth_headers(caller_nuid).merge('Content-Type'    => 'application/json',
                                                               'Idempotency-Key' => key)
  end

  it 'refuses a Work replay once the caller may not read the Work' do
    replay('/works', { collection_id: own_collection.noid }, key_for(lost_work))

    expect(response).to have_http_status(:forbidden)
  end

  # A blank work_id authorizes the Work class, which any standard user passes.
  it 'refuses a Blob replay with a blank work_id once the caller may not read the Blob' do
    blob = BlobCreator.call(work_id: lost_work.noid, original_filename: 'example.bin',
                            path: Rails.root.join('spec/fixtures/files/example.bin').to_s)

    replay('/files', { work_id: '' }, key_for(blob))

    expect(response).to have_http_status(:forbidden)
  end

  it 'answers a tombstoned Work with the stub, not the full record' do
    work = WorkCreator.call(parent_id: own_collection.noid, depositor: caller_nuid)
    work.tombstoned = true
    work = Atlas.persister.save(resource: work)

    replay('/works', { collection_id: own_collection.noid }, key_for(work))

    expect(response).to have_http_status(:gone)
    expect(response.parsed_body.fetch('work').keys)
      .to contain_exactly('id', 'title', 'permanent_url', 'tombstoned', 'tombstoned_at', 'tombstone_reason')
  end
end
