# frozen_string_literal: true

# POST /operations/:operation/:id: a page's "Send to QuickBooks" button (QubeRails::StartsController).
RSpec.describe "Starting an operation", type: :request do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:signed_in) { { "X-Account" => account.id.to_s, "HTTP_REFERER" => "/invoices/#{invoice.id}" } }
  let(:invoice) { Invoice.create!(account: account, number: "1001") }

  def start_path(record = invoice, operation: "create_invoice")
    "/operations/#{operation}/#{record.id}"
  end

  def stub_start(connection)
    stub_request(:post, api_url("/connections/#{connection.qube_id}/workflow-runs"))
      .to_return(json_data("id" => "run-q-1", "state" => "running", "links" => {}))
  end

  def refused_with(text)
    expect(response).to have_http_status(:see_other)
    expect(response).to redirect_to("/invoices/#{invoice.id}")
    expect(flash[:qube_rails_error]).to eq(text)
  end

  it "has a route helper for a page's button" do
    expect(QubeRails::Engine.routes.url_helpers.start_operation_path(operation: "create_invoice", id: 7))
      .to eq("/operations/create_invoice/7")
  end

  it "starts a mapped operation with its mapping's input, finding the record through records_for" do
    connection = make_connection(account)
    invoice.update!(customer: Customer.create!(account: account, name: "Cedar Ridge Dental"))
    started = stub_start(connection).with do |request|
      body = JSON.parse(request.body)
      body.dig("input", "operation") == "invoice.create" &&
        body.dig("input", "params", "customer_ref") == { "full_name" => "Cedar Ridge Dental" }
    end

    post start_path(operation: "send_invoice"), headers: signed_in

    expect(started).to have_been_requested
    expect(QubeRails::Run.sole).to have_attributes(operation: "send_invoice", record: invoice)
  end

  it "starts the operation on the account's connected company file, and goes back to the page" do
    connection = make_connection(account)
    started = stub_start(connection)

    post start_path, headers: signed_in

    expect(started).to have_been_requested
    expect(response).to have_http_status(:see_other)
    expect(response).to redirect_to("/invoices/#{invoice.id}")
    expect(flash[:qube_rails_error]).to be_nil
    expect(QubeRails::Run.sole).to have_attributes(operation: "create_invoice", record: invoice, connection: connection)
  end

  it "gets the same run back on a second click" do
    connection = make_connection(account)
    started = stub_start(connection)

    2.times { post start_path, headers: signed_in }

    expect(started).to have_been_requested.once
    expect(QubeRails::Run.count).to eq(1)
  end

  it "answers 404 for a slug config.operations doesn't name, a class name, or a plain request's" do
    make_connection(account)

    %w[nope QubeRails::Operation find_customer].each do |slug|
      post start_path(operation: slug), headers: signed_in
      expect(response).to have_http_status(:not_found), slug
    end
    expect(QubeRails::Run.count).to eq(0)
  end

  it "hands find_for_start the signed-in account, not the controller" do
    connection = make_connection(account)
    stub_start(connection)
    allow(QuickbooksDesktop::CreateInvoice).to receive(:find_for_start).and_call_original

    post start_path, headers: signed_in

    expect(QuickbooksDesktop::CreateInvoice).to have_received(:find_for_start).with(account, invoice.id.to_s)
    expect(QubeRails::Run.sole.record).to eq(invoice)
  end

  it "fails closed when the operation has no records_for" do
    make_connection(account)

    expect { post start_path(operation: "sync_customer"), headers: signed_in }
      .to raise_error(NotImplementedError, /SyncCustomer\.records_for\(account\) isn.t written.*e\.g\. account\.invoices/)
    expect(QubeRails::Run.count).to eq(0)
  end

  it "doesn't find another account's record, as find_for_start scopes it (404 outside tests)" do
    make_connection(account)
    theirs = Invoice.create!(account: Account.create!(name: "Northwind"), number: "2001")

    expect { post start_path(theirs), headers: signed_in }.to raise_error(ActiveRecord::RecordNotFound)
    expect(QubeRails::Run.count).to eq(0)
  end

  it "is behind the app's sign-in" do
    post start_path

    expect(response).to have_http_status(:unauthorized)
  end

  describe "the connection" do
    it "is refused with none connected" do
      make_connection(account, status: "pending")

      post start_path, headers: signed_in

      refused_with("Connect QuickBooks Desktop first, on your account's page.")
    end

    it "asks which with several connected, and takes the one connection_id names" do
      make_connection(account, qube_id: "conn-q-1")
      second = make_connection(account, qube_id: "conn-q-2")
      started = stub_start(second)

      post start_path, headers: signed_in
      refused_with("Pick the company file: this account has more than one connected.")

      post start_path, params: { connection_id: second.id }, headers: signed_in
      expect(started).to have_been_requested
      expect(QubeRails::Run.sole.connection).to eq(second)
    end

    it "is only ever one of the signed-in account's" do
      make_connection(account)
      theirs = make_connection(Account.create!(name: "Northwind"), qube_id: "conn-q-theirs")

      post start_path, params: { connection_id: theirs.id }, headers: signed_in

      refused_with("Pick the company file: this account has more than one connected.")
      expect(a_request(:post, /workflow-runs/)).not_to have_been_made
    end
  end

  it "refuses an add already in QuickBooks on that company file" do
    connection = make_connection(account)
    connection.link(invoice, qb_kind: "invoice", qb_id: "TXN-1")

    post start_path, headers: signed_in

    refused_with("It's already in QuickBooks on this company file.")
    expect(a_request(:post, /workflow-runs/)).not_to have_been_made
    expect(QuickbooksDesktop::CreateInvoice.adds_to_quickbooks?).to be(true)
    expect(QuickbooksDesktop::SyncCustomer.adds_to_quickbooks?).to be(false)
  end

  it "refuses a standard connection" do
    make_connection(account).update!(connection_type: "standard")

    post start_path, headers: signed_in

    refused_with("This company file's connection needs an upgrade to realtime before this can be sent.")
  end

  {
    QubeRails::MissingReference.new("its customer isn't in QuickBooks yet") =>
      "It can't be sent yet: its customer isn't in QuickBooks yet.",
    QubeRails::LinkBeingChecked.new("checking") => "It's being matched to the new company file. Try again in a minute.",
    QubeRails::LinkNeedsReview.new("review") =>
      "The new company file has it under another name. Confirm the match on your account's page first.",
    QubeRails::OldFileWorkPending.new("settling") =>
      "Its last send to the previous company file is still being settled. Try again in a minute."
  }.each do |error, text|
    it "says so for #{error.class.name}" do
      make_connection(account)
      allow(QuickbooksDesktop::CreateInvoice).to receive(:start).and_raise(error)

      post start_path, headers: signed_in

      refused_with(text)
    end
  end

  it "says so when QuBe Sync refuses the start (4xx)" do
    connection = make_connection(account)
    stub_request(:post, api_url("/connections/#{connection.qube_id}/workflow-runs"))
      .to_return(status: 400, body: { "error" => { "code" => "invalid", "message" => "bad input" } }.to_json,
                 headers: { "Content-Type" => "application/json" })

    post start_path, headers: signed_in

    refused_with("QuickBooks' sync service couldn't take it (400). Check its details and try again.")
  end

  it "says so when QuBe Sync doesn't answer" do
    connection = make_connection(account)
    stub_request(:post, api_url("/connections/#{connection.qube_id}/workflow-runs")).to_timeout

    post start_path, headers: signed_in

    refused_with("Couldn't reach QuickBooks' sync service just now. If it isn't confirmed in a minute, " \
                 "try sending it again here.")
    expect(QubeRails::Run.sole.state).to eq("starting")
  end
end
