# frozen_string_literal: true

# An add's external_guid: QuBe Sync stamps it, QuickBooks echoes it on the record it added
# (output.record.external_guid), and the engine keeps it on the link beside the TxnID, so an app
# never makes or stores one. resolve_transaction takes it back to tell candidates apart.
RSpec.describe "An add's external_guid" do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:connection) { make_connection(account) }
  let(:invoice) { Invoice.create!(account: account, number: "1001") }
  let(:guid) { "{3F2504E0-4F89-11D3-9A0C-0305E82C3301}" }

  def added(run, record)
    run_body("workflow_run.completed", run, "revision" => 1, "outcome" => "added", "output" => { "record" => record })
  end

  it "is kept with the TxnID when an added ending comes in" do
    run = make_run(invoice, connection)

    QubeRails.run("run", run.id.to_s,
                  added(run, "txn_id" => "T-1", "edit_sequence" => "17", "ref_number" => "1001",
                             "external_guid" => guid))

    expect(connection.quickbooks_records.sole).to have_attributes(qb_kind: "invoice", qb_id: "T-1", external_guid: guid,
                                                                  edit_sequence: "17", name: "1001", record: invoice)
    expect(connection.qb_id_for(invoice, qb_kind: "invoice")).to eq("T-1")
    expect(connection.qb_guid_for(invoice, qb_kind: "invoice")).to eq(guid)
  end

  it "reads nil for a record with no link, or a link made without one" do
    other = Invoice.create!(account: account, number: "1002")
    connection.link(other, qb_kind: "invoice", qb_id: "T-9")

    expect(connection.qb_guid_for(invoice, qb_kind: "invoice")).to be_nil
    expect(connection.qb_guid_for(other, qb_kind: "invoice")).to be_nil
    expect(connection.qb_guid_for(other, qb_kind: "bill")).to be_nil
  end

  it "is kept per connection and kind, never globally" do
    second = make_connection(account, qube_id: "conn-q-2")
    other_guid = "{6B0C3A52-6E1A-4F43-9B1F-0D3E3E1F7A10}"
    QubeRails.run("run", (first_run = make_run(invoice, connection)).id.to_s,
                  added(first_run, "txn_id" => "T-1", "external_guid" => guid))
    QubeRails.run("run", (second_run = make_run(invoice, second)).id.to_s,
                  added(second_run, "txn_id" => "T-1", "external_guid" => other_guid))
    connection.link(invoice, qb_kind: "estimate", qb_id: "E-1", external_guid: "{00000000-0000-0000-0000-00000000000E}")

    expect(connection.qb_guid_for(invoice, qb_kind: "invoice")).to eq(guid)
    expect(second.qb_guid_for(invoice, qb_kind: "invoice")).to eq(other_guid)
    expect(connection.qb_guid_for(invoice, qb_kind: "estimate")).to eq("{00000000-0000-0000-0000-00000000000E}")
    expect(QubeRails::QuickbooksRecord.where(qb_id: "T-1").pluck(:connection_id)).to contain_exactly(connection.id,
                                                                                                    second.id)
  end

  it "stays when the same id is linked again without one, and goes when another id replaces it" do
    connection.link(invoice, qb_kind: "invoice", qb_id: "T-1", external_guid: guid)

    connection.link(invoice, qb_kind: "invoice", qb_id: "T-1", edit_sequence: "18")
    expect(connection.qb_guid_for(invoice, qb_kind: "invoice")).to eq(guid)

    connection.link(invoice, qb_kind: "invoice", qb_id: "T-2")
    expect(connection.qb_guid_for(invoice, qb_kind: "invoice")).to be_nil
  end

  describe "in an operation" do
    let(:run) { make_run(invoice, connection) }
    let(:operation) { QuickbooksDesktop::CreateInvoice.new(invoice, run) }

    it "link_added links nothing for an ending without an added record" do
      cancelled = QubeRails::Backend.parse(run_body("workflow_run.completed", run, "outcome" => "cancelled",
                                                                               "output" => { "refs" => {} }))

      expect(operation.link_added(cancelled, qb_kind: "invoice")).to be_nil
      expect(connection.quickbooks_records).to be_empty
    end

    it "transaction_keys gives a resolve's txn_id and external_guid, leaving out what isn't kept" do
      expect(operation.transaction_keys(invoice, qb_kind: "invoice")).to eq({})

      connection.link(invoice, qb_kind: "invoice", qb_id: "T-1")
      expect(operation.transaction_keys(invoice, qb_kind: "invoice")).to eq(txn_id: "T-1")

      connection.link(invoice, qb_kind: "invoice", qb_id: "T-1", external_guid: guid)
      expect(operation.transaction_keys(invoice, qb_kind: "invoice")).to eq(txn_id: "T-1", external_guid: guid)
      expect(operation.transaction_keys(nil, qb_kind: "invoice")).to eq({})
    end
  end

  it "isn't sent by the engine's dummy add: the run stamps it" do
    params = QuickbooksDesktop::CreateInvoice.new(invoice, make_run(invoice, connection)).input[:params]

    expect(params).not_to have_key(:external_guid)
  end
end
