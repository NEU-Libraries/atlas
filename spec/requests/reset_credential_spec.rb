# frozen_string_literal: true

require 'rails_helper'

# Staging holds shared data and real handles, so GET /reset there needs the
# system token; development and test stay open for the bootstrap. See
# docs/availability.md.
RSpec.describe 'GET /reset credential', type: :request, default_auth: false do
  let(:token) { 'staging-system-token' }

  before do
    allow(RepositoryReset).to receive(:call)
    allow(Rails.application.credentials).to receive(:system_token).and_return(token)
  end

  def get_reset(authorization = nil)
    get '/reset', headers: authorization ? { 'Authorization' => authorization } : {}
  end

  context 'in staging' do
    before { allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new('staging')) }

    it 'resets with the system token' do
      get_reset("Bearer #{token}")

      expect(response).to have_http_status(:no_content)
      expect(RepositoryReset).to have_received(:call)
    end

    it 'answers as absent without a credential' do
      get_reset

      expect(response).to have_http_status(:not_found)
      expect(RepositoryReset).not_to have_received(:call)
    end

    it 'answers as absent with another token' do
      get_reset('Bearer not-the-system-token')

      expect(response).to have_http_status(:not_found)
      expect(RepositoryReset).not_to have_received(:call)
    end

    it 'stays closed while the system token is unset' do
      allow(Rails.application.credentials).to receive(:system_token).and_return(nil)
      get_reset('Bearer ')

      expect(response).to have_http_status(:not_found)
      expect(RepositoryReset).not_to have_received(:call)
    end
  end

  it 'stays open without a credential outside staging' do
    get_reset

    expect(response).to have_http_status(:no_content)
    expect(RepositoryReset).to have_received(:call)
  end
end
