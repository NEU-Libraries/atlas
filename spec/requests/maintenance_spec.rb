# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'Maintenance', type: :request do
  path '/maintenance' do
    get 'Read the repository-wide read-only window' do
      tags 'Maintenance'
      response_texts(
        '200' => 'The state of the read-only window.'
      )
      operationId 'maintenance_show'
      produces 'application/json'
      description <<~D
        The state of the repository-wide read-only window. Any caller may read
        it, a guest included, and it is answered even while the window is open
        — a client that could not read the flag could not honour it.

        While `read_only` is true every write-shaped action is refused with a
        `503` carrying `error: "read_only_mode"` and a `Retry-After` header.
      D

      response '200', 'window state' do
        schema '$ref' => '#/components/schemas/MaintenanceMode'
        run_test! do |response|
          expect(JSON.parse(response.body)['read_only']).to be(false)
        end
      end
    end

    put 'Open or close the repository-wide read-only window' do
      internal_operation!
      tags 'Maintenance'
      response_texts(
        '200' => 'The state of the read-only window after the request.'
      )
      operationId 'maintenance_update'
      consumes 'application/json'
      produces 'application/json'
      description <<~D
        Open (`read_only: true`) or close (`read_only: false`) the window.
        Restricted to the system principal and admins.

        `source` names which door is acting. A `deploy` close is refused —
        silently, leaving the window standing and reporting the unchanged state —
        when an `operator` opened the window, so a deploy that finishes cannot
        close a window a human opened by hand. An `operator` close clears either.

        This is the one action the read-only floor exempts; an open window has to
        stay closable.
      D
      parameter name: :body, in: :body, schema: {
        type:       :object,
        properties: {
          read_only:   { type: :boolean },
          source:      { type: :string, enum: %w[operator deploy] },
          message:     { type: :string },
          retry_after: { type: :integer }
        },
        required:   %w[read_only]
      }

      response '200', 'window opened' do
        schema '$ref' => '#/components/schemas/MaintenanceMode'
        let(:body) { { read_only: true, source: 'operator', message: 'Back at 10:00' } }
        run_test! do |response|
          parsed = JSON.parse(response.body)
          expect(parsed['read_only']).to be(true)
          expect(parsed['source']).to eq('operator')
          expect(parsed['message']).to eq('Back at 10:00')
          expect(parsed['since']).to be_present
        end
      end
    end
  end

  path '/reset', openapi_spec: OpenapiDocument::INTERNAL do
    get 'Reset development/test state' do
      tags 'Maintenance'
      response_texts(
        '204' => 'The development or test state is wiped and reseeded.'
      )
      operationId 'maintenance_reset'
      security []
      description <<~D
        Wipes the database, the Solr index, the OCFL storage roots and the
        response cache, then seeds the fixture users and a Person, with a
        personal root, for the staff (000000002) and admin (000000004)
        fixtures. Refuses to run in
        production, and during a maintenance window. In staging it needs
        `Authorization: Bearer <system_token>`, checked without a `User`
        header; development and test need no credential. Every refusal is a
        404. `rake reset:clean` runs the same wipe without this route.

        **Internal endpoint — do not call from clients.** Used by test
        harnesses and developer-environment seeders.
      D

      response '204', 'state reset' do
        # The seeded Persons reach Solr and OCFL, which the fixture transaction
        # does not roll back.
        after { Atlas.persister.wipe! }

        run_test!
      end
    end
  end
end
