# frozen_string_literal: true

RSpec.describe "An ending's link: { qb_kind:, qb_id:, edit_sequence: }" do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:connection) { make_connection(account) }
  let(:invoice) { Invoice.create!(account: account, number: "1043", issued_at: Time.utc(2026, 10, 24, 15)) }
  let(:run) { make_run(invoice, connection, operation: "send_invoice") }

  before do
    stub_const("QuickbooksDesktop::ResendInvoice", Class.new(QuickbooksDesktop::SendInvoice) do
      on "updated", link: { qb_kind: "invoice", qb_id: "output.record.txn_id",
                            edit_sequence: "output.record.edit_sequence" }
    end)
  end

  it "links the record under qb_kind, from the event's paths" do
    event = QubeRails::Backend.parse(run_body("workflow_run.completed", run,
                                              "outcome" => "updated",
                                              "output" => { "record" => { "txn_id" => "1F2-1",
                                                                          "edit_sequence" => "1729800001" } }))
    QuickbooksDesktop::ResendInvoice.new(invoice, run).ended(event)

    expect(connection.qb_id_for(invoice, qb_kind: "invoice")).to eq("1F2-1")
  end

  it "refuses a link hash without qb_kind" do
    expect { Class.new(QubeRails::Operation) { on "updated", link: { kind: "invoice", qb_id: "output.record.txn_id" } } }
      .to raise_error(ArgumentError, /link: takes qb_kind:, qb_id: and edit_sequence:, not kind/)
  end
end
