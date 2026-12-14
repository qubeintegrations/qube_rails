# frozen_string_literal: true

RSpec.describe "Onboarding", type: :request do
  let(:account) { Account.create!(name: "Riverbend") }
  let(:signed_in) { { "X-Account" => account.id.to_s } }
  let(:onboarding) { "https://qube.example/onboard/abc" }

  describe "POST /quickbooks/connections" do
    it "writes a connection row, makes QuBe Sync's with the row's webhook URL, and sends them to setup" do
      created = stub_request(:post, api_url("/connections"))
                .with { |req| JSON.parse(req.body)["webhook_url"] =~ %r{\Ahttps://app\.example/webhooks/qube/connections/\d+\z} }
                .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { name: " Main file " }, headers: signed_in

      connection = QubeRails::Connection.last
      expect(created).to have_been_requested
      expect(a_request(:post, api_url("/connections"))
        .with(body: { webhook_url: connection.webhook_url, name: "Main file", type: "realtime" })).to have_been_made
      expect(response).to have_http_status(:see_other)
      expect(response).to redirect_to(onboarding)
      expect(connection).to have_attributes(owner: account, qube_id: "conn-q-1", status: "pending", name: "Main file")
    end

    it "makes a standard connection when the app says so" do
      QubeRails.config.connection_type = "standard"
      created = stub_request(:post, api_url("/connections"))
                .with { |req| JSON.parse(req.body)["type"] == "standard" }
                .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(created).to have_been_requested
      expect { QubeRails.config.connection_type = "fast" }.to raise_error(ArgumentError)
    end

    it "makes the type the button asks for, keeps it on the row, and refuses any other" do
      created = stub_request(:post, api_url("/connections"))
                .with { |req| JSON.parse(req.body)["type"] == "standard" }
                .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { type: "standard" }, headers: signed_in

      expect(created).to have_been_requested
      expect(QubeRails::Connection.last).to have_attributes(connection_type: "standard", qube_id: "conn-q-1")

      post "/quickbooks/connections", params: { type: "fast" }, headers: signed_in
      expect(response).to have_http_status(:unprocessable_entity)
      expect(QubeRails::Connection.count).to eq(1)
    end

    it "keeps the setting's type on the row without a type param, and reuses only a pending one of the type asked" do
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))
      post "/quickbooks/connections", headers: signed_in
      expect(QubeRails::Connection.last.connection_type).to eq("realtime")

      # Never confirmed by an event, so QuBe Sync is asked its type: it is realtime.
      stub_request(:get, api_url("/connections/conn-q-1")).to_return(json_data("type" => "realtime"))
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }))
      post "/quickbooks/connections", params: { type: "standard" }, headers: signed_in

      expect(QubeRails::Connection.owned_by(account).pluck(:qube_id, :connection_type))
        .to contain_exactly(%w[conn-q-1 realtime], %w[conn-q-2 standard])
    end

    it "reuses a pending row from before 0.2.1, labelled realtime by the migration, that QuBe Sync says is standard" do
      QubeRails.config.connection_type = "standard"
      old = make_connection(account, qube_id: "conn-q-old", status: "pending") # connection_type: the column's default
      asked = stub_request(:get, api_url("/connections/conn-q-old")).to_return(json_data("type" => "standard"))
      stub_request(:put, api_url("/connections/conn-q-old")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-old/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(asked).to have_been_made.once
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
      expect(response).to redirect_to(onboarding)
      expect(old.reload.connection_type).to eq("standard")
      expect(QubeRails::Connection.count).to eq(1)
    end

    it "asks about a row once: a type QuBe Sync confirmed isn't asked again, and the first lookup with no answer ends them" do
      QubeRails.config.connection_type = "standard"
      checked = make_connection(account, qube_id: "conn-q-real", status: "pending")
      asked = stub_request(:get, api_url("/connections/conn-q-real")).to_return(json_data("type" => "realtime"))
      made = 0
      stub_request(:post, api_url("/connections"))
        .to_return { json_data("id" => "conn-q-new-#{made += 1}", "links" => { "onboarding" => onboarding }) }
      post "/quickbooks/connections", headers: signed_in
      expect(checked.reload).to have_attributes(connection_type: "realtime", revision: 0)
      QubeRails::Connection.where(connection_type: "standard").update_all(status: "connected")

      post "/quickbooks/connections", headers: signed_in
      QubeRails::Connection.where(connection_type: "standard").update_all(status: "connected")
      expect(asked).to have_been_made.once

      later = 2.times.map { |i| make_connection(account, qube_id: "conn-q-old-#{i}", status: "pending") }
      timeouts = later.map { |row| stub_request(:get, api_url("/connections/#{row.qube_id}")).to_timeout }
      post "/quickbooks/connections", headers: signed_in
      expect(timeouts.sum { |t| WebMock::RequestRegistry.instance.times_executed(t.request_pattern) }).to eq(1)
    end

    it "doesn't ask about a row an event has already typed, and makes a new one if QuBe Sync can't say" do
      QubeRails.config.connection_type = "standard"
      make_connection(account, qube_id: "conn-q-typed", status: "setup_cancelled").update!(revision: 3)
      make_connection(account, qube_id: "conn-q-old", status: "pending")
      stub_request(:get, api_url("/connections/conn-q-old")).to_timeout
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-new", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(a_request(:get, api_url("/connections/conn-q-typed"))).not_to have_been_made
      expect(response).to redirect_to(onboarding)
      expect(QubeRails::Connection.find_by(qube_id: "conn-q-new").connection_type).to eq("standard")
      expect(log_output).to include("couldn't read connection")
    end

    it "makes a new connection when the account's only one is connected" do
      make_connection(account)
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(QubeRails::Connection.owned_by(account).pluck(:qube_id))
        .to contain_exactly(QubeRailsHelpers::QUBE_ID, "conn-q-2")
    end

    it "sends the newest connection that never connected back through setup, rather than making another" do
      travel_to(1.hour.ago) { make_connection(account, qube_id: "conn-q-old", status: "pending") }
      cancelled = make_connection(account, qube_id: "conn-q-new", status: "setup_cancelled")
      stub_request(:put, api_url("/connections/conn-q-new")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-new/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(response).to redirect_to(onboarding)
      expect(QubeRails::Connection.count).to eq(2)
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
      expect(cancelled.reload.qube_id).to eq("conn-q-new")
    end

    it "makes another with new: true, for a second company file" do
      travel_to(1.minute.ago) { make_connection(account, qube_id: "conn-q-pending", status: "pending") }
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { new: true }, headers: signed_in

      expect(QubeRails::Connection.owned_by(account).count).to eq(2)
      expect(QubeRails::Connection.find_by(qube_id: "conn-q-2")).to have_attributes(owner: account)
      expect(response).to redirect_to(onboarding)
    end

    it "reads new as a boolean: 1 and \"1\" make another, false and \"0\" don't" do
      pending_row = travel_to(1.minute.ago) { make_connection(account, qube_id: "conn-q-pending", status: "pending") }
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }),
                   json_data("id" => "conn-q-3", "links" => { "onboarding" => onboarding }))
      stub_request(:put, api_url("/connections/conn-q-pending")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-pending/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      [false, "0"].each { |value| post "/quickbooks/connections", params: { new: value }, headers: signed_in }
      expect(QubeRails::Connection.owned_by(account).to_a).to eq([pending_row])

      # A minute apart, so the second isn't taken as the first's double click.
      [1, "1"].each_with_index do |value, i|
        travel_to(i.minutes.from_now) { post "/quickbooks/connections", params: { new: value }, headers: signed_in }
      end
      expect(QubeRails::Connection.owned_by(account).count).to eq(3)
    end

    it "leaves the row without a qube_id when QuBe Sync doesn't answer, and the next click picks it up" do
      stub_request(:post, api_url("/connections")).to_return(status: 500, body: "")

      expect { post "/quickbooks/connections", headers: signed_in }.to raise_error(QubeSync::APIError)
      row = QubeRails::Connection.last
      expect(row).to have_attributes(qube_id: nil, status: "pending")

      stub_request(:get, api_url("/connections")).to_return(json_data([]))
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))
      post "/quickbooks/connections", headers: signed_in

      expect(QubeRails::Connection.count).to eq(1)
      expect(row.reload.qube_id).to eq("conn-q-1")
    end

    it "adopts a connection whose create landed but whose id was never saved, making no second one" do
      row = make_connection(account, qube_id: nil, status: "pending")
      stub_request(:get, api_url("/connections"))
        .to_return(json_data([qube_connection_for(row)]))
      stub_request(:put, api_url("/connections/conn-q-lost")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-lost/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(row.reload.qube_id).to eq("conn-q-lost")
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
      expect(response).to redirect_to(onboarding)
    end

    it "takes the connection a click it waited on made, rather than making a second" do
      row = make_connection(account, qube_id: nil, status: "pending")
      # The other click's create returns while this one waits on the row's lock (lock! reads the
      # row again; SQLite, with no row locks, only reads it again).
      allow_any_instance_of(QubeRails::Connection).to receive(:reload).and_wrap_original do |original, *args, &block|
        QubeRails::Connection.where(id: row.id).update_all(qube_id: "conn-q-first")
        original.call(*args, &block)
      end
      stub_request(:put, api_url("/connections/conn-q-first")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-first/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", headers: signed_in

      expect(response).to redirect_to(onboarding)
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
      expect(a_request(:get, api_url("/connections"))).not_to have_been_made
      expect(QubeRails::Connection.owned_by(account).to_a).to eq([row])
    end

    it "with new: true, uses a row QuBe Sync never made rather than writing another" do
      row = travel_to(1.minute.ago) { make_connection(account, qube_id: nil, status: "pending") }
      stub_request(:get, api_url("/connections")).to_return(json_data([]))
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { new: true }, headers: signed_in

      expect(QubeRails::Connection.owned_by(account).to_a).to eq([row])
      expect(row.reload.qube_id).to eq("conn-q-2")
      expect(a_request(:post, api_url("/connections"))).to have_been_made.once
    end

    it "with new: true and a name, takes only a row of that name, so a lost create stays adoptable" do
      other = make_connection(account, qube_id: nil, status: "pending")
      other.update!(name: "Warehouse")
      recent = make_connection(account, qube_id: "conn-q-office", status: "pending")
      recent.update!(name: "Office")
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-2", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { new: true, name: "Second file" }, headers: signed_in

      expect(QubeRails::Connection.owned_by(account).count).to eq(3)
      expect(other.reload).to have_attributes(name: "Warehouse", qube_id: nil)
      expect(QubeRails::Connection.find_by(qube_id: "conn-q-2")).to have_attributes(name: "Second file")
    end

    it "with new: true, sends a click right after another's create to that connection's setup" do
      first = make_connection(account, qube_id: "conn-q-first", status: "pending")
      stub_request(:put, api_url("/connections/conn-q-first")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/conn-q-first/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { new: true }, headers: signed_in

      expect(response).to redirect_to(onboarding)
      expect(QubeRails::Connection.owned_by(account).to_a).to eq([first])
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
    end

    # Two clicks on their own database connections, committing as the app's would (a
    # transactional test pins one shared connection, whose own monitor would serialize them). Row
    # locks need a database that has them: run with DB=postgres or DB=mysql.
    context "with each click on its own database connection" do
      self.use_transactional_tests = false

      [{}, { new: true }].each do |params|
        it "makes one row and one QuBe Sync connection for a double click#{" with new: true" if params[:new]}",
           if: !QubeRails::Connection.connection_db_config.adapter.to_s.match?(/sqlite/i) do
          own_connection = ->(&work) { Thread.new { ActiveRecord::Base.connection_pool.with_connection(&work) }.value }
          account_id = own_connection.call { Account.create!(name: "Double click").id }
          stub_request(:post, api_url("/connections")).to_return do
            sleep 0.5
            json_data("id" => "conn-q-#{SecureRandom.hex(4)}", "links" => { "onboarding" => onboarding })
          end
          stub_request(:get, api_url("/connections")).to_return(json_data([]))
          stub_request(:put, %r{/connections/conn-q-\w+\z}).to_return(json_data({}))
          stub_request(:post, %r{/connections/conn-q-\w+/onboarding-url\z})
            .to_return(json_data("links" => { "onboarding" => onboarding }))

          clicks = Array.new(2) do
            Thread.new do
              ActiveRecord::Base.connection_pool.with_connection do
                session = ActionDispatch::Integration::Session.new(Rails.application)
                session.post "/quickbooks/connections", params: params, headers: { "X-Account" => account_id.to_s }
                session.response.status
              end
            end
          end

          expect(clicks.map(&:value)).to eq([303, 303])
          expect(own_connection.call { QubeRails::Connection.where(owner_id: account_id).count }).to eq(1)
          expect(a_request(:post, api_url("/connections"))).to have_been_made.once
        ensure
          own_connection&.call do
            QubeRails::Connection.where(owner_id: account_id).delete_all
            Account.where(id: account_id).delete_all
          end
        end
      end
    end

    it "is behind the app's sign-in" do
      post "/quickbooks/connections"

      expect(response).to have_http_status(:unauthorized)
      expect(QubeRails::Connection.count).to eq(0)
    end

    it "answers 401 when current_account finds no account" do
      QubeRails.config.current_account = ->(_controller) { nil }
      post "/quickbooks/connections", headers: signed_in

      expect(response).to have_http_status(:unauthorized)
      expect(log_output).to include("config.current_account found no signed-in account")
    end

    it "raises naming the initializer when current_account isn't set" do
      QubeRails.config.current_account = nil

      expect { post "/quickbooks/connections", headers: signed_in }
        .to raise_error(QubeRails::NotConfigured, %r{current_account.*config/initializers/qube_rails\.rb})
    end

    it "with simulated: true, makes a new row and a simulated connection for it, and goes back to the page" do
      make_connection(account, qube_id: "conn-q-pending", status: "pending")
      created = stub_request(:post, api_url("/connections"))
                .with { |req| JSON.parse(req.body)["type"] == "simulated" }
                .to_return(json_data("id" => "conn-q-sim", "type" => "simulated"))

      post "/quickbooks/connections", params: { simulated: true, name: "Test file" },
                                      headers: signed_in.merge("Referer" => "http://www.example.com/account")

      row = QubeRails::Connection.find_by(qube_id: "conn-q-sim")
      expect(created).to have_been_requested
      expect(a_request(:post, api_url("/connections"))
        .with(body: { webhook_url: row.webhook_url, name: "Test file", type: "simulated" })).to have_been_made
      expect(row).to have_attributes(owner: account, status: "pending", name: "Test file")
      expect(response).to redirect_to("http://www.example.com/account")
    end

    it "with simulated: true, in development, makes a simulated connection" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
      created = stub_request(:post, api_url("/connections"))
                .with { |req| JSON.parse(req.body)["type"] == "simulated" }
                .to_return(json_data("id" => "conn-q-sim", "type" => "simulated"))

      post "/quickbooks/connections", params: { simulated: true },
                                      headers: signed_in.merge("Referer" => "http://www.example.com/account")

      expect(created).to have_been_requested
      expect(QubeRails::Connection.find_by(qube_id: "conn-q-sim")).to have_attributes(owner: account,
                                                                                      connection_type: "simulated")
      expect(response).to redirect_to("http://www.example.com/account")
    end

    it "doesn't simulate with simulated: false" do
      stub_request(:get, api_url("/connections")).to_return(json_data([]))
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-1", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections", params: { simulated: false }, headers: signed_in

      expect(a_request(:post, api_url("/connections")).with { |req| JSON.parse(req.body)["type"] == "simulated" })
        .not_to have_been_made
      expect(response).to redirect_to(onboarding)
    end

    it "refuses simulated: true in production, making nothing" do
      allow(Rails.env).to receive(:production?).and_return(true)

      post "/quickbooks/connections", params: { simulated: true }, headers: signed_in

      expect(response).to have_http_status(:not_found)
      expect(QubeRails::Connection.count).to eq(0)
      expect(a_request(:post, api_url("/connections"))).not_to have_been_made
    end
  end

  describe "POST /quickbooks/connections/:id/onboarding" do
    let!(:connection) { make_connection(account) }

    it "brings the connection's webhook URL up to date and sends them back through setup" do
      updated = stub_request(:put, api_url("/connections/#{connection.qube_id}"))
                .with(body: { webhook_url: connection.webhook_url })
                .to_return(json_data("id" => connection.qube_id))
      regenerated = stub_request(:post, api_url("/connections/#{connection.qube_id}/onboarding-url"))
                    .to_return(json_data("links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections/#{connection.id}/onboarding", headers: signed_in

      expect(updated).to have_been_requested
      expect(regenerated).to have_been_requested
      expect(response).to have_http_status(:see_other)
      expect(response).to redirect_to(onboarding)
    end

    it "makes QuBe Sync's connection for a row left without one" do
      connection.update!(qube_id: nil)
      stub_request(:get, api_url("/connections")).to_return(json_data([]))
      stub_request(:post, api_url("/connections"))
        .to_return(json_data("id" => "conn-q-9", "links" => { "onboarding" => onboarding }))

      post "/quickbooks/connections/#{connection.id}/onboarding", headers: signed_in

      expect(connection.reload.qube_id).to eq("conn-q-9")
      expect(response).to redirect_to(onboarding)
    end

    it "answers 404 for another account's connection, and asks QuBe Sync nothing" do
      other = Account.create!(name: "Someone else")

      post "/quickbooks/connections/#{connection.id}/onboarding", headers: { "X-Account" => other.id.to_s }

      expect(response).to have_http_status(:not_found)
      expect(a_request(:any, /qube\.example/)).not_to have_been_made
    end

    it "answers 404 for a connection that isn't there" do
      post "/quickbooks/connections/0/onboarding", headers: signed_in

      expect(response).to have_http_status(:not_found)
    end

    it "is behind the app's sign-in" do
      post "/quickbooks/connections/#{connection.id}/onboarding"

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "POST /quickbooks/connections/:id/company_file" do
    let!(:connection) { make_connection(account) }
    let(:company_file) { "https://qube.example/onboarding/abc/company-file" }

    it "brings the webhook URL up to date, renews the links and sends them to switch the company file" do
      updated = stub_request(:put, api_url("/connections/#{connection.qube_id}"))
                .with(body: { webhook_url: connection.webhook_url })
                .to_return(json_data("id" => connection.qube_id))
      regenerated = stub_request(:post, api_url("/connections/#{connection.qube_id}/onboarding-url"))
                    .to_return(json_data("links" => { "onboarding" => onboarding, "company_file" => company_file }))

      post "/quickbooks/connections/#{connection.id}/company_file", headers: signed_in

      expect(updated).to have_been_requested
      expect(regenerated).to have_been_requested
      expect(response).to have_http_status(:see_other)
      expect(response).to redirect_to(company_file)
    end

    it "sends them to the onboarding link when QuBe Sync gives no company file link" do
      stub_request(:put, api_url("/connections/#{connection.qube_id}")).to_return(json_data({}))
      stub_request(:post, api_url("/connections/#{connection.qube_id}/onboarding-url"))
        .to_return(json_data("links" => { "onboarding" => onboarding, "company_file" => nil }))

      post "/quickbooks/connections/#{connection.id}/company_file", headers: signed_in

      expect(response).to redirect_to(onboarding)
    end

    it "answers 404 for a simulated connection, one QuBe Sync never answered, or another account's" do
      simulated = make_connection(account, qube_id: "conn-q-sim").tap { |c| c.update!(connection_type: "simulated") }
      lost = make_connection(account, qube_id: nil, status: "pending")
      other = Account.create!(name: "Someone else")

      post "/quickbooks/connections/#{simulated.id}/company_file", headers: signed_in
      expect(response).to have_http_status(:not_found)
      post "/quickbooks/connections/#{lost.id}/company_file", headers: signed_in
      expect(response).to have_http_status(:not_found)
      post "/quickbooks/connections/#{connection.id}/company_file", headers: { "X-Account" => other.id.to_s }
      expect(response).to have_http_status(:not_found)
      expect(a_request(:any, /qube\.example/)).not_to have_been_made
    end

    it "is behind the app's sign-in" do
      post "/quickbooks/connections/#{connection.id}/company_file"

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "the manage_connection partial" do
    def actions(connection)
      get "/account", headers: signed_in
      Nokogiri::HTML(response.body).at_css("#qube-manage-connection-#{connection.id}")
    end

    it "offers Set up again and Use a different company file on a connected connection, with Turbo off" do
      connection = make_connection(account)
      shown = actions(connection)

      set_up = shown.at_css("form.qube-set-up-again-form")
      switch = shown.at_css("form.qube-use-different-company-file-form")
      expect(set_up["action"]).to eq("/quickbooks/connections/#{connection.id}/onboarding")
      expect(switch["action"]).to eq("/quickbooks/connections/#{connection.id}/company_file")
      expect(switch["data-turbo"]).to eq("false")
      expect(switch.at_css("button").text.strip).to eq("Use a different company file")
    end

    it "offers both on a stalled connection" do
      connection = make_connection(account, status: "stalled")

      expect(actions(connection).at_css("form.qube-use-different-company-file-form")).not_to be_nil
    end

    it "offers only Set up again on a simulated connection" do
      connection = make_connection(account).tap { |c| c.update!(connection_type: "simulated") }
      shown = actions(connection)

      expect(shown.at_css("form.qube-set-up-again-form")).not_to be_nil
      expect(shown.at_css("form.qube-use-different-company-file-form")).to be_nil
    end

    it "offers only Set up again while it isn't set up: pending, set up again after a company file change, or cancelled" do
      pending = make_connection(account, status: "pending")
      cancelled = make_connection(account, qube_id: "conn-q-2", status: "setup_cancelled")

      [pending, cancelled].each do |connection|
        shown = actions(connection)
        expect(shown.at_css("form.qube-set-up-again-form")["action"])
          .to eq("/quickbooks/connections/#{connection.id}/onboarding")
        expect(shown.at_css("form.qube-use-different-company-file-form")).to be_nil
      end
    end

    it "shows a connection QuBe Sync never made as waiting for setup, under the fallback name, with no buttons" do
      lost = make_connection(account, qube_id: nil, status: "pending").tap { |c| c.update!(name: nil) }
      shown = actions(lost)

      expect(shown.at_css(".qube-connection-name").text).to eq("QuickBooks Desktop")
      expect(shown.at_css(".qube-connection-status").text).to eq("Waiting for setup")
      expect(shown.css("form")).to be_empty
    end

    it "shows the connection's name and each status's words" do
      words = { "pending" => "Waiting for setup", "connected" => "Connected", "setup_cancelled" => "Setup cancelled",
                "stalled" => "Not syncing right now" }
      expect(words.keys).to match_array(QubeRails::Connection::STATUSES)

      words.each_with_index do |(status, text), i|
        connection = make_connection(account, qube_id: "conn-q-#{i}", status: status)
        connection.update!(name: "Riverbend Books #{i}")
        shown = actions(connection)

        expect(shown["class"]).to include("qube-connection-#{status}")
        expect(shown.at_css("p.qube-connection-state .qube-connection-name").text).to eq("Riverbend Books #{i}")
        expect(shown.at_css(".qube-connection-status").text).to eq(text)
        expect(shown.at_css(".qube-connection-stall")).to be_nil unless status == "stalled"
      end
    end

    it "says what to do for each stall reason, and something for one it doesn't know" do
      advice = { "not_checking_in" => "Turn on the computer with QuickBooks, and check the Web Connector is running.",
                 "quickbooks_unavailable" => "Open the company file in QuickBooks on that computer.",
                 nil => "Check the computer with QuickBooks and its Web Connector.",
                 "something_new" => "Check the computer with QuickBooks and its Web Connector." }

      advice.each_with_index do |(reason, text), i|
        connection = make_connection(account, qube_id: "conn-q-#{i}", status: "stalled")
        connection.update!(stall_reason: reason)
        stall = actions(connection).at_css("p.qube-connection-stall")

        expect(stall.text).to eq(text)
        expect(stall["class"]).to include("qube-connection-stall-#{reason.nil? || reason == "something_new" ? "other" : reason}")
      end
    end

    it "puts the state above the buttons" do
      shown = actions(make_connection(account, status: "stalled").tap { |c| c.update!(stall_reason: "not_checking_in") })

      expect(shown.element_children.map { |e| e["class"].to_s.split.first }).to eq(
        %w[qube-connection-state qube-connection-stall qube-set-up-again-form qube-use-different-company-file-form]
      )
    end
  end

  describe "DELETE /quickbooks/connections/:id" do
    let(:invoice) { Invoice.create!(number: "1001", account: account) }

    it "deletes QuBe Sync's connection, then the row with its runs and links" do
      connection = make_connection(account)
      run = make_run(invoice, connection)
      run.update!(state: "completed")
      connection.link(invoice, qb_kind: "invoice", qb_id: "TXN-1")
      deleted = stub_request(:delete, api_url("/connections/#{connection.qube_id}")).to_return(status: 204)

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(deleted).to have_been_requested
      expect(response).to have_http_status(:see_other)
      expect(QubeRails::Connection.exists?(connection.id)).to be(false)
      expect(QubeRails::Run.exists?(run.id)).to be(false)
      expect(QubeRails::QuickbooksRecord.where(connection_id: connection.id)).to be_empty
    end

    it "tells the app's ConnectionEvents first, inside the delete" do
      connection = make_connection(account)
      stub_request(:delete, api_url("/connections/#{connection.qube_id}")).to_return(status: 204)
      seen = nil
      allow_any_instance_of(QuickbooksDesktop::ConnectionEvents).to receive(:disconnected) do |events|
        seen = QubeRails::Connection.exists?(events.connection.id)
      end

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(seen).to be(true)
      expect(QubeRails::Connection.exists?(connection.id)).to be(false)
    end

    it "deletes cleanly with no connection_events set" do
      QubeRails.config.connection_events = nil
      connection = make_connection(account)
      run = make_run(invoice, connection).tap { |r| r.update!(state: "completed") }
      connection.link(invoice, qb_kind: "invoice", qb_id: "TXN-1")
      stub_request(:delete, api_url("/connections/#{connection.qube_id}")).to_return(status: 204)

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(response).to have_http_status(:see_other)
      expect(QubeRails::Connection.exists?(connection.id)).to be(false)
      expect(QubeRails::Run.exists?(run.id)).to be(false)
      expect(QubeRails::QuickbooksRecord.where(connection_id: connection.id)).to be_empty
    end

    it "takes one QuBe Sync already deleted, and one it never made" do
      gone = make_connection(account, qube_id: "conn-q-gone")
      stub_request(:delete, api_url("/connections/conn-q-gone")).to_return(status: 404, body: "{}")
      never = make_connection(account, qube_id: nil, status: "pending")

      delete "/quickbooks/connections/#{gone.id}", headers: signed_in
      delete "/quickbooks/connections/#{never.id}", headers: signed_in

      expect(QubeRails::Connection.where(id: [gone.id, never.id])).to be_empty
    end

    it "is refused while a run hasn't ended, and when QuBe Sync doesn't answer" do
      connection = make_connection(account)
      run = make_run(invoice, connection)

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in, env: { "HTTP_REFERER" => "/account" }

      expect(response).to redirect_to("/account")
      expect(flash[:qube_rails_error]).to eq(QubeRails.t(QubeRails::ConnectionsController::RUNS_GOING))
      expect(a_request(:delete, api_url("/connections/#{connection.qube_id}"))).not_to have_been_made
      get "/account", headers: signed_in
      expect(response.body.scan(QubeRails.t(QubeRails::ConnectionsController::RUNS_GOING).gsub("'", "&#39;")).size).to eq(1)
      get "/account", headers: signed_in
      expect(response.body).not_to include("qube-error")

      run.update!(state: "failed")
      stub_request(:delete, api_url("/connections/#{connection.qube_id}")).to_timeout
      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(flash[:qube_rails_error]).to eq(QubeRails.t(QubeRails::ConnectionsController::NO_ANSWER))
      expect(QubeRails::Connection.exists?(connection.id)).to be(true)
    end

    it "is refused while a request hasn't ended" do
      connection = make_connection(account)
      QubeRails::QueuedRequest.create!(connection: connection, operation: "find_customer", record: invoice,
                                       reference: "find_customer-1-x", state: "retryable")

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(flash[:qube_rails_error]).to eq(QubeRails.t(QubeRails::ConnectionsController::RUNS_GOING))
      expect(QubeRails::Connection.exists?(connection.id)).to be(true)
    end

    it "isn't held up by the engine's own link check" do
      connection = make_connection(account)
      QubeRails::QueuedRequest.create!(connection: connection, operation: "qube_rails.check_links:customer",
                                       record: connection, reference: "check-1-x", state: "queued", qube_id: "q-1")
      deleted = stub_request(:delete, api_url("/connections/#{connection.qube_id}")).to_return(status: 204)

      delete "/quickbooks/connections/#{connection.id}", headers: signed_in

      expect(deleted).to have_been_requested
      expect(QubeRails::Connection.exists?(connection.id)).to be(false)
      expect(QubeRails::QueuedRequest.count).to eq(0)
    end

    it "answers 404 for another account's connection" do
      other = make_connection(Account.create!(name: "Other"))

      delete "/quickbooks/connections/#{other.id}", headers: signed_in

      expect(response).to have_http_status(:not_found)
      expect(QubeRails::Connection.exists?(other.id)).to be(true)
    end
  end
end
