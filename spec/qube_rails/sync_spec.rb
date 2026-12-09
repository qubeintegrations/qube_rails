# frozen_string_literal: true

# QubeRails::Sync and Connection#import_record / #delete_record, through the run's webhooks
# (QuickbooksDesktop::SyncLists in the dummy app).
RSpec.describe QubeRails::Sync do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:connection) { make_connection(account) }
  # Started a minute ago: what this run makes is "since the run started".
  let(:run) { travel_to(1.minute.ago) { make_run(account, connection, operation: "sync_lists") } }
  let(:calls) { QuickbooksDesktop::SyncLists.calls }

  before do
    QubeRails.config.operations = QubeRails.config.operations.merge("sync_lists" => "QuickbooksDesktop::SyncLists")
    calls.clear
  end

  def deliver(name, data, target: run)
    body = run_body("workflow_run.notification", target, "name" => name, "data" => data,
                                                         "delivery_id" => SecureRandom.uuid)
    QubeRails::WebhookJob.new.perform("run", target.id.to_s, body)
  end

  def page(kind, *records, target: run)
    deliver("page", { "kind" => kind, "records" => records }, target: target)
  end

  def gone(kind, qb_id, at: "2026-10-03T09:00:00-08:00", target: run, **extra)
    entry = { "type" => kind, "list_id" => qb_id }.merge(extra.transform_keys(&:to_s))
    entry["time_deleted"] = at if at
    deliver("deleted", { "lists" => [entry] }, target: target)
  end

  def cust(qb_id, modified, name: "Lone Star Supply", **extra)
    { "list_id" => qb_id, "name" => name, "full_name" => name, "edit_sequence" => "1",
      "time_modified" => modified }.merge(extra.transform_keys(&:to_s))
  end

  def item(qb_id, modified, name: "Setup fee", full_name: nil, **extra)
    { "list_id" => qb_id, "name" => name, "full_name" => full_name || name, "edit_sequence" => "1",
      "time_modified" => modified }.merge(extra.transform_keys(&:to_s))
  end

  # Saved by a run before this one.
  def earlier(&block)
    travel_to(1.hour.ago, &block)
  end

  def linked(qb_id, qb_kind: "customer")
    connection.find_linked(qb_id, qb_kind: qb_kind)
  end

  def link_row(qb_id, list: "name")
    connection.quickbooks_records.find_by(list: list, qb_id: qb_id)
  end

  # TimeModified stamps as QuickBooks writes them; the deletions are at 2026-10-03T09:00:00-08:00.
  let(:t1) { "2026-10-01T10:00:00-08:00" }
  let(:t2) { "2026-10-02T10:00:00-08:00" }
  let(:t4) { "2026-10-04T10:00:00-08:00" }

  describe "a page" do
    it "adopts a record from before QuBe Sync: the one with that name no link holds" do
      old = QbCustomer.create!(account: account, full_name: "Lone Star Supply")
      page("customer", cust("C1", t1, email: "new@x.example"))

      expect(QbCustomer.count).to eq(1)
      expect(old.reload.email).to eq("new@x.example")
      expect(linked("C1")).to eq(old)
      expect(link_row("C1")).to have_attributes(edit_sequence: "1", name: "Lone Star Supply")
      expect(link_row("C1").qb_time_modified).to eq(Time.iso8601(t1))
    end

    it "makes a new record, in same_name's scope, when two share the name or the one is in use" do
      2.times { QbCustomer.create!(account: account, full_name: "Twice") }
      page("customer", cust("C1", t1, name: "Twice"))
      expect(QbCustomer.where(full_name: "Twice").count).to eq(3)

      held = QbCustomer.create!(account: account, full_name: "Held")
      connection.link(held, qb_kind: "customer", qb_id: "C9")
      page("customer", cust("C2", t1, name: "Held"))
      expect(linked("C2")).not_to eq(held)

      elsewhere = QbCustomer.create!(account: account, full_name: "Elsewhere")
      make_connection(account, qube_id: "other").link(elsewhere, qb_kind: "customer", qb_id: "C3")
      page("customer", cust("C3", t1, name: "Elsewhere"))
      expect(linked("C3")).not_to eq(elsewhere)
      expect(linked("C3").account_id).to eq(account.id)
    end

    it "imports every kind the page names, items as items" do
      page("item_other_charge", item("I10", t1, price: 25))

      expect(QbItem.find_by(name: "Setup fee")).to have_attributes(account_id: account.id, price: 25)
      expect(linked("I10", qb_kind: "item_other_charge").name).to eq("Setup fee")
    end

    it "skips data modified before what was saved, and saves a tie" do
      page("customer", cust("C1", t2, email: "new@x.example"))
      page("customer", cust("C1", t1, email: "older@x.example"))
      expect(linked("C1").email).to eq("new@x.example")

      # The same instant in another offset is a tie.
      page("customer", cust("C1", "2026-10-02T18:00:00Z", email: "tie@x.example"))
      expect(linked("C1").email).to eq("tie@x.example")
    end

    it "saves data without a TimeModified" do
      page("customer", cust("C1", t2, email: "a@x.example"))
      page("customer", cust("C1", nil, email: "b@x.example"))
      expect(linked("C1").email).to eq("b@x.example")
    end

    it "keeps a renamed record's row" do
      page("customer", cust("P3", t1, name: "Vale"))
      vale = linked("P3")
      page("customer", cust("P3", t2, name: "Vale Co"))

      expect(linked("P3")).to eq(vale)
      expect(vale.reload.full_name).to eq("Vale Co")
      expect(link_row("P3").name).to eq("Vale Co")
    end

    it "keeps an item's record when it's converted to another item kind" do
      page("item_service", item("I30", t1, name: "Paint"))
      paint = linked("I30", qb_kind: "item_service")
      page("item_non_inventory", item("I30", t2, name: "Paint"))

      expect(linked("I30", qb_kind: "item_non_inventory")).to eq(paint)
      expect(link_row("I30", list: "item").qb_kind).to eq("item_non_inventory")
      expect(QbItem.count).to eq(1)
    end

    it "skips a record import returns :skip for (a job)" do
      page("customer", cust("J1", t1, name: "Lone Star:Job 1"))

      expect(QbCustomer.count).to eq(0)
      expect(link_row("J1")).to be_nil
    end

    it "loads the page's links in one query" do
      page("customer", cust("C1", t1), cust("C2", t1, name: "Mesa"))
      expect_any_instance_of(QubeRails::Connection).to receive(:links_by_qb_id).once.and_call_original
      expect_any_instance_of(QubeRails::Connection).not_to receive(:family_link)

      page("customer", cust("C1", t2, email: "a@x.example"), cust("C2", t2, name: "Mesa", email: "b@x.example"),
           cust("C3", t2, name: "Vale"))
      expect(QbCustomer.pluck(:email).compact).to contain_exactly("a@x.example", "b@x.example")
    end

    it "gives another connection (company file) its own record" do
      page("customer", cust("C2", t1, name: "Mesa", email: "a@x.example"))
      other = make_connection(account, qube_id: "0196a1c0-0000-7000-8000-00000000c002")
      other_run = make_run(account, other, operation: "sync_lists")
      page("customer", cust("C2", t1, name: "Mesa", email: "b@x.example"), target: other_run)

      expect(QbCustomer.where(full_name: "Mesa").pluck(:email)).to contain_exactly("a@x.example", "b@x.example")
      expect(other.find_linked("C2", qb_kind: "customer")).not_to eq(linked("C2"))
    end

    it "leaves a link waiting for its check, or under review, alone" do
      page("customer", cust("C2", t1, name: "Mesa"))
      mesa = linked("C2")
      link_row("C2").update!(stale_since: Time.now)
      page("customer", cust("C2", t2, name: "Mesa", email: "after@x.example"))
      expect(mesa.reload.email).to be_nil
      expect(link_row("C2").stale_since).not_to be_nil

      link_row("C2").update!(stale_since: nil, review_since: Time.now, review_name: "Mesa Co")
      page("customer", cust("C2", t2, name: "Mesa", email: "after@x.example"))
      expect(mesa.reload.email).to be_nil
    end

    it "takes a page for a link the check found missing: the record is there after all" do
      page("customer", cust("C2", t2, name: "Mesa"))
      mesa = linked("C2")
      link_row("C2").update!(missing_since: Time.now)
      page("customer", cust("C2", t1, name: "Mesa", email: "back@x.example"))

      expect(linked("C2")).to eq(mesa)
      expect(mesa.reload.email).to eq("back@x.example")
    end
  end

  describe "a deletion" do
    it "unlinks the record and keeps a bare mark, so older data doesn't bring it back" do
      page("customer", cust("C1", t1, email: "new@x.example"))
      customer = linked("C1")
      gone("customer", "C1")

      expect(linked("C1")).to be_nil
      expect(link_row("C1")).to have_attributes(record_id: nil, deleted_at: Time.iso8601("2026-10-03T09:00:00-08:00"))
      expect(connection.qb_id_for(customer, qb_kind: "customer")).to be_nil
      expect(calls).to include([:deleted, "customer", customer])

      page("customer", cust("C1", t2, email: "late@x.example"))
      expect(linked("C1")).to be_nil
      expect(customer.reload.email).to eq("new@x.example")
    end

    it "holds when it comes before its record's page" do
      gone("item_other_charge", "I9")
      page("item_other_charge", item("I9", t2, name: "Rush fee"))

      expect(QbItem.where(name: "Rush fee")).to be_empty
      expect(link_row("I9", list: "item")).to be_deleted
    end

    it "is undone by data modified after it (the id re-added, which QuickBooks doesn't do)" do
      gone("customer", "C1")
      page("customer", cust("C1", t4, email: "again@x.example"))

      expect(linked("C1").email).to eq("again@x.example")
      expect(link_row("C1").deleted_at).to be_nil
    end

    it "finds a link of another kind in the family, and calls deleted" do
      page("item_service", item("I30", t1, name: "Paint"))
      paint = linked("I30", qb_kind: "item_service")
      gone("item_non_inventory", "I30")

      expect(connection.quickbooks_records.where(qb_id: "I30").count).to eq(1)
      expect(paint.reload.active).to be(false)
      expect(calls).to include([:deleted, "item_non_inventory", paint])
    end

    it "is undone when deleted returns :skip" do
      page("customer", cust("C1", t1))
      customer = linked("C1")
      allow_any_instance_of(QuickbooksDesktop::SyncLists).to receive(:deleted).and_return(:skip)
      gone("customer", "C1")

      expect(linked("C1")).to eq(customer)
      expect(link_row("C1").deleted_at).to be_nil
    end

    it "reads transactions by txn_id, and an older or repeated deletion changes nothing" do
      invoice_link = connection.link(account, qb_kind: "invoice", qb_id: "T-1", time_modified: Time.iso8601(t4))
      deliver("deleted", { "transactions" => [{ "type" => "invoice", "txn_id" => "T-1", "time_deleted" => t2 }] })
      expect(invoice_link.reload.deleted_at).to be_nil # modified after this deletion

      deliver("deleted", { "transactions" => [{ "type" => "invoice", "txn_id" => "T-2", "time_deleted" => t2 }] })
      deliver("deleted", { "transactions" => [{ "type" => "invoice", "txn_id" => "T-2", "time_deleted" => t1 }] })
      expect(link_row("T-2", list: "invoice").deleted_at).to eq(Time.iso8601(t2))
    end

    it "skips an entry without a type" do
      deliver("deleted", { "lists" => [{ "list_id" => "C1" }] })
      expect(connection.quickbooks_records).to be_empty
      expect(log_output).to include("has no type")
    end

    it "lets the re-added record's new id adopt the old record, and keeps the old id's mark" do
      same_name = QbCustomer.where(account_id: account.id, full_name: "Ridge")
      earlier { connection.import_record("customer", cust("D1", t1, name: "Ridge"), same_name: same_name) { nil } }
      ridge = linked("D1")
      gone("customer", "D1")
      page("customer", cust("D2", t4, name: "Ridge"))

      expect(linked("D2")).to eq(ridge)
      expect(QbCustomer.where(full_name: "Ridge").count).to eq(1)

      page("customer", cust("D1", t2, name: "Ridge"))
      expect(link_row("D1")).to have_attributes(record_id: nil, deleted_at: be_present)
      expect(QbCustomer.where(full_name: "Ridge").count).to eq(1)
    end

    describe "after a re-add's page in the same sync (the twin)" do
      let!(:peak) do
        earlier do
          QbCustomer.create!(account: account, full_name: "Peak").tap do |c|
            connection.link(c, qb_kind: "customer", qb_id: "P1", name: "Peak", time_modified: Time.iso8601(t1))
          end
        end
      end

      it "gives the old record the twin's values and link, and the twin goes" do
        page("customer", cust("P2", t4, name: "Peak", email: "re@x.example"))
        gone("customer", "P1", at: nil)

        expect(QbCustomer.where(full_name: "Peak")).to eq([peak])
        expect(linked("P2")).to eq(peak)
        expect(peak.reload.email).to eq("re@x.example")
        expect(link_row("P1")).to have_attributes(record_id: nil, deleted_at: be_present)
      end

      it "keeps both when something refers to the twin" do
        page("customer", cust("P2", t4, name: "Peak", email: "re@x.example"))
        twin = linked("P2")
        QbOrder.create!(qb_customer: twin)
        gone("customer", "P1", at: nil)

        expect(QbCustomer.where(full_name: "Peak")).to contain_exactly(peak, twin)
        expect(linked("P2")).to eq(twin)
        expect(log_output).to include("kept QbCustomer #{twin.id}")
      end

      it "takes no record linked before the run started" do
        other = earlier { QbCustomer.create!(account: account, full_name: "Peak") }
        earlier { connection.link(other, qb_kind: "customer", qb_id: "P2", name: "Peak") }
        gone("customer", "P1", at: nil)

        expect(linked("P2")).to eq(other)
        expect(QbCustomer.count).to eq(2)
      end
    end

    it "keeps a sub-item of the same name apart from the deleted one's" do
      a_widget = earlier { QbItem.create!(account: account, name: "Widget", full_name: "A:Widget") }
      earlier { connection.link(a_widget, qb_kind: "item_service", qb_id: "W1", name: "A:Widget") }
      page("item_service", item("W2", t4, name: "Widget", full_name: "B:Widget"))
      b_widget = linked("W2", qb_kind: "item_service")
      gone("item_service", "W1", at: nil)

      expect(b_widget).not_to eq(a_widget)
      expect(linked("W2", qb_kind: "item_service")).to eq(b_widget)
      expect(QbItem.count).to eq(2)
    end

    it "is forgotten when the connection changes company file, so the new file's id is read" do
      gone("customer", "C1")
      connection.link(account, qb_kind: "invoice", qb_id: "T-1")
      body = vector_body("connection.company_file_changed", "revision" => 50)
      QubeRails::WebhookJob.new.perform("connection", connection.id.to_s, body)

      expect(link_row("C1")).to be_nil
      expect(connection.reload.stale_links.pluck(:qb_id)).to eq(["T-1"])
    end
  end

  describe "an old company file's run" do
    it "saves nothing: no records, no links, no deletion marks" do
      old = travel_to(2.hours.ago) { make_run(account, connection, operation: "sync_lists") }
      connection.update!(company_file_changed_at: 1.hour.ago)
      page("customer", cust("O1", t1, name: "Oldfile"), target: old)
      gone("customer", "O2", target: old)

      expect(QbCustomer.count).to eq(0)
      expect(connection.quickbooks_records).to be_empty
    end
  end

  describe "#ended" do
    def complete
      QubeRails::WebhookJob.new.perform("run", run.id.to_s, run_body("workflow_run.completed", run, "revision" => 10))
    end

    it "starts the next sync over when a record failed to import, keeping the page's others" do
      allow_any_instance_of(QuickbooksDesktop::SyncLists).to receive(:import).and_wrap_original do |m, kind, data, found|
        raise ActiveRecord::RecordInvalid if data["list_id"] == "F1"

        m.call(kind, data, found)
      end
      page("customer", cust("F1", t1, name: "Bad"), cust("F2", t1, name: "Good"))
      expect(linked("F1")).to be_nil
      expect(linked("F2").full_name).to eq("Good")
      expect(run.reload.import_failures).to eq(1)
      complete
      expect(connection.last_synced_at("pull_changes")).to be_nil
    end

    it "starts the next sync over while links wait for their check or a review" do
      page("customer", cust("D2", t1))
      link_row("D2").update!(stale_since: Time.now)
      complete
      expect(connection.last_synced_at("pull_changes")).to be_nil
      expect(calls).to include([:ended])
    end

    it "keeps the mark otherwise" do
      page("customer", cust("D2", t1))
      complete
      expect(connection.last_synced_at("pull_changes")).to be_within(1.second).of(run.created_at)
    end

    it "starts over for a link under review too" do
      page("customer", cust("D2", t1))
      link_row("D2").update!(review_since: Time.now, review_name: "Other")
      complete
      expect(connection.last_synced_at("pull_changes")).to be_nil
    end
  end

  it "saves a record whose import returns false, as only :skip skips" do
    allow_any_instance_of(QuickbooksDesktop::SyncLists).to receive(:import).and_wrap_original do |m, *args|
      m.call(*args)
      false
    end
    page("customer", cust("G1", t1))
    expect(linked("G1")).to be_a(QbCustomer)
  end

  it "takes a ListID twice in a page once, as its last" do
    page("customer", cust("H1", t1, name: "First"), cust("H1", t2, name: "Second"))
    expect(QbCustomer.where(full_name: %w[First Second]).pluck(:full_name)).to eq(["Second"])
  end

  it "leaves a deletion of a link waiting for its check to LinkCheck" do
    page("customer", cust("S1", t1))
    customer = linked("S1")
    link_row("S1").update!(stale_since: Time.now)
    gone("customer", "S1")
    expect(link_row("S1")).to have_attributes(record_id: customer.id.to_s, deleted_at: nil)
    expect(calls).not_to include([:deleted, "customer", customer])
  end

  it "says import isn't written when an operation leaves it out" do
    klass = Class.new(QubeRails::Operation) { include QubeRails::Sync }
    expect { klass.new(account, run).import("customer", {}, nil) }.to raise_error(NotImplementedError)
  end

  describe "Connection#import_record without same_name" do
    it "yields nil for an unlinked record and saves the one the block returns" do
      saved = connection.import_record("customer", cust("C1", t1)) do |found|
        expect(found).to be_nil
        QbCustomer.new(account: account, full_name: "Lone Star Supply")
      end

      expect(saved).to be_persisted
      expect(linked("C1")).to eq(saved)
      again = connection.import_record("customer", cust("C1", t2)) { |found| found.email = "x@x.example" }
      expect(again).to eq(saved)
      expect(saved.reload.email).to eq("x@x.example")
    end
  end
end
