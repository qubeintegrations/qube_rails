# frozen_string_literal: true

# The shared table of when a record's page offers its start button, built from real runs and links.
RSpec.describe "SyncStatus#offer_start?" do
  vectors = JSON.parse(File.read(File.expand_path("../fixtures/start_offer_vectors.json", __dir__)))["cases"]

  run_for = {
    "sending" => { state: "running" },
    "needs_answer" => { state: "awaiting_input" },
    "done" => { state: "completed", outcome: "synced" },
    "failed" => { state: "failed" },
    "cancelled" => { state: "cancelled" }
  }.freeze

  let(:account) { Account.create!(name: "Riverbend") }
  let(:connection) { make_connection(account) }
  let(:invoice) { Invoice.create!(account: account, number: "1001") }

  # A link from an hour ago when linked, then the latest run the vector describes (none for
  # not_sent or in_quickbooks).
  def build(vector, changes)
    travel_to(1.hour.ago) { connection.link(invoice, qb_kind: "invoice", qb_id: "1F2-1") } if vector["linked"]
    changes = { state: "realtime_required" } if vector["realtime_required"]
    return unless changes

    changes = changes.merge(ended_at: Time.now) if %w[completed failed cancelled].include?(changes[:state])
    make_run(invoice, connection).update!(changes)
  end

  vectors.each do |vector|
    it vector["name"] do
      build(vector, run_for[vector["status"]])
      status = connection.sync_status(invoice, operation: "create_invoice")

      expect(status.status.to_s).to eq(vector["status"])
      expect(status.link.present?).to eq(vector["linked"])
      expect(status.run&.realtime_required? || false).to eq(vector["realtime_required"])
      expect(status.offer_start?).to eq(vector["offer_start"])
    end
  end
end
