# frozen_string_literal: true

require 'rails_helper'

# A depositor holds edit rights, so naming one on create is a grant. Below the
# admin and :system, a caller may name only an owner the deposit could have had
# anyway: themselves, the parent's depositor, or nobody.
RSpec.describe 'Naming a depositor on create', type: :request do
  after { Atlas.persister.wipe! }

  let(:caller_nuid) { '000000071' }
  let(:other_nuid)  { '000000072' }
  let!(:standard) do
    User.create!(email: 'depositor-param@example.invalid', password: SecureRandom.hex(16),
                 nuid: caller_nuid, name: 'Param, Depositor', role: :standard, groups: [])
  end

  let(:community) do
    c = CommunityCreator.call(depositor: other_nuid)
    c.edit_users = [caller_nuid]
    Atlas.persister.save(resource: c)
  end

  let(:collection) do
    c = CollectionCreator.call(parent_id: community.noid, depositor: other_nuid)
    c.edit_users = [caller_nuid]
    Atlas.persister.save(resource: c)
  end

  def create(path, body)
    post path, params:  body.to_json,
               headers: signed_auth_headers(caller_nuid).merge('Content-Type' => 'application/json')
  end

  def created_depositor(key)
    response.parsed_body.fetch(key)['depositor']
  end

  describe 'a standard caller' do
    it 'refuses another NUID on a top-level Community, writing nothing' do
      communities = -> { Atlas.query.count_all_of_model(model: Community) }

      expect { create('/communities', depositor: other_nuid) }.not_to(change(&communities))
      expect(response).to have_http_status(:forbidden)
    end

    it 'refuses the People Community sentinel' do
      create('/communities', depositor: PersonalRootCreator::PEOPLE_COMMUNITY_DEPOSITOR)

      expect(response).to have_http_status(:forbidden)
    end

    it 'refuses another NUID on a Collection' do
      create('/collections', parent_id: community.noid, depositor: '000000073')

      expect(response).to have_http_status(:forbidden)
    end

    it 'refuses another NUID on a Work' do
      create('/works', collection_id: collection.noid, depositor: '000000073')

      expect(response).to have_http_status(:forbidden)
    end

    it 'may name themselves' do
      create('/communities', depositor: caller_nuid)

      expect(response).to have_http_status(:ok)
      expect(created_depositor('community')).to eq(caller_nuid)
    end

    it "may name the parent's depositor, which is a proxy deposit" do
      create('/works', collection_id: collection.noid, depositor: other_nuid)

      expect(response).to have_http_status(:ok)
      expect(created_depositor('work')).to eq(other_nuid)
    end

    it 'may name the unowned NUID' do
      create('/collections', parent_id: community.noid, depositor: DepositorParam::UNOWNED_NUID)

      expect(response).to have_http_status(:ok)
      expect(created_depositor('collection')).to eq(DepositorParam::UNOWNED_NUID)
    end
  end

  it 'lets the admin name anyone' do
    post '/communities', params:  { depositor: other_nuid }.to_json,
                         headers: signed_auth_headers(DefaultAuthHeaders::ADMIN_NUID)
                                  .merge('Content-Type' => 'application/json')

    expect(response).to have_http_status(:ok)
    expect(created_depositor('community')).to eq(other_nuid)
  end
end
