# frozen_string_literal: true

require 'rails_helper'

# A mint without an email picks the preferred account, and the preference can
# move before the revoke, so a revoke without one must reach every account.
RSpec.describe 'DELETE /nuid across a person’s accounts', type: :request, default_auth: false do
  let(:nuid) { '000000091' }
  let!(:system_user) do
    User.find_by(role: :system) ||
      User.create!(email: 'system-revoke@example.invalid', password: SecureRandom.hex(16),
                   nuid: '000000000', name: 'System', role: :system)
  end
  let!(:staff_account) do
    User.create!(email: 'staff-revoke@example.invalid', password: SecureRandom.hex(16),
                 nuid: nuid, name: 'Two, Accounts', role: :standard, preferred: true)
  end
  let!(:student_account) do
    User.create!(email: 'student-revoke@example.invalid', password: SecureRandom.hex(16),
                 nuid: nuid, name: 'Two, Accounts', role: :standard)
  end

  def revoke(body)
    allow(Rails.application.credentials).to receive(:system_token).and_return('test-system-token')
    delete '/nuid', params:  body.to_json,
                    headers: { 'Authorization' => 'Bearer test-system-token', 'User' => "NUID #{system_user.nuid}",
                               'Content-Type' => 'application/json' }
  end

  it 'rotates every account when no email is sent' do
    before = [staff_account.jti, student_account.jti]
    student_account.make_preferred!

    revoke(nuid: nuid)

    expect(response).to have_http_status(:no_content)
    expect([staff_account.reload.jti, student_account.reload.jti]).to all(satisfy { |jti| before.exclude?(jti) })
  end

  it 'rotates only the named account when an email is sent' do
    staff_jti = staff_account.jti

    revoke(nuid: nuid, email: student_account.email)

    expect(response).to have_http_status(:no_content)
    expect(staff_account.reload.jti).to eq(staff_jti)
  end

  it 'answers 404 for a blank NUID rather than matching accounts without one' do
    revoke(nuid: '')

    expect(response).to have_http_status(:not_found)
  end
end
