# frozen_string_literal: true

module QuickbooksDesktop
  # A declared operation: its input and handlers come from its mapping block and its endings.
  class SendInvoice < QubeRails::Operation
    workflow "add_transaction"
    sends "invoice.create"
    model Invoice, includes: { lines: :item }
    adds_to_quickbooks

    mapping do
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

    on "added", link: "invoice", update: { ref_number: "output.record.ref_number" }, call: :mark_sent
    on "unanswered_twice", update: { status: { method: :failed_status } }

    def self.records_for(account)
      account.invoices
    end

    def memo
      "Thanks, #{record.customer&.name}"
    end

    def mark_sent(_event)
      record.update!(status: "sent")
    end

    def failed_status(event)
      "failed: #{event.outcome}"
    end
  end
end
