# frozen_string_literal: true

RSpec.describe QubeRails::Mapping do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:connection) { make_connection(account) }
  let(:customer) { Customer.create!(account: account, name: "Cedar Ridge Dental", email: "ap@cedar.example") }
  let(:signs) { Item.create!(name: "Signs") }
  let(:invoice) do
    Invoice.create!(account: account, customer: customer, number: "1043", issued_at: Time.utc(2026, 10, 24, 15))
  end
  let!(:lines) do
    [InvoiceLine.create!(invoice: invoice, item: signs, description: "Monument sign", amount: 1200),
     InvoiceLine.create!(invoice: invoice, item: nil, description: nil, amount: "87.5")]
  end
  let(:run) { make_run(invoice, connection, operation: "send_invoice") }
  let(:operation) { QuickbooksDesktop::SendInvoice.new(invoice, run) }

  describe "the operation's declarations" do
    it "sets WORKFLOW and a SLUG from the class's name" do
      expect(QuickbooksDesktop::SendInvoice::WORKFLOW).to eq("add_transaction")
      expect(QuickbooksDesktop::SendInvoice::SLUG).to eq("send_invoice")
    end

    it "finds a run's record through its model" do
      expect(QuickbooksDesktop::SendInvoice.record_for(run)).to eq(invoice)
      run.update_columns(record_id: "0")
      expect(QuickbooksDesktop::SendInvoice.record_for(run)).to be_nil
    end

    it "finds a start's record only among records_for(account)" do
      other = Invoice.create!(account: Account.create!(name: "Other"), number: "9")

      expect(QuickbooksDesktop::SendInvoice.find_for_start(account, invoice.id.to_s)).to eq(invoice)
      expect { QuickbooksDesktop::SendInvoice.find_for_start(account, other.id.to_s) }
        .to raise_error(ActiveRecord::RecordNotFound)
    end

    it "names its input block's class after the operation" do
      expect(QuickbooksDesktop::SendInvoice.input).to eq(QuickbooksDesktop::SendInvoice::Mapping)
      expect(QuickbooksDesktop::SendInvoice::Mapping.superclass).to eq(described_class)
    end

    it "says what to write when records_for isn't written" do
      expect { QubeRails::Operation.records_for(account) }
        .to raise_error(NotImplementedError, /records_for\(account\) isn't written/)
    end
  end

  describe "#input" do
    it "takes names, kinds and outcomes as strings as well as symbols" do
      strings = Class.new(QubeRails::Operation) do
        def self.name
          "QuickbooksDesktop::SendInvoiceWithStrings"
        end

        workflow "add_transaction"
        sends "invoice.create"
        model Invoice, includes: { lines: :item }
        input do
          field "ref_number", from: "number"
          field "txn_date", from: "issued_at", as: :date
          field "memo", method: :memo
          ref "customer_ref", to: "customer", qb_kind: "customer", name: "name", required: true
          qb_id "class_ref.list_id", of: "account", qb_kind: "class"
          each "invoice_line_add", from: "lines" do
            field "desc", from: "description"
            field "amount", from: "amount", as: :number
            field("other1") { |line| "line #{line.id}" }
            ref "item_ref", to: "item", qb_kind: "item", name: "name"
          end
          adds "customer", from: "customer", add: { name: "name", email: "email" }, fields: { email: "email" }
        end
        on "added", link: "invoice"

        def memo
          "Thanks, #{record.customer&.name}"
        end
      end

      expect(strings::WORKFLOW).to eq(QuickbooksDesktop::SendInvoice::WORKFLOW)
      expect(strings.new(invoice, run).input).to eq(operation.input)
      expect(strings.endings.keys).to include("added")
    end

    it "maps the record, its rows and its refs by name, leaving out nils" do
      expect(operation.input).to eq(
        operation: "invoice.create",
        params: {
          ref_number: "1043",
          txn_date: "2026-10-24",
          memo: "Thanks, Cedar Ridge Dental",
          customer_ref: { full_name: "Cedar Ridge Dental" },
          invoice_line_add: [
            { desc: "Monument sign", amount: 1200.0, other1: "line #{lines[0].id}", item_ref: { full_name: "Signs" } },
            { amount: 87.5, other1: "line #{lines[1].id}" }
          ]
        },
        adds: [{ kind: "customer", add: { name: "Cedar Ridge Dental", email: "ap@cedar.example" },
                 fields: { email: "ap@cedar.example" } }]
      )
    end

    it "refers by ListID once linked on the run's connection, and adds nothing linked" do
      connection.link(customer, qb_kind: "customer", qb_id: "80000001-1")
      connection.link(signs, qb_kind: "item", qb_id: "80000002-1")
      connection.link(account, qb_kind: "class", qb_id: "80000003-1")

      input = operation.input
      expect(input[:params][:customer_ref]).to eq(list_id: "80000001-1")
      expect(input[:params][:invoice_line_add][0][:item_ref]).to eq(list_id: "80000002-1")
      expect(input[:params][:class_ref]).to eq(list_id: "80000003-1")
      expect(input).not_to have_key(:adds)
    end

    it "nests paths with within when the workflow takes no operation body, calling the operation's helpers" do
      updater = Class.new(QubeRails::Operation) do
        workflow "upsert", slug: "update_invoice"
        input do
          qb_id "txn_id", qb_kind: "invoice"
          within "update" do
            field "memo", method: :format
            within "lines" do
              each "line", from: "lines" do
                field "desc", method: :describe
              end
            end
          end
        end

        def format
          "memo for #{record.number}"
        end

        def describe(line)
          line.description || "none"
        end
      end
      connection.link(invoice, qb_kind: "invoice", qb_id: "1F2-1")

      expect(updater.new(invoice, run).input).to eq(
        txn_id: "1F2-1",
        update: { memo: "memo for 1043", lines: { line: [{ desc: "Monument sign" }, { desc: "none" }] } }
      )
    end

    it "shares a named mapping class between operations" do
      shared = Class.new(described_class) { field "ref_number", from: "number" }
      op = Class.new(QubeRails::Operation) do
        workflow "add_transaction", slug: "shared"
        sends "invoice.create"
        input shared
      end

      expect(op.new(invoice, run).input).to eq(operation: "invoice.create", params: { ref_number: "1043" })
    end

    it "takes adds from an operation method, left out when it returns none" do
      op = Class.new(QubeRails::Operation) do
        workflow "add_transaction", slug: "computed_adds"
        sends "invoice.create"
        input do
          field "ref_number", from: "number"
          adds method: :customer_adds
        end

        def customer_adds
          return if record.number == "none"

          [{ kind: "customer", add: { name: "Walk-in #{record.number}" } }]
        end
      end

      expect(op.new(invoice, run).input).to eq(
        operation: "invoice.create", params: { ref_number: "1043" },
        adds: [{ kind: "customer", add: { name: "Walk-in 1043" } }]
      )
      invoice.number = "none"
      expect(op.new(invoice, run).input).not_to have_key(:adds)
    end

    it "refuses adds with method: and a kind, from: or add:" do
      expect { Class.new(described_class) { adds "customer", method: :customer_adds } }
        .to raise_error(ArgumentError, /adds takes method: alone/)
      expect { Class.new(described_class) { adds "customer", from: "customer" } }
        .to raise_error(ArgumentError, /adds needs a kind, from: and add:, or method:/)
    end

    it "refuses a field with no source, or two" do
      expect { Class.new(described_class) { field "memo" } }.to raise_error(ArgumentError, /one of from:, method:/)
      expect { Class.new(described_class) { field "memo", from: "number", method: :memo } }
        .to raise_error(ArgumentError, /one of from:, method:/)
    end

    it "sends a linked ref by its ListID only, and refuses a record that isn't linked" do
      op = Class.new(QubeRails::Operation) do
        workflow "add_transaction", slug: "linked_items"
        sends "invoice.create"
        input do
          each "invoice_line_add", from: "lines" do
            ref "item_ref", to: "item", qb_kind: "item", linked: true
          end
        end
      end

      expect { op.new(invoice, run).input }
        .to raise_error(QubeRails::MissingReference, "item_ref: item isn't linked to QuickBooks yet")

      connection.link(signs, qb_kind: "item_service", qb_id: "80000002-1")
      # The line without an item sends none.
      expect(op.new(invoice, run).input[:params][:invoice_line_add])
        .to eq([{ item_ref: { list_id: "80000002-1" } }, {}])
    end

    it "refuses a linked ref with a name" do
      expect { Class.new(described_class) { ref "item_ref", to: "item", qb_kind: "item", name: "name", linked: true } }
        .to raise_error(ArgumentError, /sent by its ListID/)
    end

    it "raises MissingReference for a required ref with neither a link nor a name" do
      invoice.update!(customer: nil)

      expect { operation.input }
        .to raise_error(QubeRails::MissingReference, "customer_ref: customer has no QuickBooks link and no name")
    end
  end

  describe "the handlers" do
    def event(name, changes)
      QubeRails::Backend.parse(run_body(name, run, changes))
    end

    it "links an add, updates its columns and calls its helpers, then links each ref by its path" do
      refs = { "customer_ref" => { "list_id" => "80000001-1", "type" => "customer" },
               "invoice_line_add.0.item_ref" => { "list_id" => "80000002-1", "type" => "item_service" } }
      operation.ended(event("workflow_run.completed",
                            "outcome" => "added",
                            "output" => { "record" => { "txn_id" => "1F2-1729800000", "ref_number" => "1043A" },
                                          "refs" => refs }))

      expect(invoice.reload).to have_attributes(ref_number: "1043A", status: "sent")
      expect(connection.qb_id_for(invoice, qb_kind: "invoice")).to eq("1F2-1729800000")
      expect(connection.qb_id_for(customer, qb_kind: "customer")).to eq("80000001-1")
      expect(connection.qb_id_for(signs, qb_kind: "item")).to eq("80000002-1")
    end

    it "links a records notification's records" do
      records = [{ "action" => "picked", "kind" => "customer", "paths" => ["customer_ref"],
                   "record" => { "list_id" => "80000001-1", "full_name" => "Cedar Ridge Dental", "type" => "customer" } }]
      operation.notification(event("workflow_run.notification", "name" => "records", "data" => { "records" => records }))

      expect(connection.qb_id_for(customer, qb_kind: "customer")).to eq("80000001-1")
    end

    it "updates a failure's columns, from a helper" do
      operation.failed(event("workflow_run.failed", "outcome" => "unanswered_twice"))

      expect(invoice.reload.status).to eq("failed: unanswered_twice")
    end

    it "updates nothing for an outcome it doesn't declare" do
      operation.ended(event("workflow_run.completed", "outcome" => "used_existing", "output" => {}))

      expect(invoice.reload).to have_attributes(status: nil, ref_number: nil)
    end
  end

  describe ".convert" do
    it "converts as the plan's types say, past a nil" do
      expect(described_class.convert("87.5", :number)).to eq(87.5)
      expect(described_class.convert("x", :number)).to be_nil
      expect(described_class.convert("3.9", :integer)).to eq(3)
      expect(described_class.convert(1043, :string)).to eq("1043")
      expect(described_class.convert(Date.new(2026, 10, 24), :date)).to eq("2026-10-24")
      expect(described_class.convert(nil, :date)).to be_nil
    end
  end
end
