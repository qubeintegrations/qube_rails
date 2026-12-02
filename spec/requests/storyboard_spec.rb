# frozen_string_literal: true

RSpec.describe "The storyboard", type: :request do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:signed_in) { { "X-Account" => account.id.to_s } }
  let(:engine_views) { File.expand_path("../../app/views/qube_rails", __dir__) }

  before { QubeRails.config.storyboard = true }

  def page(path = "/qube/storyboard")
    get path, headers: signed_in
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body)
  end

  it "shows every screen from sample data, in the app's layout, with each piece's override path" do
    rows_before = [QubeRails::Run.count, QubeRails::Connection.count]
    shown = page
    panels = shown.css("[data-qube-storyboard]")

    expect(shown.at_css("#dummy-nav")).not_to be_nil # the app's layout, its own route helpers working
    expect(panels.map { |p| p["data-qube-storyboard"] }).to eq(QubeRails::Storyboard.screens.map(&:key))
    expect(panels.map { |p| p["data-qube-storyboard"] }).to include(
      *%w[not_sent starting unconfirmed running stalled_not_checking_in stalled_quickbooks_unavailable needs_answer looks_stuck in_quickbooks done failed cancelled error],
      *%w[near_match record_search choose enum_select number_boolean name_clash ask_about_add missing_record rows refusal]
    )
    expect(shown.css(".qube-run-status").size).to eq(11) # not_sent renders nothing
    expect(shown.css(".qube-question").size).to eq(10)
    expect([QubeRails::Run.count, QubeRails::Connection.count]).to eq(rows_before)

    panel = ->(key) { shown.at_css("[data-qube-storyboard='#{key}']") }
    expect(panel.call("unconfirmed").at_css("form.qube-retry-start-form")["action"]).to eq("/qube/storyboard/unconfirmed/answer")
    expect(panel.call("looks_stuck").at_css("form.qube-redeliver-form")).not_to be_nil
    stalled = panel.call("stalled_not_checking_in").at_css(".qube-run-status.qube-connection-stalled")
    expect(stalled["data-qube-stall"]).to eq("not_checking_in")
    expect(stalled.at_css(".qube-run-summary").text).to eq("Waiting for QuickBooks")
    expect(stalled.at_css(".qube-run-stall").text).to include("Web Connector is running")
    expect(stalled.at_css(".qube-redeliver-form, .qube-run-quiet")).to be_nil # stuck, but the cause is known
    expect(panel.call("stalled_quickbooks_unavailable").at_css(".qube-run-stall").text).to include("can't open QuickBooks")
    expect(panel.call("failed").at_css(".qube-run-error-detail").text).to include("active in QuickBooks")
    expect(panel.call("error").at_css(".qube-error")).not_to be_nil
    refusal = panel.call("refusal")
    expect(refusal.at_css(".qube-question .qube-error").text).to include("couldn't be used")
    expect(refusal.at_css("input[name='data[name]']")["value"]).to eq("Riverbend Electric") # what was typed
    expect(refusal.at_css("input[name='data[name]']")["aria-describedby"]).to eq(refusal.at_css(".qube-error")["id"])
    expect(panel.call("rows").css("[data-qube-row][data-qube-values]").size).to eq(3)
    expect(panel.call("missing_record").css("[data-qube-row][data-qube-values]").size).to eq(1)
    expect(panel.call("missing_record").text).to include("Create it", "Use an existing one")
    # The action column's default starts chosen, so Create's own fields show; a blank label, no heading.
    missing = panel.call("missing_record")
    expect(missing.at_css("input.qube-segment-input[value=create][checked]")).not_to be_nil
    expect(missing.at_css("input.qube-segment-input[value=use][checked]")).to be_nil
    expect(missing.at_css(".qube-rows-label")).to be_nil
    expect(missing.at_css("form[data-qube-choice=cancel] .qube-choice-description")).to be_nil
    expect(panel.call("near_match").text).to include("Riverbend", "new customer in QuickBooks", "Add as new")
    expect(panel.call("near_match").at_css("[data-qube-search]")["data-qube-search"]).to eq("/qube/storyboard/near_match/search")
    expect(panel.call("failed").at_css(".qube-storyboard-files").text)
      .to include("app/views/qube_rails/run_status/_status.html.erb", "app/views/qube_rails/run_status/_detail.html.erb")
  end

  it "renders every piece the engine has, and names each as an override path" do
    shown = page
    named = shown.css(".qube-storyboard-files code").map(&:text).uniq
    pieces = Dir[File.join(engine_views, "{question,run_status}/**/_*.html.erb")] +
             %w[_error _manage_connection].map { |name| File.join(engine_views, "#{name}.html.erb") }

    pieces.each do |file|
      expect(named).to include("app/views/qube_rails/#{file.delete_prefix("#{engine_views}/")}")
    end
  end

  it "shows each question's choices by kind, at most one filled button, and no submit disabled in the markup" do
    shown = page
    panel = ->(key) { shown.at_css("[data-qube-storyboard='#{key}']") }
    kinds = ->(key) { panel.call(key).css("form[data-qube-choice]").map { |f| [f["data-qube-choice"], f["data-qube-choice-kind"]] } }

    # Offered records, the row a search's pick fills, the decline as a row, the search box under
    # them, cancel in the footer; none of them the main action.
    expect(kinds.call("near_match")).to eq([%w[use:1 pick], %w[use pick], %w[none pick], %w[use form], %w[cancel exit]])
    near = panel.call("near_match")
    expect(near.at_css(".qube-choices > .qube-picks[role=list]").text).to include("Riverbend Electric")
    expect(near.at_css(".qube-picks + form.qube-search-inline[data-qube-choice-role=search] [data-qube-search-input]")).not_to be_nil
    expect(near.css("[data-qube-branch], [data-qube-branch-part], .qube-choice-divider")).to be_empty
    expect(near.at_css("form[data-qube-choice='use:1'] .qube-pick-action[data-qube-button=secondary]")).not_to be_nil
    expect(near.at_css("form[data-qube-choice=none] .qube-pick-action[data-qube-button=secondary]").text).to eq("Add as new")
    expect(near.css(".qube-choice-footer form").map { |f| f["data-qube-choice-role"] }).to eq(%w[cancel])
    expect(near.at_css("form[data-qube-choice=cancel] [data-qube-button=ghost]").text).to include("Cancel adding the invoice")
    clash = panel.call("name_clash")
    expect(clash.at_css("form[data-qube-choice=use_existing] .qube-pick-action[data-qube-button=primary]").text).to eq("Use existing")
    expect(clash.at_css("details.qube-choice-disclosure form[data-qube-choice=rename]")).not_to be_nil
    expect(clash.at_css(".qube-storyboard-files").text)
      .to include("app/views/qube_rails/question/_disclosure.html.erb")
    expect(near.at_css(".qube-storyboard-files").text).to include("app/views/qube_rails/question/_inline_search.html.erb")
    expect(panel.call("choose").css("[data-qube-button=primary]")).to be_empty # the records and the decline weigh the same
    expect(panel.call("record_search").css("[data-qube-button=primary]").map(&:text)).to eq(["Use this one"])
    QubeRails::Storyboard::QUESTIONS.each do |key|
      # A closed disclosure's submit isn't shown until it opens (then the row's steps back).
      shown_primary = panel.call(key).css("[data-qube-button=primary]").reject do |b|
        b["hidden"] || b.ancestors.any? { |a| a["hidden"] || (a.name == "details" && !a.key?("open")) }
      end
      expect(shown_primary.size).to be <= 1, key
    end
    expect(shown.css(".qube-question button[disabled], .qube-question input[type=submit][disabled]")).to be_empty
  end

  it "shows a connection in each status and each stall reason, its buttons posting to the no-op" do
    rows_before = QubeRails::Connection.count
    shown = page
    panel = ->(key) { shown.at_css("[data-qube-storyboard='#{key}'] .qube-manage-connection") }
    states = {
      "connection_not_made" => ["QuickBooks Desktop", "Waiting for setup", nil, 0],
      "connection_pending" => ["Riverbend Books", "Waiting for setup", nil, 1],
      "connection_connected" => ["Riverbend Books", "Connected", nil, 2],
      "connection_setup_cancelled" => ["Riverbend Books", "Setup cancelled", nil, 1],
      "connection_stalled_not_checking_in" => ["Riverbend Books", "Not syncing right now", "Web Connector is running", 2],
      "connection_stalled_quickbooks_unavailable" => ["Riverbend Books", "Not syncing right now", "Open the company file", 2]
    }

    states.each do |key, (name, status, stall, buttons)|
      shown_here = panel.call(key)
      expect(shown_here.at_css(".qube-connection-name").text).to eq(name), key
      expect(shown_here.at_css(".qube-connection-status").text).to eq(status), key
      expect(shown_here.at_css(".qube-connection-stall")&.text.to_s).to include(stall.to_s), key
      expect(shown_here.at_css(".qube-connection-stall")).to be_nil, key unless stall
      forms = shown_here.css("form")
      expect(forms.size).to eq(buttons), key
      forms.each { |form| expect(form["action"]).to eq("/qube/storyboard/#{key}/answer") }
    end
    expect(QubeRails::Connection.count).to eq(rows_before)
  end

  it "shows one screen" do
    shown = page("/qube/storyboard/rows")

    expect(shown.css("[data-qube-storyboard]").map { |p| p["data-qube-storyboard"] }).to eq(["rows"])
    get "/qube/storyboard/nope", headers: signed_in
    expect(response).to have_http_status(:not_found)
  end

  it "answers a search from the samples" do
    get "/qube/storyboard/rows/search", params: { field: "records.income_account", q: "sales", row: "customer_ref" },
                                        headers: signed_in

    expect(JSON.parse(response.body).map { |m| m["label"] }).to eq(["Sales", "Sales:Signs"])
  end

  it "answers a rows field's search with records of the row's kind only" do
    search = lambda do |row|
      get "/qube/storyboard/rows/search", params: { field: "records.list_id", q: "", row: row }, headers: signed_in
      JSON.parse(response.body).map { |m| m["kind"] }.uniq
    end

    expect(search.call("invoice_line_add.0.item_ref")).to eq(["item"])
    expect(search.call("customer_ref")).to eq(["customer"])
    expect(search.call(nil)).to eq(%w[customer item])
  end

  it "sends nothing for an answer, and says so under the question" do
    post "/qube/storyboard/name_clash/answer", params: { choice: "rename", data: { name: "x" } }, headers: signed_in

    expect(response).to have_http_status(:see_other)
    expect(response).to redirect_to("/qube/storyboard/name_clash")
    notice = page("/qube/storyboard/name_clash").at_css("[data-qube-storyboard=name_clash] .qube-storyboard-canvas + .qube-storyboard-notice")
    expect(notice.text).to eq("Storyboard: nothing was sent.")
  end

  it "is behind the app's sign-in" do
    get "/qube/storyboard"

    expect(response).to have_http_status(:unauthorized)
  end

  it "is not there when config.storyboard is false, as by default outside development" do
    QubeRails.reset!
    configure_qube_rails
    expect(QubeRails.config.storyboard).to be(false)

    get "/qube/storyboard", headers: signed_in
    expect(response).to have_http_status(:not_found)
    get "/qube/storyboard/rows/search", params: { field: "records.list_id", q: "lo" }, headers: signed_in
    expect(response).to have_http_status(:not_found)
    post "/qube/storyboard/rows/answer", headers: signed_in
    expect(response).to have_http_status(:not_found)
  end
end
