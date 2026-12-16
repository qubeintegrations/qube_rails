# qube_rails

QuBe Sync's Rails engine, for QuickBooks Desktop through [qubesync.com](https://qubesync.com). It
holds the part of an integration that's the same in every Rails app:

- tables of its own: your customers' **connections** (an account can have several, one per
  company file), the **runs** your app starts (and any plain **requests**), and the **QuickBooks ids** it learns, each kept
  against its connection;
- onboarding: make a connection for the signed-in account, or send one of its connections back
  through QuBe Sync's setup;
- the webhook endpoint (verify the signature, find the row, enqueue) and its job (check the event
  is that run's or that connection's, apply it, call your handler);
- the start route, a page's "Send to QuickBooks" button (`start_operation_path`);
- the question routes (answer by choice, search a record field) and the question partial;
- `QubeRails::Operation` and `QubeRails::ConnectionEvents`, the bases of your classes.

Your app keeps its own code, which this gem never names: one initializer and an operation class
per way it starts a workflow. A class for a connection's events is optional: a
`QubeRails::ConnectionEvents` subclass, named by `config.connection_events`, when your app reacts
to them (`connected`, `setup_cancelled`, `stalled`, `resumed`, `company_file_changed`,
`links_checked`, `disconnected`; [Connections](#connections)). Without one, the engine's own
applies each event and logs. Your own tables need no QuBe columns. Update the engine with `bundle update qube_rails`; your files stay as you wrote them.

Needs Ruby 3.3 or later and Rails 7.0 or later, and the [qube_sync](https://rubygems.org/gems/qube_sync)
gem 0.5.0 or later, which it installs. Works on PostgreSQL, MySQL and SQLite.

## Install

```ruby
# Gemfile
gem "qube_rails", ">= 0.2.0"
```

```sh
bundle install
bin/rails g qube_rails:install
bin/rails db:migrate
```

The generator writes:

- `config/initializers/qube_rails.rb`, every setting, commented;
- the engine's migration (`bin/rails qube_rails:install:migrations`), which adds
  `qube_connections`, `qube_runs`, `qube_notifications` and `qube_quickbooks_records`;
- `mount QubeRails::Engine => "/"` in `config/routes.rb`;
- `<%= qube_rails_assets %>` in your layout's `<head>`, the question's behaviour script
  ([Styling](#styling)).

Fill in `current_account` in the initializer before anything else: onboarding and the question
routes both need it.

## Routes

Relative to where the engine is mounted (`"/"` above):

| Route | What it does |
| --- | --- |
| `POST quickbooks/connections` | Connect, for the signed-in account (`current_account`). Sends its newest connection that isn't connected yet (`pending`, a connection set up again after a company file change included, or `setup_cancelled`) back through setup, so clicking Connect again doesn't pile up connections. Makes a new one (the row, then QuBe Sync's connection with the row's webhook URL and its type, then its `qube_id`, with an optional `name`) when the account has none of that type, or with `new: true` (read as a boolean: `true`, `"true"`, `"1"` and `1` all count), which still reuses a row QuBe Sync never made (no `qube_id`). A double click makes one connection (see [Connections](#connections)). A never-connected row no event has typed yet (`revision` nil; a row from before 0.2.1, which the migration labelled `realtime`) of another type is first asked about (`refresh_type!` with a short timeout and no retries, at most three, stopping at the first that gets no answer) and reused when QuBe Sync says it's of the type asked; one QuBe Sync typed is kept with `revision` 0, so it isn't asked again; if QuBe Sync can't say, that's logged and a new one is made. The type is the `type` param, `realtime` or `standard`, else `config.connection_type` (`"realtime"` by default, since workflows run only on realtime connections); any other `type` answers 422. The row keeps it as `connection_type`. Redirects (303) to the setup. With `simulated: true`, outside production, it makes a new connection to a simulated QuickBooks company file instead, connected as it's made, and redirects back: for testing with no Windows computer. In production that answers 404. |
| `POST quickbooks/connections/:id/onboarding` | One of the signed-in account's connections, back through setup, with its webhook URL brought up to date (or made at QuBe Sync, for a row QuBe Sync never answered). Another account's connection answers 404. |
| `POST quickbooks/connections/:id/company_file` | "Use a different company file" for one of the signed-in account's connections: its webhook URL brought up to date, its links renewed (`POST /api/v2/connections/:id/onboarding-url`), and a redirect (303) to its `links.company_file`, QuBe Sync's page for switching it to another company file (its onboarding link if QuBe Sync gives none). A simulated connection, one QuBe Sync never answered, or another account's answers 404. |
| `POST quickbooks/connections/:id/links/:link_id/confirm`, `.../reject` | One of the signed-in account's connections' links under review (found on the new company file under another name) settled from `qube_rails/review_links`: the same record (`Connection#confirm_link`) or not (`#reject_link`), then a redirect (303) back. One settled already (a second click, another tab) redirects back unchanged. Another account's connection, or a link on another connection, answers 404. |
| `DELETE quickbooks/connections/:id` | Disconnects one of the signed-in account's connections: QuBe Sync deletes its connection (already gone counts), then the row goes, with its runs, requests and QuickBooks links. Refused while a run or request hasn't ended (the engine's own link checks aside: they go with it); another account's connection answers 404. Show its message with `render "qube_rails/error"`. |
| `POST operations/:operation/:id` | `start_operation_path`: a page's "Send to QuickBooks" button. Starts that operation (a `config.operations` slug; any other, or a plain request's, answers 404) for the record its `find_for_start` finds (`records_for(account).find(id)`), on the account's connected company file (or the one `connection_id` names), then redirects (303) back. Refusals go to `flash[:qube_rails_error]` ([Starting from a page](#starting-from-a-page)). Behind your sign-in and CSRF. |
| `POST webhooks/qube/runs/:id` | A run's webhooks. |
| `POST webhooks/qube/connections/:id` | A connection's webhooks. |
| `POST webhooks/qube/requests/:id` | A plain request's webhooks ([Plain requests](#plain-requests)). |
| `POST qube/questions/runs/:id` | Your user's answer to the run's question, from the partial. Behind your sign-in and CSRF. |
| `GET qube/questions/runs/:id/search` | A record field's matches, as JSON. Behind your sign-in. |
| `POST qube/runs/:id/redeliver` | A run that looks stuck (`Run#looks_stuck?`: confirmed, not ended, and quiet for 10 minutes while running or waiting on a question this app never got): asks QuBe Sync to send its latest event again, from the run status partial's "Check for updates" button. Behind your sign-in and CSRF, and `authorize_question`. |
| `POST qube/runs/:id/retry_start` | A start QuBe Sync never confirmed, or one refused as `realtime_required`, sent again with the same reference, from the run status partial. Behind your sign-in and CSRF, and `authorize_question`. |
| `GET qube/storyboard`, `GET qube/storyboard/:screen` | Every screen the partials show, from sample data, in your layout ([Styling](#styling)). Only while `config.storyboard` is true (404 otherwise); behind your sign-in. Its search (`GET qube/storyboard/:screen/search`) answers from the samples and its forms post to a no-op (`POST qube/storyboard/:screen/answer`): nothing reaches QuBe Sync or the database. |

The webhook routes verify the signature (401 if it doesn't check out), answer 404 when the row
isn't there, enqueue, and answer 200. No sign-in, no CSRF, the raw body, any content type, up to
5 MB. Each id in a URL is only a pointer: the job checks the signed event's reference and
connection id against the row (a request's event, its id).

Onboarding and the question routes inherit your `ApplicationController` (the `parent_controller`
setting), so its sign-in and CSRF protection apply. Your views reach the routes through the
engine's proxy: `qube_rails.connections_path`, `qube_rails.connection_onboarding_path(connection)`,
`qube_rails.connection_company_file_path(connection)`, `qube_rails.connection_confirm_link_path(connection, link)`, `qube_rails.connection_reject_link_path(connection, link)`, `qube_rails.connection_path(connection)`
(with `method: :delete`).

Two buttons cover it: Connect, for an account setting up its first company file (or finishing a
setup it started), and, once it has one, Connect another company file:

```erb
<%= button_to "Connect QuickBooks Desktop", qube_rails.connections_path,
              form: { data: { turbo: false } } %>
<%= button_to "Connect another company file", qube_rails.connections_path,
              params: { new: true, name: "Second file" }, form: { data: { turbo: false } } %>
<% if Rails.env.development? %>
  <%= button_to "Connect a simulated QuickBooks (for testing)", qube_rails.connections_path,
                params: { simulated: true } %>
<% end %>
```

Connect redirects to QuBe Sync's setup, on another site, so its forms need `data-turbo="false"`
in an app with Turbo (Rails 7 and later): Turbo submits a form with `fetch`, which the browser
won't follow to another origin, and the button would do nothing.

Once a connection is set up, keep its setup within your customer's reach: they need it when
QuickBooks moves to another computer, the Web Connector entry is removed, or they want this
connection on another company file. On the page that shows its QuickBooks status:

```erb
<%= render "qube_rails/manage_connection", connection: connection %>
```

It shows the connection's state first, for every row: its `name` (or "QuickBooks Desktop"), its
status ("Waiting for setup", "Connected", "Setup cancelled" or "Not syncing right now") and, while
it's stalled, what to do for its `stall_reason`: turn on the QuickBooks computer and check the Web
Connector runs (`not_checking_in`), or open QuickBooks with the company file
(`quickbooks_unavailable`). Below that, "Set up QuickBooks again" (`connection_onboarding_path`) for any connection QuBe Sync has
made (`Connection#set_up_again?`): set up, or not set up yet (`pending`, as it is right after "Use
a different company file", or `setup_cancelled`), so a customer who leaves the setup halfway can
go back to it. "Use a different company file" (`connection_company_file_path`) shows beside it
only while the connection is connected or stalled (`Connection#set_up?`) and isn't simulated
(`#company_file_switchable?`). Both have Turbo off. For a row QuBe Sync never made it shows the
state and no buttons: offer Connect then. Both links carry the onboarding token and expire with it, so each button renews
them when clicked rather than keeping one.

## Settings

In `config/initializers/qube_rails.rb`, the only place the engine reads your app from:

```ruby
QubeRails.configure do |config|
  config.operations = { "create_invoice" => "QuickbooksDesktop::CreateInvoice" }
  config.current_account = ->(controller) { controller.current_user.account }
  # config.connection_events = "QuickbooksDesktop::ConnectionEvents" # to react to a connection's events
end
```

| Setting | What it is | Default |
| --- | --- | --- |
| `operations` | slug => operation class *name* (resolved when used, so code reloading works) | none: raises |
| `connection_events` | your `QubeRails::ConnectionEvents` subclass's name, when your app reacts to a connection's events; a name that isn't a class raises on the first webhook | `"QubeRails::ConnectionEvents"`: applies each event and logs |
| `current_account` | `->(controller) { account }`: the signed-in customer's account, which owns its connections. nil answers 401. | none: raises |
| `authorize_question` | `->(controller, record, run) { true }` when the signed-in user may answer or search that run's question. The run carries its `operation` and its `connection` (whose `owner` connected it). Only `true` allows; anything else answers 404 (search: `[]` with 404), as for a missing run, and is logged. | allows only when `current_account` owns the run's connection (compared by type and id, so a nil or unsaved account never matches) |
| `enqueue` | `->(delivery) { ... }`, handing `{ kind:, id:, body: }` (kind `"run"` or `"connection"`) to a queue | ActiveJob: `QubeRails::WebhookJob` on `queue` |
| `queue` | the ActiveJob queue | `:default` |
| `connection_type` | the type Connect makes connections as: `"realtime"` (workflows run only on these) or `"standard"` (for an app that only queues requests); anything else raises `ArgumentError`. Connect's `type` param overrides it per click. | `"realtime"` |
| `job_attempts` | how many times `QubeRails::WebhookJob` runs a delivery whose work raised, with a growing wait, before it logs an error and raises to your adapter (read when the job class loads) | `10` |
| `dedupe` | where each run's taken notification delivery ids are kept: `once(run, delivery_id) { }`, or `seen?(key)` / `remember(key)` | `QubeRails::DatabaseDedupe`: the engine's `qube_notifications` table, in the handler's transaction |
| `parent_controller` | the controller onboarding and the questions inherit | `"ApplicationController"` |
| `ui_classes` | your CSS classes for the engine's screens, by piece (`{ button: "rounded-md bg-indigo-600 px-3 py-2 text-white" }`), added beside the `qube-` classes ([Styling](#styling)); an unknown piece raises, naming them | `{}` |
| `storyboard` | whether `GET qube/storyboard` shows every screen with sample data | `Rails.env.development?` |
| `api_key` | | `QUBE_API_KEY` |
| `base_url` | | `QUBE_URL`, else `https://qubesync.com` |
| `webhook_secret` | a secret, or a list while one rotates | `QUBE_WEBHOOK_SECRET` |
| `webhook_url` | the base of every webhook URL | `QUBE_WEBHOOK_URL` |

A setting your app hasn't written raises `QubeRails::NotConfigured`, naming the initializer, the
first time it's needed, so nothing silently passes. The environment is read at first use.
Secrets are never logged, and `QubeRails.config.inspect` hides them.

`controller` is the engine's controller handling the request, a subclass of your
`ApplicationController`, so `current_user` and your other helpers are on it.

Set `authorize_question` only to change who may answer. The default lets the account that owns
the run's connection answer it, which is right for most apps. Set your own to check more (that
this user may see the record) or less (staff who act for any account):

```ruby
config.authorize_question = ->(controller, record, run) {
  run.connection.owner == controller.current_user.account && controller.current_user.can_edit?(record)
}
```

A notification (e.g. one page of a sync) is taken once per run by its `delivery_id`. By default the id
goes in `qube_notifications` inside the run row's lock and the same transaction as your
`notification` handler: a redelivery finds the row and is skipped, and a handler that raises rolls
its row back with its own writes, so the retry runs it again. `QubeRails::CacheDedupe` keeps the
ids in `Rails.cache` instead (`config.dedupe = QubeRails::CacheDedupe.new(Rails.cache, expires_in:
1.day)`); it needs a cache your workers share (Redis, Solid Cache), and it isn't transactional: a
crash between the handler's commit and the cache write runs the handler again.

## Background work

QuBe Sync's webhooks are handled in the background. The endpoint verifies a delivery, answers 200
at once, and hands the work to `QubeRails::WebhookJob`, an ActiveJob, so it runs on whatever queue
your app's ActiveJob uses (Sidekiq, Solid Queue, GoodJob...). Most apps change nothing here; set
`queue` to put it on a queue other than `:default`.

If your app's workers don't run ActiveJob (e.g. plain Sidekiq workers), set `enqueue` to hand the
delivery to your own worker, and have that worker call `QubeRails.run` with what it was given:

```ruby
# config/initializers/qube_rails.rb
config.enqueue = ->(delivery) {
  QubeDeliveryWorker.perform_async(delivery[:kind], delivery[:id], delivery[:body])
}

# app/workers/qube_delivery_worker.rb
class QubeDeliveryWorker
  include Sidekiq::Job

  def perform(kind, id, body)
    QubeRails.run(kind, id, body)
  end
end
```

Retries are your queue's. QuBe Sync stops sending a delivery once your endpoint has answered 200,
so if the work fails later, your queue is the only thing that will run it again. The endpoint
answers 200 only once the enqueue has taken the delivery: when it returns `false` (ActiveJob 7.1+
does when the adapter couldn't enqueue) or raises, the endpoint answers 503, logged without the
body, and QuBe Sync sends it again.

`QubeRails.run` raises when it can't do the work (a handler of yours raised, the database is down,
the run's operation was taken out of `operations`, or a connection's event came before the
connection's id was saved: `QubeRails::NotReady`). `QubeRails::WebhookJob` retries it itself
(`retry_on`, with a growing wait), `job_attempts` times in all, since Solid Queue, GoodJob and
`:async` don't retry a job that raises. When the attempts run out it logs an error ("QuBe Sync:
gave up on a webhook ...") and raises, so your adapter sees the failure. With Sidekiq, its own
retries (25 by default) follow ActiveJob's, so a failing delivery is tried `job_attempts` times
and then Sidekiq's; set `job_attempts` to 1 to leave retrying to Sidekiq alone, or lower it. With
your own `enqueue`, your worker's retries are the only ones.

One case isn't retried: a delivery whose run, connection or record has been deleted from your
database since it arrived. The endpoint answers 404 unless the run or connection row exists, and
your app saves a record before starting its run, so a row that's missing by the time the job runs
was deleted, and retrying would never succeed. `QubeRails.run` logs a warning ("QuBe Sync:
dropped ...") and returns.

## Environment

| Variable | What it is |
| --- | --- |
| `QUBE_API_KEY` | your app's API key; `qube env --write .env` writes it |
| `QUBE_WEBHOOK_SECRET` | your app's webhook secret; `qube env --write .env` writes it |
| `QUBE_URL` | `https://qubesync.com` unless you're told otherwise |
| `QUBE_WEBHOOK_URL` | the base of each run's and each connection's webhook URL: `qube listen --write-env .env` writes it in development, and in production it's your app's `/webhooks/qube` |

## Connections

A `QubeRails::Connection` is one company file: `owner` (your account), `qube_id` (QuBe Sync's
id, nil until it answers), `name`, `status` (`pending`, `connected`, `setup_cancelled`,
`stalled`), `stall_reason`, `revision`, `connection_type` (`realtime`, `standard` or
`simulated`), `company_file_changed_at` (when the customer last switched it to another
company file) and `company_file_revision` (that switch's event revision). `QubeRails::Connection.owned_by(account)` lists an account's.

A connection's type can't be changed through the API: the customer upgrades a standard one to
realtime from its page in the QuBe Sync dashboard. Its next event carries the new type, and
`connection.refresh_type!` reads it at once (`GET /api/v2/connections/:id`).

Its own events (QUBE_WEBHOOK_URL/connections/<id>) update `status`, `stall_reason`, `connection_type` and `revision`
when the event is for that connection (`qube_id`) and newer than the last one applied, under the
row's lock. Then `config.connection_events` runs, with `connection` and `owner`: the engine's own
class, whose hooks log, or your subclass.

An event can come before the row has its `qube_id`: a simulated connection sends
`connection.connected` as it's made, before `create_connection` has answered. Such an event finds
QuBe Sync's connection made with the row's webhook URL and keeps its id, or raises
`QubeRails::NotReady`, so the job tries again shortly. Connect does the same for a row left
without an id (a crash between the create and the save), so one row never gets two connections.

Adopting lists the app's connections (`GET /api/v2/connections`, which isn't paged) and takes
only the one with the row's webhook URL that has never connected (`last_connected_at` is null,
or it's simulated, since a simulated connection connects as it's made),
was made at or after the row (its `created_at`, with five minutes allowed for clock difference),
and has the row's name when the row has one; if two qualify it takes neither. A connection with no
`created_at` (from a server before it sent one) is never adopted, and that's logged.
So a row id used again (MySQL 5.7 after a restart, a restored database) never takes an old
connection. The unpaged listing is acceptable because it only runs for a row without an id,
which is rare: a lost create, or an event that beat the save.

Two clicks on Connect at once (a double click, or a second tab) make one row and one QuBe Sync
connection. Finding the account's row without a `qube_id`, or writing a new one, runs under a lock
on the account's own row (`SELECT ... FOR UPDATE`, held for those statements only; on SQLite a
write that changes no row takes the database's write lock instead), so the second click finds the
first's row. The create then runs under that connection row's lock, read again once it's held, so
the second click waits for the first's create and takes its connection instead of making a second.
`new: true` reuses a row without a `qube_id` the same way, and a row still pending that was made
in the last 10 seconds (when a `name` is sent, only a row of that name), so a double click on "Connect another company file"
whose first create was quicker than the second click goes to the first's setup. SQLite has no row
locks, and holding its single write lock over a call to QuBe Sync would hold up every write in the
app, so there the row is only read again before the create: a second click that comes while the
first's create is still waiting on QuBe Sync can still make a second connection.

`connection.company_file_changed` comes when the customer chooses "Use a different company file"
on the connection's setup page. The connection id stays the same, and every ListID, TxnID and
EditSequence stored for it is the old file's. The "new" file is often the same company (renamed,
moved, restored from a backup, copied to a new server) and keeps its ids, so they aren't thrown
away: they're checked. In the same transaction as the status and revision, the engine:

- sets `status` back to `pending` (it is set up again, so the Web Connector is installed again
  from the setup page; `connection.connected` follows when it checks in) and clears
  `stall_reason`;
- marks the connection's `qube_quickbooks_records` rows stale (`stale_since`). A stale link is
  kept but never used: `qb_id_for`, `find_linked`, `quickbooks_record`, `in_quickbooks` and
  `sync_status` don't see it, so `quickbooks_ref` refers to the record by name and no request goes
  out with an old id (`connection.stale_links` lists them);
- deletes its sync marks, so the next sync's `last_synced_at` is nil;
- sets `company_file_changed_at`: a run from before it no longer counts for `sync_status`, so a
  record sent to the old file reads `:not_sent` until its link is checked, and a check queued
  before it settles nothing (its answer may be the old file's) and is asked again;
- sets `company_file_revision` to the event's revision.

Events can arrive out of order. A `connection.company_file_changed` that comes after a later event
(a retried delivery landing after `connection.connected`) still forgets the old file when its
revision is newer than `company_file_revision`: the links go stale and are checked, and your
`company_file_changed` hook runs (so you set aside ids you keep yourself), but `status` and
`revision` are left alone. A redelivery of one already applied does nothing.

Then your `company_file_changed(event)` runs (by default it logs). Set aside any QuickBooks ids
your app keeps itself for that connection, and tell the customer to finish the setup.

When `connection.connected` comes, the engine checks the stale links against the file the
connection opens now (`QubeRails::LinkCheck`): a plain request per kind (`customer.query`,
`invoice.query`...) asking for up to 50 of its ids at once, by ListID, or by TxnID for a
transaction, and the next 50 when that answer is in. Which id a kind's query takes comes from the
qube_sync gem (`Operations::INDEX`'s `id_param`), or from the engine's own lists on an older gem;
a kind that can't be looked up by id (company, preferences, a kind your app named itself) is never
queried: its links are kept as missing (below) as soon as the check starts, and reported in
`links_checked` like a checked batch. For each id:

- found with the same name (a list record's FullName, a transaction's RefNumber, compared
  ignoring case and spacing; blank and blank are the same): the link is kept, current again, with
  the answer's EditSequence. A link kept without a name (`name: nil`) is kept on its id alone;
- found under another name: the link is held for review (`review_since`, and `review_name`, the
  name QuickBooks has now; `connection.review_links`), unused, and its record waits (below) until
  your app settles it;
- not found: the link is kept as missing (`missing_since`, `connection.missing_links`), unused
  like a stale one, so the record reads as not in QuickBooks and is matched by name (or asks your
  user) when it's next sent. The next company file change makes it stale again and checks it,
  so a customer who picked the wrong file and switches back gets their links back.

Why a found id isn't enough: QuickBooks stamps every ListID and TxnID with its record's creation
time (`<hex counter>-<TimeCreated as unix seconds>`, checked on QuickBooks Enterprise 24 for
customers, items, accounts and invoices), so two files sharing an id share an origin: one was
copied or restored from the other. After a copy the files go their own ways, and people reuse a
record by renaming it, so an id found under another name may be another record now. Your
customer decides:

```erb
<%= render "qube_rails/review_links", connection: connection %>
```

lists the connection's links under review (the oldest 100, `Connection::REVIEW_LINKS_SHOWN`), each
with its record (its model's name, or what an optional `label: ->(record) { ... }` returns), the
name it was kept with and QuickBooks' name now, and two buttons: "Same record" (`confirm_link`)
and "Not the same" (`reject_link`). They post to the connection's links routes (above), which
redirect back to the page, so Turbo can stay on. It renders nothing while no link is under review,
so it can sit on the connection's page for good. Or ask your own way:

```ruby
connection.review_links.each do |link|
  # Ask: is link.record (kept as link.name) the record QuickBooks now calls link.review_name?
end
connection.confirm_link(link) # yes: current again, with QuickBooks' name
connection.reject_link(link)  # no: missing, so the record is matched by name or added when sent
```

Until a record's link is settled (current, missing, or replaced by a run), nothing is sent for it:
`Operation.start` and `Request.queue` raise `QubeRails::LinkBeingChecked` while it's being checked
and `QubeRails::LinkNeedsReview` while it waits for review (both `NotReady`), so retry them from a
job. A record with no link goes as before. The next company file change makes stale again every
link, under review and missing ones too, and checks them all.

**Work from the old file.** A run or plain request made before `company_file_changed_at` (as
this app applied the change) is the old file's. That time is when the webhook was applied, not
when the customer switched, so a run started in between counts as the old file's too. It may have
run on either file, so its ids are checked rather than trusted or dropped.

- Its late events are still applied (state, outcome, revision) and your handlers still run. No
  sync mark advances, and `connection.link` (so `link_references` too) writes its link stale,
  with the id the answer gave, however the handler reaches the connection
  (`Connection#holding_links`, per connection id for the handler's fiber). A held link never
  displaces a current one: then nothing is written and `link` returns nil. Once the connection is
  connected, `LinkCheck` looks the stale links up on the open file: an old file's id goes missing,
  one the open file has is current again. A completed old run then counts for `sync_status` once
  its record's link is current.
- It's never sent again, and never ended here on the engine's say-so alone. Before
  `Operation.start`, `Request.queue`, `run.retry_start!` or `request.retry_queue!` sends a record
  whose last run or request is the old file's and hasn't ended here, the engine settles it with
  QuBe Sync first (`QubeRails::OldFileWork`), outside the connection's lock and before it checks
  the record's links, so a live old run is cancelled even while they're checked:
  - a run QuBe Sync knows (a `qube_run_id`, or one found by its reference with
    `GET .../workflow-runs?reference=`) is cancelled there (`links.cancel`; a 409 is read
    again). One that ended `failed` or `cancelled` is ended here with that state. One QuBe Sync
    completed may have added the record to the open file, so nothing new starts: its ending is
    asked for again (`redeliver`), and the record waits for it (its `sync_status` reads
    `:sending`), then for its link's check. If the ending still hasn't come
    `OldFileWork::DELIVERY_WINDOW` (a day) after the run's last send, the run QuBe Sync returns is
    applied in its place, through your operation's own handler (links stale), or, when the
    operation or record is gone, the run is just ended here `completed`;
  - a request QuBe Sync knows (a `qube_id`) is read there: one still `waiting` or `retryable` is
    discarded first, and it's ended here with the state QuBe Sync answers (`discarded`, `error`,
    `timed_out`). One QuickBooks answered (`response_received`) waits for its webhook, which
    brings the answer to your handler (links stale), for up to `OldFileWork::DELIVERY_WINDOW`
    (a day, beyond QuBe Sync's retries) after its last send; after that it's ended here without it,
    so your handler never sees that answer and the record can be queued again. The engine's own
    link checks from the old file are ended here at once, with no call: their answers settle
    nothing, so the open file's check goes straight away;
  - one QuBe Sync never acknowledged (no id, and no run found by its reference) is ended here once
    `OldFileWork::UNCONFIRMED_AFTER` (5 minutes, well over the client's 60-second limit) has passed
    since it was last sent (each start, queue and retry stamps `updated_at`), so a send still in
    flight can't land after it: a run `cancelled`, with `cancel_reason` from
    `status.company_file_changed`, a request `failed`, with `error`
    `{"error_type" => "company_file_changed"}`. A run refused as `realtime_required` is ended so
    at once (QuBe Sync stored nothing). Should a send land later all the same, its webhooks still
    apply to the ended row (state, links stale), and nothing is sent for it again;
  - anything else (QuBe Sync doesn't answer, a run it hasn't ended, a request QuickBooks has)
    raises `QubeRails::OldFileWorkPending` (a `NotReady`), and nothing new is sent: retry it from a
    job.

  Once it has ended, a new run or request is made with a new reference, built from the record as it
  is now. Its revision isn't touched, so its last webhooks still apply. A retry of a row that has
  ended raises `ArgumentError`, as before, and so does one whose record is gone.

Two things it doesn't do, by design: an old-window handler that links an id already current keeps
the current row as it is, EditSequence included (the next write reads a fresh one or meets a
conflict question), and a plain request QuickBooks answered whose webhook never came within a day
is ended without its answer, so queueing the record again sends it again.

#### The rules, in one place

For porting or reviewing (the Python and Node libraries copy these). "Old" means: made before the
connection's `company_file_changed_at` and not ended here. "Last send" is the later of
`created_at` and `updated_at`, which each start, queue and retry stamps.

1. **Late events of old work** are applied as usual and your handlers run, but no sync mark
   advances and every `link` on that connection writes the row stale with the id given; a link
   onto an id or record that's current writes nothing (nil). Then, if the connection is connected,
   its stale links are checked.
2. **Sending a record whose latest run or request is old** (start, queue or a retry) first settles
   it with QuBe Sync, outside the connection lock and before the record's link check; a retry of an
   ended row, or one whose record is gone, raises `ArgumentError`.
   - Run, `realtime_required`: ended here `cancelled`.
   - Run without a `qube_run_id`: looked up by reference; not found and last sent over 5 minutes
     ago, ended here `cancelled` (`cancel_reason` `status.company_file_changed`); not found and
     sooner, pending.
   - Run QuBe Sync knows: cancelled there (409 or 404: read it). `failed` or `cancelled`: ended
     here so. `completed`: redelivered and pending, until a day after its last send, then its run
     resource is applied as its completed webhook (or it's just ended `completed`). Anything else:
     pending.
   - The engine's own link check: ended here `failed` at once.
   - Request without a `qube_id`: last sent over 5 minutes ago, ended here `failed`
     (`{"error_type" => "company_file_changed"}`); sooner, pending.
   - Request QuBe Sync knows: read; `waiting`/`retryable` discarded and read again; 404 ended
     `failed`; `response_received` pending until a day after its last send, then ended so;
     `error`/`timed_out`/`discarded` ended with QuBe Sync's state and error; anything else pending.
   - Pending raises `OldFileWorkPending` (a `NotReady`) and sends nothing. Ending here writes the
     state under the row lock, only if it hasn't ended meanwhile, and keeps the revision.
3. **Sync status**: an old run not ended here reads `:sending`; an old run that completed counts
   once the record's link is current; any other old run counts as none.
4. **Link checks give up** on a kind when, among its checks since the change, counted newest first
   and stopping at the first ended one that isn't failed, 3 failed (error, timeout, discard, an
   answer it can't trust, no answer) or 3 queues were refused 400, 404 or 422 (other refusals don't
   count). Its stale links are then kept missing and reported. A later trusted answer settles stale
   and missing links alike (each locked): found under the same name, current; under another, held
   for review with missing cleared.
5. **No answer**: a check QuBe Sync took, unanswered for an hour counted from the later of its own
   and the connection's last change, is failed under its lock (`no_answer`) and queued again when a
   held record is sent while the connection is connected. A late answer to it is still settled and
   reported.
6. **Reports** (`links_checked`) run inside the answer's row lock; the next batch is queued after.

QuickBooks answers a query by id with a 500 warning when an id isn't there, naming only the
first missing one, and still returns every id it has, so an id the answer leaves out is missing. An answer the engine can't trust (a row it didn't ask for, an odd shape) settles
nothing, and is logged. A check is safe to run twice: it asks only about links still stale, a
delivery is taken once, and a second `connected` while a check is going reuses it. A run that
links a record on the new file makes its link current at once. A link whose check fails (or
whose answer can't be trusted, or whose queue or next batch couldn't be sent) stays stale. It's
asked about again on the connection's next event, by `connection.check_stale_links`, or when your
app sends one of its records: before raising `LinkBeingChecked`, `Operation.start` and
`Request.queue` queue the kind's check again if its last one ended, or its queue never reached
QuBe Sync, more than `LinkCheck::RETRY_AFTER` (5 minutes) ago. A check QuBe Sync took but never
answered (its webhook lost) is failed (`error` `{"error_type" => "no_answer"}`), under its lock,
and queued again the same way once `LinkCheck::NO_ANSWER_AFTER` (an hour) has passed with no word,
counted from the later of the check's last change and the connection's (its last event, such as
`connected` or `resumed`), so time it was stalled or set up again doesn't count, and nothing is
revived while it isn't connected. A late answer to a check failed that way still settles its
links and is reported in `links_checked`.

It doesn't go on for ever. Counting a kind's checks since the last company file change and since
its last check that answered, once `LinkCheck::MAX_ATTEMPTS` (3) have failed (an error, a timeout,
a discard, an answer it can't trust, or no answer), or QuBe Sync has refused `MAX_ATTEMPTS` of its
queues for good (400, 404 or 422, `LinkCheck::LASTING_REFUSALS`; a refused queue is kept as
`failed` with `error` `{"error_type" => "refused", "status"}`, counted on its own, not as a failed
check; 401, 403, 408, 429 and 5xx pass, so they don't count), the kind's links still stale are kept as missing, as if not found,
reported in `links_checked`, and logged. An answer from the new file that comes later still finds
them: a missing link it has is current again, or held for review (and `confirm_link` makes it
current). `links_checked` runs inside the answer's row lock: if it raises, the answer is rolled
back and the job's retry settles, reports and queues the next batch again. The next company file change
starts the count again.

After each batch, `links_checked(qb_kind:, found:, relinked:, review:, missing:, stale_left:)` runs on
your class (by default it logs). `relinked` and `missing` are the links (`link.record` is your
record); `review` is `{ link:, record:, old_name:, new_name: }` for each link held for review;
`stale_left` is 0 once every check is done. Tell the customer what was found again, and ask about
the ones to review. Two things to watch:

- When most found ids of a kind are under review, the new file is a copy that has drifted a long
  way from the old one: warn the customer before they confirm links one by one.
- A missing transaction needs your user's review before it's sent again: a RefNumber is often
  blank or shared, so no name match will find it, and sending it adds it again.

A restored backup is the common case. Records edited after the backup are relinked in their
older state, so send again what changed since the backup; records created after it aren't
found and are added again when next sent, which is right for a restore.

Match records by name before adding them (a workflow such as `add_transaction` finds or asks
before it creates), and send past transactions only for a range your customer picks. QuBe Sync
fails the connection's waiting requests and cancels its live runs, each with its own webhook:
build that work again from your records after `connection.connected`, never resend it as it was.

A connection set up again is `pending`, so Connect sends it back through setup rather than making
another.

To react to these events, subclass `QubeRails::ConnectionEvents` and name it in
`config.connection_events`. Each hook you leave out logs, as the engine's own class does:

```ruby
module QuickbooksDesktop
  class ConnectionEvents < QubeRails::ConnectionEvents
    # QuickBooks is connected: start syncing.
    def connected(event)
      InitialImport.start(owner, connection)
    end

    # They chose "Cancel setup": offer to set it up again.
    def setup_cancelled(event)
      log_event(event)
    end

    # connection.stall_reason: "not_checking_in" (turn on the QuickBooks computer and check the
    # Web Connector runs) or "quickbooks_unavailable" (open QuickBooks with the company file).
    def stalled(event)
      AccountMailer.quickbooks_stalled(owner, connection).deliver_later
    end

    def resumed(event)
      log_event(event)
    end

    # Its QuickBooks links are stale until they're checked: set your own ids aside too, and ask
    # them to finish the setup.
    def company_file_changed(event)
      AccountMailer.quickbooks_finish_setup(owner, connection).deliver_later
    end

    # A batch of its stale links was looked up on the new file; stale_left is 0 once all are.
    def links_checked(qb_kind:, found:, relinked:, review:, missing:, stale_left:)
      AccountMailer.quickbooks_links_checked(owner, connection, qb_kind, review, missing).deliver_later
    end
  end
end
```

### QuickBooks ids

Every ListID and TxnID your app learns is kept against its connection and its list family.
QuickBooks gives out ListIDs from one counter per family, so an id is unique only within its
family of one company file (verified on QuickBooks Enterprise 24.0): customers, vendors,
employees and other names share one, every item type shares another, each other list (accounts,
classes, terms...) has its own, and the same counter value turns up in several families.
TxnIDs are kept per transaction type. Pass `name:` (a list record's FullName, a transaction's
RefNumber): after a company file change a found id is kept only when it still has that name.
Only current links are read; stale, missing, under-review and deleted ones aren't.

```ruby
connection.link(customer, qb_kind: :customer, qb_id: list_id, edit_sequence: "171", name: "Riverbend Electric")
connection.qb_id_for(customer, qb_kind: :customer)        # => "80000001-1738310400", or nil
connection.qb_guid_for(invoice, qb_kind: :invoice)        # => "{3F2504E0-4F89-11D3-9A0C-0305E82C3301}", or nil
connection.find_linked(list_id, qb_kind: :customer)       # => your Customer, or nil
connection.find_linked(entity_ref_list_id)                # any family; raises if the id is in several
connection.quickbooks_record(list_id, qb_kind: :item)     # => the row, with qb_kind, edit_sequence and name
```

A record has one id per `qb_kind` on a connection; linking it again replaces it. One contact can be
linked as a customer and as a vendor (two QuickBooks names, two ids). An id already linked in
that family to another of your records moves to this one, and that's logged; linked again with
another kind of the same family (an item converted from service to non-inventory), the row's
kind changes. `qb_id_for` finds an item linked as `item_service` when asked for `item` or
`item_non_inventory`, but never hands out a customer's id as a vendor's.

An add's link also keeps its `external_guid`. QuBe Sync stamps every add with a fresh GUID
unless the params carry one, and QuickBooks echoes it on the record it added (the ending's
`output.record.external_guid`). `link_added` stores it with the TxnID, and `qb_guid_for` reads
it back. `resolve_transaction` takes it to tell transactions apart: QuickBooks doesn't keep
reference numbers unique, and time entries have none. So don't make or store a GUID yourself, and
don't send `external_guid` on an add. Like the id, it's kept per connection and kind. Linked again
with another id and no `external_guid:`, the row drops the old one.

In a later run's input, an operation's `transaction_keys(record, qb_kind:)` gives both, as
`resolve_transaction` (or an update) takes them: `{ txn_id:, external_guid: }`, leaving out
whichever isn't kept.

```ruby
def input
  { query: { operation: "time_tracking.query", params: { entity_filter: { list_id: worker_list_id } } },
    **transaction_keys(record, qb_kind: :time_tracking) }
end
```

## Writing an operation

One class per way your app starts a workflow, listed in `config.operations` by its `SLUG`:

```ruby
# app/services/quickbooks_desktop/create_invoice.rb
module QuickbooksDesktop
  class CreateInvoice < QubeRails::Operation
    WORKFLOW = "add_transaction"
    SLUG = "create_invoice"

    # Optional: your record, by the id its run keeps. Leave it out and the run finds the record
    # by its type; write it to load what the input reads.
    def self.find_record(id)
      Invoice.includes(lines: :item).find_by(id: id)
    end

    # The run's input, from the record. without_nils leaves out a field your record doesn't have
    # yet rather than sending it as null.
    def input
      without_nils({
        operation: "invoice.create",
        params: {
          # Its ListID on this connection when it's linked, otherwise its name.
          customer_ref: quickbooks_ref(record.customer, qb_kind: :customer, name: record.customer&.name),
          ref_number: record.number,
          invoice_line_add: record.lines.map { |line|
            { item_ref: quickbooks_ref(line.item, qb_kind: :item, name: line.item&.name), amount: line.total&.to_f }
          }
        }
      })
    end

    # Which of your records each QuickBooks record links to, by where the input named it.
    def linked_record(path, _entry)
      if path == "customer_ref"
        record.customer
      elsif (line = path[/\Ainvoice_line_add\.(\d+)\.item_ref\z/, 1])
        record.lines[line.to_i]&.item
      end
    end

    # How the run ended: event.outcome says which, and event.output has that outcome's own keys
    # (add_transaction's added: record and links). Keep the QuickBooks ids on the connection.
    def ended(event)
      # Every record the add named, by the input's path (output.refs), linked so the next run
      # refers to it by id. A cancelled ending carries the ones settled before it stopped.
      link_references(event) { |path, entry| linked_record(path, entry) }
      return unless event.outcome == "added"

      # Its TxnID, EditSequence and RefNumber, and the external_guid the run stamped the add
      # with (output.record), kept on the connection. Send no external_guid of your own.
      link_added(event, qb_kind: :invoice)
      record.update!(status: "sent")
    end

    # A run that failed, or that your app cancelled.
    def failed(event)
      record.update!(status: "failed")
    end

    # What a running workflow sends along, taken once per delivery_id: add_transaction's
    # "records" (what each pass settled, linked as it comes, before the ending), a sync's pages.
    def notification(event)
      link_references(event) { |path, entry| linked_record(path, entry) } if event.name == "records"
      log_event(event)
    end

  end
end
```

```ruby
run = QuickbooksDesktop::CreateInvoice.start(invoice, connection)
```

`start` takes a connection QuBe Sync has made (it raises `QubeRails::NotConnected` for one with
no `qube_id`). It writes the run's row first, with a new reference and state `starting`, since a
webhook can come before it returns; starts the run with that reference as the idempotency key and
`QUBE_WEBHOOK_URL/runs/<run id>` as its webhook URL; keeps QuBe Sync's `qube_run_id`, `state`,
`run_url` and `cancel_url`; and returns the row. The row keeps the input it sent.

A start can fail two ways, and they're handled differently:

- **Refused** (QuBe Sync answered 4xx: bad input, a workflow that isn't published) or an input that
  raised: nothing was started. The row is marked `failed` and the error raised; start again.
- **Not realtime**: workflows run on realtime connections (and simulated ones). On a row whose
  `connection_type` is `standard`, `start` raises `QubeRails::RealtimeRequired` before writing a
  run or calling QuBe Sync. When QuBe Sync refuses the start for it anyway (a `422` whose
  `errors.code` is `realtime_required`: the connection was downgraded in the dashboard), the row
  is kept as `realtime_required`, not `failed`, with `error` `{"code", "detail"}`, and
  `RealtimeRequired` is raised with the detail. QuBe Sync stores nothing for that refusal, the
  `Idempotency-Key` included, so once the customer upgrades the connection from its page in the
  QuBe Sync dashboard, `run.retry_start!` (or `start` again, which returns that run) starts it with
  the same reference.
- **No answer** (a timeout, a 5xx, a dropped connection): the run may have started. The row stays
  `starting`, with its reference and input, and the error is raised. Send it again with
  `run.retry_start!` (or `QuickbooksDesktop::CreateInvoice.retry_start(run)`), never with a new
  `start`: a new reference would start a second run, and a second invoice.

While the record's last run of the operation on that connection hasn't ended, `start` starts
nothing new: it returns that run (`run.reused?` is true), sending its start again first when
QuBe Sync hasn't confirmed it, with the same reference and the input it was started with. The
reference is the `Idempotency-Key`, so QuBe Sync answers a repeat with the run it already started,
and a double click never adds the invoice twice. A new reference is made only once the last run
has ended. The check and the new row (with its input) are made under the connection row's lock.

`retry_start!` resends the same reference as the `Idempotency-Key`, with the same workflow, input
and webhook URL. QuBe Sync keys a start by its app and that key, and fingerprints the call
(method, path, query and JSON body). The same key with the same call answers `201` with the run
the first call started, as it is now, plus `Idempotent-Replayed: true`, and starts nothing; the
same key with a different call is a `422`; a refused call (`400`, `403`, `404`, `422`) stores no
key, so retrying it runs the checks again. A key lives as long as its run: finished runs are
purged 60 days after they end. `retry_start!` returns a run that already has its `qube_run_id`
as it is, and refuses one that `failed`; one that's `realtime_required` it sends again, unless its
connection's row still says `standard` (it raises `RealtimeRequired` without calling QuBe Sync). (The gem's client also resends a start that got no
answer twice itself, within 60 seconds, with the same key.)

### Declared operations

An operation whose input is built from its record can declare it in an `input` block instead
of writing an `input` method and its handlers. The engine builds the input and applies each ending:

```ruby
module QuickbooksDesktop
  class CreateInvoice < QubeRails::Operation
    workflow :add_transaction # WORKFLOW, and SLUG "create_invoice" from the class's name
    sends "invoice.create"     # the input's operation; the input block is its params
    model Invoice, includes: { lines: :item } # how a run finds its record again
    adds_to_quickbooks

    input do
      field :ref_number, from: :number
      field :txn_date, from: :issued_at, as: :date
      field :memo, method: :memo
      ref :customer_ref, to: :customer, qb_kind: :customer, name: :name, required: true
      each :invoice_line_add, from: :lines do
        field :amount, from: :total, as: :number
        field(:other1) { |line| "line #{line.position}" }
        ref :item_ref, to: :item, qb_kind: :item, name: :name
      end
      adds :customer, from: :customer, add: { name: :name, email: :email }
    end

    on :added, link: :invoice, update: { ref_number: "output.record.ref_number" }, call: :mark_sent

    def self.records_for(account)
      account.invoices
    end

    def memo
      "Thanks, #{record.customer&.name}"
    end

    def mark_sent(_event)
      record.update!(status: "sent")
    end
  end
end
```

- `sends` names the QuickBooks operation, for a workflow that takes one with its body
  (`add_transaction`): the input is `{ operation:, params: }`, and the input block's paths are the
  body's. Without `sends` they're the input's, and `within :update do ... end` nests them.
- `field path, from:` reads a dotted path through the record, past a missing association, and
  `as:` converts it (`:string`, `:number`, `:integer`, `:date`). `method:` calls one of the
  operation's methods instead, and a block computes it on the operation; inside an `each`, both
  are given the row. `set path, value` sends a constant.
- `ref` is `quickbooks_ref`: the record's ListID on the run's connection, else its name.
  `qb_kind:` is the QuickBooks kind the link is kept under: a type (`customer`,
  `item_service`), or a family that matches the one linked type in it (`item`).
  `required: true` raises `MissingReference` before anything is sent. `linked: true` is for a
  record that must already be in QuickBooks, such as an item your app imports from it: it sends
  only the ListID, and raises `MissingReference` while the record isn't linked, so the run never
  adds or guesses one by name. `qb_id` and `qb_guid` send a record's linked id or GUID.
- `each` maps a has-many, its paths relative to the row. `root: :record` reads from the record.
- `adds` asks the run to add a record QuickBooks has none of by its name, until it's linked.
  `adds method: :name` calls one of the operation's methods instead, for adds the record's own
  fields can't describe: it returns an array of `{ kind:, add:, fields: }`, or nil for none.
- The input leaves out nils.
- Names, kinds and outcomes take a symbol or a string. A dotted path (`from: "contract.name"`,
  `update: { ref_number: "output.record.ref_number" }`) stays a string.
- Every `ref` is linked back: a `records` notification or an ending that names its path links
  the QuickBooks record to yours.
- `on outcome` is what the ending does: `link:` the `qb_kind` an add's TxnID is linked under
  (`link_added`), or `{ qb_kind:, qb_id:, edit_sequence: }` from the event's paths; then `update:`
  the record's columns, each from the event's path (or `{ from:, as: }`, or `{ method: :name }`
  given the event); then `call:` the operation's methods, given the event. A subclass's `on` for
  an outcome replaces its parent's whole, `update:` included.

Two operations that map the same way can share a `QubeRails::Mapping` subclass, declared with
the same verbs: `input InvoiceMapping`. The operation can still write an `input` method or a
handler itself, and call `super` for the declared one.

### Starting from a page

The engine's start route needs no controller of yours. Give the operation `records_for`, and
`adds_to_quickbooks` if it adds its record:

```ruby
class CreateInvoice < QubeRails::Operation
  SLUG = "create_invoice"
  adds_to_quickbooks # refuse a start once the invoice is in QuickBooks on that company file

  # The id comes from the URL: the engine finds it only among the signed-in account's records.
  def self.records_for(account)
    account.invoices
  end
end
```

```erb
<%= render "qube_rails/error" %>
<% if QubeRails::SyncStatus.latest(@invoice, operation: "create_invoice").offer_start? %>
  <%= button_to "Send to QuickBooks", qube_rails.start_operation_path(operation: "create_invoice", id: @invoice) %>
<% end %>
<%= render "qube_rails/run_status", record: @invoice, operation: "create_invoice" %>
```

Render the run status with the button: `offer_start?` shows the button only when a start makes sense: not sent, done, or failed or
cancelled with no link on the connection (`retry?`). Never while a run is sending or waiting on an
answer, nor once the record is in QuickBooks, nor after a `realtime_required` refusal, where the
run status offers its own Try again.

`POST operations/:operation/:id` (`start_operation_path`) does this:

1. It looks the slug up in `config.operations` only, never as a constant; an unknown slug, or a
   plain request's, answers 404.
2. It finds the record with `find_for_start(account, id)`, which is
   `records_for(account).find(id)` unless the operation writes its own, given the signed-in
   account (`current_account`). An unwritten `records_for` raises `NotImplementedError`, so an
   operation without one never starts from a URL (`find_record` is never used for this).
3. It picks the connection among the signed-in account's (`current_account`) only: its one
   connected company file, or the connected one `connection_id` names. With none connected, it
   says to connect first. With several, and no `connection_id`, it asks which.
4. For an `adds_to_quickbooks` operation, it refuses a record already in QuickBooks on that
   connection (`sync_status(...).in_quickbooks?`).
5. It calls `start`, so a second click gets the same run back, and redirects (303) back to the
   page (fallback `/`).

Each refusal is a message in `flash[:qube_rails_error]`, which `qube_rails/error` (or any of the
engine's partials) shows once. That covers no connection or several, already added,
`MissingReference`, `RealtimeRequired`, `LinkBeingChecked`, `LinkNeedsReview`,
`OldFileWorkPending`, a 4xx from QuBe Sync, and no answer. The wording is I18n's
`qube_rails.start.*`. A 5xx QuBe Sync answers is raised. A start that got no answer stays
`starting`, and the run status partial's retry sends it again. An app's own controllers keep
working; this route is extra.

A `QubeRails::Run` keeps `operation`, `record`, `connection`, `reference`, `revision`, `state`,
`outcome`, `error`, `cancel_reason`, `ended_at`, and the open `question` and its `links`. Each event is applied under the run row's
lock: one whose reference isn't the run's, or whose `connection_id` isn't its connection's, is
skipped and logged; a notification is taken once; anything else only when its revision is newer
than the last applied. Handlers see `record`, `run` and `connection`. A handler you don't write
logs.

### Saving a sync

A `pull_changes` run sends pages of QuickBooks records, then the ones deleted. Include
`QubeRails::Sync` and the engine keeps the rules for saving them; you write what's your app's:

```ruby
# app/services/quickbooks_desktop/sync_customers.rb
module QuickbooksDesktop
  class SyncCustomers < QubeRails::Operation
    include QubeRails::Sync
    workflow :pull_changes

    # Optional: your records of this kind under its QuickBooks name. The one no link holds (made
    # before QuBe Sync) is adopted; else a new one is built from this scope.
    def same_name(qb_kind, qb_data)
      record.customers.where(name: qb_data["full_name"])
    end

    # Required: fill the record from qb_data. The engine saves and links it. :skip skips it.
    def import(qb_kind, qb_data, customer)
      customer.assign_attributes(name: qb_data["full_name"], email: qb_data["email"])
    end

    # Optional: what a deletion means. The link is already marked deleted. :skip undoes it.
    def deleted(qb_kind, customer)
      customer.update!(active: false)
    end
  end
end
```

- **A page** (`data.kind`, `data.records`): each record goes through `import_one(qb_kind, qb_data)`.
  Your record is the one linked to its ListID (or TxnID) on this connection, else the one record in
  `same_name` no link holds (linked on another connection, or current here, counts as held), else
  `same_name.new`. Each company file keeps records of its own. Without `same_name`, `import` gets
  nil for an unlinked record and returns a new one to save. Only `:skip` skips a record (`false`,
  what an assignment can return, saves it). A ListID twice in a page is taken once, as its last.
- **Older data is skipped**: its `TimeModified` is before the one saved (a tie is saved), or before
  the record's deletion. So are records whose link waits for its check or your review after a
  company file change, and their deletions. A link the check found missing takes any data.
- **A deletion** (`data.lists`, `data.transactions`, each by its `type`): `delete_one(qb_kind, gone)`
  marks the link deleted (`deleted_at`, the entry's `time_deleted`) and drops your record from it,
  or keeps a bare mark when nothing was linked yet. Data modified before it is skipped from then on;
  data modified after it (the same ListID back, which QuickBooks doesn't do) links again.
- **Deleted and re-added in one sync**: QuickBooks gives the re-added record a new ListID, and its
  page made a new record (the twin). The deletion gives the old record the twin's values and link,
  and destroys the twin: one linked on this connection since the run started, of the same kind,
  same model and same name, and created since then (a model without `created_at` never has a
  twin). If the twin can't go (something refers to it), both stay, logged.
- **An old company file's run** saves nothing. While any of the connection's links wait for
  their check or your review, or when one of the run's records failed to import, `ended` deletes
  the sync mark, so the next sync starts over (`last_synced_at` is nil). Every `pull_changes`
  operation on a connection shares that mark.

Each record is its own transaction (a savepoint inside the run's lock). One that fails (a
validation, your `import` raising) is logged and counted on the run (`import_failures`), and the
page's others are saved. Without a sync run (a
`stream_query`, say), call the same pieces on the connection:

```ruby
connection.import_record("customer", qb_data, same_name: account.customers.where(name: qb_data["full_name"])) do |customer|
  customer.email = qb_data["email"]
end                                                     # => the record, or nil when skipped
connection.delete_record("customer", gone, since: started_at) { |customer| customer.update!(active: false) }
```

`TimeModified` is QuickBooks' wall-clock time with a fixed offset, so in the hour after the clocks
go back an edit can be stamped before an older one, and is skipped until the record changes again.

## Plain requests

A workflow is the default: it finds or makes the records an invoice names, checks QuickBooks
before resending after a lost answer, and asks your user when something needs a choice. Use a
plain request (one v2 operation, `QubeSync::Client#queue`) for a one-off query, or a write your
app settles itself: you handle each answer, error and lost answer.

```ruby
# app/services/quickbooks_desktop/find_customer.rb
module QuickbooksDesktop
  class FindCustomer < QubeRails::Request
    OPERATION = "customer.query" # a v2 operation id
    SLUG = "find_customer"

    def params
      { full_name: record.name }
    end

    # Each answered page: event.response_json["data"], event.page.
    def answered(event)
      found = Array(event.response_json["data"]).first
      connection.link(record, qb_kind: :customer, qb_id: found["list_id"], name: found["full_name"]) if found
    end

    # Every page 1..N is in. Optional.
    def done; end

    # error or discarded: show event.error["user_message"].
    def failed(event); end

    # QuBe Sync keeps trying (QuickBooks closed, a dialog open, another company file open). Show
    # event.error["user_message"]. Never resend. Default: logs.
    def retrying(event); end

    # The answer never came back: QuickBooks may have applied it. Default: failed(event). A query
    # can be queued again; check a write before resending it.
    def timed_out(event); end
  end
end
```

List it in `config.operations` with your operations (`"find_customer" =>
"QuickbooksDesktop::FindCustomer"`), and queue it:

```ruby
row = QuickbooksDesktop::FindCustomer.queue(customer, connection) # a QubeRails::QueuedRequest
```

`queue` works as `start` does: under the connection row's lock, a request for the same record,
slug and connection that hasn't ended is returned (`row.reused?`) rather than queued again, sent
again first, with the same params and `Idempotency-Key`, when QuBe Sync never confirmed it (no
`qube_id`). A new request, with a new key, is made only once the last has ended. The key is the
row's `reference`, saved before the call. A refusal (a 4xx but 409) marks the row `failed` and
raises; a timeout, a 5xx or a 409 leaves it `queued` and raises: queue again, or call
`row.retry_queue!`. `params` that raise mark the row `failed` before anything is sent. `find_record`
works as an operation's.

The request's webhook URL is `QUBE_WEBHOOK_URL/requests/<row id>`. Each delivery is taken once,
by `page_request_id` and `state` (in `qube_request_deliveries`, written in the handler's
transaction), under the row's lock. An event whose `id` isn't the row's `qube_id` is skipped and
logged (request webhooks carry no connection id; before the queue's answer is saved, the first
event's `id` is kept). Pages can come in any order: `done` is called once, when every page from 1
to the one whose `iteration_state` is `done` is in (`not_applicable` is one page). A `retryable`
isn't final, and one that arrives after its page's answer is skipped.

A `QubeRails::QueuedRequest` keeps `operation`, `record`, `connection`, `reference`, `qube_id`,
`params`, `state` (`queued`, `retryable`, `response_received`, `error`, `timed_out`, `discarded`,
or `failed` for a refused queue), `error` (the webhook's), `pages_answered`, `last_page` and
`ended_at` (`ended?`, `done?`). It never keeps a response body: your handler stores what it needs.
A delivery whose handler raises rolls back with it, so the job's retry runs it again.

## Typed workflow starts

```sh
bin/rails g qube_rails:workflows            # app/qube/qube_workflows.rb and sig/qube_workflows.rbs
bin/rails g qube_rails:workflows --check    # in CI: exits 1 when the file is out of date
```

The generator fetches your app's workflow input types from QuBe Sync with `config.api_key` and
writes `QubeWorkflows` (autoloaded from `app/qube`): a module per workflow, with a start method
and an input method per branch of its input, whose operation bodies have the types and field docs
of the qube_sync gem's operation methods. Check both files in, and run it again when a workflow is
published. An operation's `input` can return the workflow's input method:

```ruby
def input
  QubeWorkflows::AddTransaction.invoice_input(without_nils({
    customer_ref: quickbooks_ref(record.customer, qb_kind: :customer, name: record.customer&.name),
    ref_number: record.number
  }))
end
```

It's still a Hash (the method leaves out nil inputs); its RBS type is
`QubeWorkflows::AddTransaction::invoice_input`. Outside an operation,
`QubeWorkflows.add_transaction.invoice(connection, params, reference:, webhook_url:)` starts a
run on `QubeRails.client` directly (a `QubeRails::Connection` or its `qube_id`), without a run row.
QuBe Sync still checks every start: a field the operation doesn't take is a 422 naming it
(`{"path": "input.params", "message": "unknown parameter: \"customer_rf\""}`).

- `--drafts` types each workflow's draft where it has one; `--check` fetches with whatever the file
  was generated with.
- `--check` exits 1 when the served digest isn't the file's (naming the workflows that changed) or
  QuBe Sync refuses the key, and warns and exits 0 when QuBe Sync can't be reached or answers 5xx.
- It needs the qube_sync gem (Ruby 3.3): an app on the kit's inline backend can't run it.

## Run status

The engine keeps every ending on the run row before your handler runs, under the same lock:
`state`, `outcome`, a failure's `error` (as the event carried it: `{code, type, message,
quickbooks_message, hint}`, where `code` is QuickBooks' status code and `type` a stable name to
branch on; a run from before QuBe Sync sent that object keeps its sentence, or its code, message and
detail), a cancel's `cancel_reason`, and `ended_at`. Every event's `headline`, one plain sentence
for a person ("Added the transaction to QuickBooks as TxnID 1F2-1."), is kept as `run.headline`:
show it, never parse it. Branch on `event`, `outcome`, `output` and `error`. So a run's result is there
whether or not your `ended` and `failed` handlers write anything; those are for your own records.
`run.ended?`, `run.failed?` and `run.cancelled?` say which (a run that completed on a
`cancelled` outcome, where your app chose to stop, counts as cancelled), and `run.summary_text`
says it in a sentence for your user: "Added to QuickBooks", "Done", "Done, but some didn't go
through" (an outcome such as `push_records`' `pushed_with_errors`: `run.with_errors?`), "Couldn't sync",
"Cancelled", "Needs your answer", "Sending to QuickBooks", "Still waiting for QuickBooks"
or "Syncing with QuickBooks" (the words are I18n's: see [Wording and translations](#wording-and-translations)). `run.reason_text` says why it failed or was cancelled, as a sentence (the error's message, or
the reason your app gave), and nil otherwise; `run.error_detail` is the error's `hint`, what
usually fixes it.

A run's links work only while they apply: `links.cancel` until it ends (the row's `cancel_url` is
cleared then), and `links.decisions` and `links.search` while it asks (the row's `links`, cleared
when it stops asking; `search` only when the question has a record field). Read them from the row,
and expect nil.

A start refused as `realtime_required` reads QuBe Sync's detail (how to upgrade the connection)
as its summary, has sync status `:failed`, and gets the same "Try sending again" button, for once
the connection is upgraded.

A start QuBe Sync hasn't confirmed for a minute (`run.unconfirmed?`: still `starting`, after a
start that got no answer) reads "Still waiting for QuickBooks", and the partial offers a "Try
sending again" button. It posts to `POST qube/runs/:id/retry_start`, behind your sign-in and
CSRF, which runs the same `authorize_question` policy as the questions (404 otherwise), answers
409 for a run that isn't `starting` (or `realtime_required`), calls `run.retry_start!` (same reference, so a start that did
land answers with its run) and redirects back with 303.

Show the latest run's on the record's page:

```erb
<%= render "qube_rails/run_status", record: @invoice, operation: "create_invoice" %>
```

Its locals are `record` and `operation`. It shows the summary (`.qube-run-summary`, inside
`.qube-run-status.qube-run-<state>`, plus `.qube-run-with-errors` for an ending with errors), for a
failure its message (`.qube-run-reason`) and hint (`.qube-run-error-detail`), for an ended run with
no reason its headline (`.qube-run-headline`), and nothing for a record with no runs. Its pieces are
`qube_rails/run_status/*`: see [Styling](#styling) to restyle or replace any of them.

## Sync status

Where one of your records stands with QuickBooks, per connection and operation, worked out from
the engine's own rows (the record's runs in `qube_runs`, its link in `qube_quickbooks_records`)
and never stored, so your tables need no status column:

```ruby
status = connection.sync_status(invoice, operation: "create_invoice")
status.status       # :not_sent, :sending, :needs_answer, :in_quickbooks, :done, :failed or :cancelled
status.qb_id        # its QuickBooks id on this connection, when it's linked
status.error        # a failed run's error
status.retry?       # whether starting again makes sense (failed or cancelled, and not linked)
status.offer_start? # whether the page shows its start button (not sent, done, or retry? unless realtime_required)
status.unconfirmed? # a start QuBe Sync hasn't confirmed: run.retry_start!
status.summary_text # "In QuickBooks", "Needs your answer", "Couldn't sync"
status.run&.reason_text # why it failed or was cancelled, as a sentence, or nil
```

Per connection, since an invoice can be in one company file and not another.
`QubeRails::SyncStatus.latest(record, operation:)` reads it on the connection the latest run went
out on, for a page that doesn't say which.

When the run and the link disagree, the newest word wins:
1. a latest run that hasn't ended: `:sending` (an unconfirmed start too) or `:needs_answer`; a
   start refused as `realtime_required` is `:failed`;
2. a latest run that failed or was cancelled after the link was made, or with no link:
   `:failed` or `:cancelled`;
3. a link: `:in_quickbooks`, always with its `qb_id`;
4. a latest run that completed and linked nothing (an operation that doesn't link its record):
   `:done`, which a new start may follow;
5. otherwise `:not_sent`.

For list pages and filters, the connection has scopes over a model or relation of yours, one query
each (an `EXISTS` on the engine's indexes, by your primary key as text):

```ruby
connection.not_in_quickbooks(account.invoices)
connection.in_quickbooks(Invoice)
connection.needing_answer(Invoice, operation: "create_invoice")
connection.sending(Invoice, operation: "create_invoice")
```

The `qube_rails/run_status` partial shows it (`data-qube-sync-status`, `qube-sync-<status>`),
with `connection:` when the page is about one company file.

## The page updates itself

When a run's event changes it (a question, an ending), the engine tells the record's pages to
refresh, in an app with turbo-rails 2 (Turbo 8) and Action Cable: the partials subscribe with
`turbo_stream_from(record, :qube_rails)`, and the job calls `Turbo::StreamsChannel.broadcast_refresh_to`,
then once more 5 seconds later (`QubeRails::RefreshJob`, on `config.queue`), for a page that was
still loading the first time (the redirect after a start, when the question comes at once).
Without turbo-rails, nothing is sent, and a reload shows it.

A run QuBe Sync confirmed that has had no news for 10 minutes, running or waiting on a question
this app never received, may have lost a webhook (the app was down longer than QuBe Sync's
retries). The partial then offers "Check for updates", which asks QuBe Sync to send the
run's latest event again (`client.redeliver_run`); it comes back through the webhook route, and
one already applied is skipped by its revision.

While the connection a record waits on is stalled (`connection.stalled`, kept on the row as
`status` and `stall_reason`), a status waiting on QuickBooks (`:sending`) reads "Waiting for
QuickBooks" with a warning dot, says why and what to do (`qube_rails/run_status/_stall`: the Web
Connector isn't checking in, or it can't open QuickBooks), and offers no "Check for updates": the
cause is known. A question waiting on your user isn't affected. When the connection stalls or
resumes, the engine tells the pages of the records with a run still going on it to refresh (by the
runs' connection index, at most 200), so the status changes without a reload.

An answer or a start retry that can't go through (the question changed, the start was confirmed
meanwhile) goes back to the page with the reason in `flash[:qube_rails_error]`, which the partials
show once, so it shows under Turbo too. When QuBe Sync says the question was answered or asked
again since (409, or a 400 such as `not_awaiting_input`), the question is forgotten and the run reads
as running ("Syncing with QuickBooks") until its next webhook. An answer QuBe Sync refuses (422)
goes back in `flash[:qube_rails_refusal]` (`token`, `choice`, `message`, `values`): the question
partial shows the message inside the question, refills that choice's text, number, select and
checkbox fields with what was typed (not a search's pick or a rows field; nothing when it's over
1,000 characters, for a cookie session), and marks them `aria-invalid`, described by the message.

## Questions

When a run asks your user something, `Operation#question` keeps it on the run. Show it on the
record's page:

```erb
<%= render "qube_rails/question", record: @invoice, operation: "create_invoice" %>
```

Its locals are `record` and `operation` (the slug). It shows the open question of that record's
latest run of that operation, and nothing when that run isn't asking. Each choice is a form
posting to the run's question route with your CSRF token, and a record field's box searches
through your app, so the API key never reaches the browser. Its search boxes and rows fields need
the behaviour script (`qube_rails_assets` in your layout). Its pieces are `qube_rails/question/*`:
see [Styling](#styling) to restyle or replace any of them.

A rows field (`add_transaction`'s one question for every record QuickBooks doesn't have) shows as a
block per record, never a table and never scrolling sideways: the record's name, its choice (an enum
column of up to three options, such as create or use, as a segmented control), then only the fields
its answers so far call for (each column shown while its `when` holds), stacked in a grid, a search
per record column (sent with the row). "Set all to:" sets that choice on every record, and "Use for
all N" under a filled search or select copies it to the other records that ask it and are still
empty. A rows field needs the behaviour script: without it the field and its submit stay hidden and
a `<noscript>` line says answering needs JavaScript (`question.needs_script`); cancel still works.
With more than one record it asks one at a time, and the form's button row reads, from the right:
the submit (on the last record) or Next, Back, and the step count ("2 of 3"), with cancel at the
row's left. Next is never disabled: pressing it with something missing shows what. "Set all to:"
is hidden. The other records stay in the form, hidden, so it's still one answer. Its answer
is `{"records": {row key => {column => value}}}`: each row's `key`, the columns
that row asks (`rows[].columns`), a number column as a number and a boolean one as `true` or `false`.

An answer QuBe Sync can't take (422) shows its reason; one it says has changed (409, or any 400)
goes back to the page with a message; the run's next webhook says what came of it.

## Styling

The partials render plain, semantic HTML with `qube-` classes. Make them match your app three ways,
from least to most work; [the storyboard](#the-storyboard) shows every screen at once while you do.

### 1. The stylesheet and its variables

```erb
<%# app/views/layouts/application.html.erb, in <head> %>
<%= qube_rails_assets stylesheet: true %>
```

`qube_rails_assets` writes the behaviour script's tag (`qube_rails/question.js`, deferred, with
your CSP nonce when you have one) and, with `stylesheet: true`, the opt-in stylesheet's
(`qube_rails.css`). Your asset pipeline serves both: Propshaft as it is, Sprockets through the
engine's precompile list. Without `stylesheet: true` nothing of ours styles your page.

Every rule in `qube_rails.css` is inside `:where()`, so it has no specificity, and inside the
`components` cascade layer. The file starts by declaring `@layer theme, base, components,
utilities;` (Tailwind's own order), so wherever it loads: any unlayered CSS of yours wins, utility
classes (`@layer utilities`) win, and a reset in `@layer base` doesn't strip it. It has no reset and
no global styles.

- **Tailwind v4** (preflight in `@layer base`): works as it is, in any load order; your
  `ui_classes` utilities override the engine's look.
- **Tailwind v3** (unlayered preflight) isn't supported with the engine's stylesheet: preflight's `*`, `button`, `input` and `[type=submit]`
  rules beat a layered stylesheet, so the engine's borders, button backgrounds and paddings are
  reset. Give every button and input piece classes (the example below does the main ones; add
  `pick`, `button_ghost`, `search_result` and `segment`), or move to v4.
- Bootstrap and other unlayered CSS: its element rules and classes win, as before.

Theme it with CSS variables on `:root` or any element around the screens:

```css
:root {
  --qube-accent: #4f46e5;      /* the primary button, focus rings, highlights; default: a calm blue */
  --qube-accent-text: #fff;    /* text on the accent */
  --qube-border: #e5e7eb;      /* hairlines; default: the text colour, faded */
  --qube-control-border: #d1d5db; /* inputs and secondary buttons */
  --qube-radius: 8px;          /* cards; controls take 2px less */
  --qube-gap: 16px;
  --qube-font: inherit;        /* default: the system font stack */
  --qube-font-size: 0.875rem;
  --qube-muted: #6b7280;
  --qube-error: #c2410c;
  --qube-success: #15803d;     /* the status dot once it's in QuickBooks */
  --qube-warning: #d97706;     /* the status dot while it needs an answer or waits on a stalled connection */
  --qube-surface: #fff;        /* cards, inputs, the matches; default: Canvas */
  --qube-max-width: 52rem;     /* the question card */
}
```

Light and dark follow your page's `color-scheme`: with `color-scheme: light dark` (or `dark`) on your
page, the accent and status colours take their dark-mode shades and the surfaces follow `Canvas`,
so `prefers-color-scheme` carries through. An app whose dark mode is a class should set
`color-scheme: dark` with it, or set the variables there.

Motion is short and only where it says something: a button gives way on press (`scale(0.97)`),
the search box's matches drop in from the input (150ms; they close at once, and moving through them
with the keyboard is instant), a rows field's field fades in as it starts to apply, what "Set all to"
or "Use for the other records too" fills flashes a tint (a record in a later step flashes as it comes
on show), a rows field's next record comes in from the side it's
stepped from (180ms, a few px), and a one-shot error fades in. All of it is transform and
opacity, on `cubic-bezier(0.23, 1, 0.32, 1)`; with `prefers-reduced-motion: reduce` the fades stay
and the movement goes. Hover effects apply only on devices with a fine pointer.

### 2. Class hooks

`config.ui_classes` adds your CSS framework's classes beside the `qube-` ones, by piece:

```ruby
# Tailwind
config.ui_classes = {
  button: "rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white hover:bg-indigo-500",
  button_secondary: "rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 ring-1 ring-inset ring-gray-300 hover:bg-gray-50",
  input: "rounded-md border border-gray-300 px-3 py-2 text-sm focus:border-indigo-600 focus:outline-none",
  select: "rounded-md border border-gray-300 px-3 py-2 text-sm",
  label: "text-sm font-medium text-gray-900",
  error: "rounded-md bg-red-50 px-3 py-2 text-sm text-red-700"
}
# Bootstrap (its form-check-input carries a top margin meant for .form-check; mt-0 lines it up)
config.ui_classes = {
  button: "btn btn-primary", button_secondary: "btn btn-outline-secondary", input: "form-control",
  select: "form-select", checkbox: "form-check-input mt-0", label: "form-label", error: "alert alert-danger"
}
```

Set `--qube-accent` to your primary colour too (Tailwind's indigo-600 is `#4f46e5`): the engine
uses it for what has no piece, such as a pick's "Use this one" link and the focus ring.

| Piece | Where |
| --- | --- |
| `question` | the question's `<section>` |
| `message`, `details` | its sentence, its label/value table |
| `choice` | each choice's `<form>` |
| `button`, `button_secondary`, `button_ghost` | the one primary button (the first offered record's "Use this one", a search's once a match is picked, else a form choice's submit, or a plain question's first choice; the retry button; a rows field's Next, made by the script), the secondary ones (the other offered records' "Use this one", a decline beside them, other exits, later forms, redeliver, Apply, a rows field's Back), and the ghosts: cancel (`button_ghost`; with none, no class of yours, so it keeps the engine's quiet look) |
| `picks`, `pick`, `pick_detail`, `pick_action` | the picks' list, each pick's option row (a button, never `button`; an offered record's row is a `div` whose only target is its "Use this one"), its detail, its "Use this one" (an offered record's is the submit button and also takes the `button` or `button_secondary` piece) |
| `choice_footer`, `choice_actions`, `choice_divider` | the exits' own row (with picks, or an exit with a description); a form choice's button row (cancel at its start, its submit at its end, with the exits when it's the question's one form); the "or" between picks and a form |
| `choice_detail`, `choice_description` | a choice's detail (in its button) and description |
| `field`, `label` | a field's wrapper and its label (and the rows field's) |
| `input`, `select`, `checkbox` | text, number and search inputs; selects; checkboxes |
| `search`, `search_results`, `search_result` | a search box's wrapper, its matches' container, each match (made by the script) |
| `rows`, `row`, `row_header`, `row_fields` | a rows field's list of records, each record, its name, its fields' grid |
| `segmented`, `segment` | a record's choice as a segmented control, each option |
| `use_for_all` | the "Use for the other N records too" button under a field |
| `status`, `summary`, `detail` | the run status, its sentence, a failure's detail |
| `stall` | why it waits on a stalled connection |
| `error` | a one-shot error |

Values are a String or an Array. An unknown piece raises when the initializer runs, naming these.

### 3. Overriding a piece

Each piece is a small partial. Put a file at the same path in your app and Rails renders yours;
everything else stays the engine's. The entry points `render "qube_rails/question", record:,
operation:` and `render "qube_rails/run_status", record:, operation:` don't change.

| Partial | Local | Renders |
| --- | --- | --- |
| `qube_rails/question/_question` | `question` | the section: error, message, details, choices |
| `qube_rails/question/_message`, `_details` | `question` | the sentence; the label/value rows |
| `qube_rails/question/_picks`, `_pick` | `question`; `question`, `choice` | the picks' list; one pick, a form posting `choice` (a record's title, lines and facts, or a search's picked match) |
| `qube_rails/question/_choice` | `question`, `choice` | a form or exit choice: a form posting `choice` and `data[...]` with your CSRF token |
| `qube_rails/question/_inline_search` | `question`, `choice` | a search's box under the offered records, with no submit |
| `qube_rails/question/_disclosure` | `question`, `choice` | a form behind "or <its label>…" (a name clash's rename) |
| `qube_rails/question/_footer` | `question` | the exits' row |
| `qube_rails/question/_field` | `field`, `control` | a field's wrapper and label around its control (HTML) |
| `qube_rails/question/fields/_text`, `_number`, `_boolean`, `_select`, `_search`, `_rows` | `field` | one field, by `field.type` |
| `qube_rails/question/rows/_row` | `rows`, `row` | one record: its name, its choice, its fields |
| `qube_rails/question/rows/_cell` | `cell` | one field of a record (shown while its `when` holds), or what it already has |
| `qube_rails/question/rows/_segmented` | `field` | a short enum as a segmented control (radios posted as `field.input_name`) |
| `qube_rails/run_status/_status` | `run_status` | the error, then the status: summary, detail, buttons |
| `qube_rails/run_status/_summary`, `_detail`, `_stall`, `_retry`, `_redeliver` | `run_status` | each part (`_stall` while its connection is stalled) |
| `qube_rails/_manage_connection` | `connection` | a connection's name and status, what to do while it's stalled (by `stall_reason`), then its "Set up QuickBooks again" (once QuBe Sync has made it) and, while it's set up, "Use a different company file" buttons |
| `qube_rails/_review_links` | `connection`, `label` (optional) | a connection's links under review, each with "Same record" and "Not the same" buttons; nothing when there are none |
| `qube_rails/_error` | `message`, `id` (optional) | a one-shot error; without `message:`, `flash[:qube_rails_error]` |

The locals are view-models, plain Ruby objects. Their fields are the contract, kept stable across
versions:

- `QubeRails::QuestionView`: `picks` (the offered records, a `PickedView` slot per search box, then
  the other rows), `searches` (search boxes under offered records), `alongside` (a decline with no
  row of its own, just under them), `forms`, `disclosed` (forms behind "or <its label>…"), `exits`
  (cancel last), `plain?`, `roles?` (the prompt says each choice's role), `matches?` (picks are
  offered records), `joined_form` (the one form whose button row holds the exits), `offered_count`,
  `divided?(choice, n)` (an "or" before form `n`), `mid_sentence(label)` (a label after "or"),
  `ui_text(key, **options)`
  (the engine's own word `question.<key>`, the one place the question's partials look new words up) (see "Choices" below), `message`, `details` (each `label`, `value`), `choices`, `token`,
  `action_url`, `search_url`, `error` (QuBe Sync's refusal, or nil), `prompt` (as QuBe Sync sent it).
- `QubeRails::ChoiceView`: `id`, `label`, `title`, `action`, `detail`, `lines`, `facts` (each a
  `FactView`: `label`, `value`), `row?` (it has any of those four), `detail_parts(text = detail)`,
  `description`, `fields`, `index`, `action_url`, `data` (hidden `data[...]` inputs its pick posts),
  `slot?` (a `PickedView`: the row a search box's picked match fills, hidden until then),
  `role` (QuBe Sync's: `pick`, `search`, `decline`, `cancel` or `answer`, one it doesn't know read as
  `answer`; nil when the prompt has none), `cancel?` (and `secondary?`, the same), `kind` (`:pick`,
  `:form` or `:exit`), `style` (its button's: `:primary`, `:secondary`, `:ghost`; for a pick nil, or
  an offered record's "Use this one"), `button_piece` (its `ui_classes` piece) and `waits_for_pick?`
  (a search's: its submit is hidden until a match is picked).
- `QubeRails::FieldView`: `name`, `input_name` (post your value under it), `dom_id`, `type` (`text`,
  `number`, `boolean`, `select`, `search` or `rows`), `label`, `required`, `options` (a select's,
  each `value` and `label`), `kind` (a search's record kind), `search_url`, `search_field`, `row_key`,
  `when`, `rows` (a `RowsView`), `disabled`, `value` (what it starts at: a column's `default`, else
  nil), `partial`, `placeholder`, and `labelled?`, `inline?` (a search box under offered records:
  not required, "Search QuickBooks…"), `cell?` (a rows field's) and
  `segmented?` (a cell's enum of up to three options).
- `QubeRails::RowsView`: `name`, `label` (blank: no heading), `input_name`, `search_url`, `columns` (FieldViews), `rows`,
  `set_all` (the column "Set all to:" sets, or nil).
  `QubeRails::RowView`: `key`, `label`, `detail`, `values`, `values_json`, `index`, `cells` (the
  columns it asks or already has a value for), `segmented_cells`, `field_cells`.
  `QubeRails::CellView`: `column`, `label`, `field` (nil for a value the row already has), `preset`
  (that value, read-only), `when`, `when_json`, `hidden?`, `required` (the column's; a hidden field
  isn't required until shown), `segmented?`.
- `QubeRails::RunStatusView`: `status` (`:not_sent`, `:sending`, `:needs_answer`, `:in_quickbooks`,
  `:done`, `:failed`, `:cancelled`), `state` (the run's), `summary` (a few words, for the pill), `reason` (why it failed or was cancelled, a sentence), `detail`, `quiet_text`,
  `retry_url` and `redeliver_url` (nil when the button doesn't apply; post to them), `error`,
  `stall` (the stalled connection's reason as a Symbol, such as `:not_checking_in` or
  `:quickbooks_unavailable`, while a `:sending` status waits on it; else nil), `stall_text`,
  `visible?`, `css_class` (with `qube-connection-stalled` then; the element also gets
  `data-qube-stall="<reason>"`). `RunStatusView.from_sync(sync, urls, error:, connection:)` takes the
  connection the page is about (the partial's `connection:` local), else the latest run's.

Choices show by the `role` QuBe Sync gives each (`prompt.choices[].role`). The records it offers
(`pick`) are option rows, with no heading (the question's message says what they are), each ending in a
"Use this one" button: the first is the screen's one filled button, the rest secondary. A choice
about one record can say what it is as a row: `title` in place of its label, `action` as its
button, and `lines` and `facts` (label and value side by side) in place of `detail`.

Offered records, a decline and a search show at once. Beside a `decline` the records weigh the same
as it: every record's button and the decline are secondary. A decline that says what it is as a row
(a near match's "Riverbend · new customer in QuickBooks · Add as new") is a row among the records;
any other ("None of these") is a button just under them (`question.alongside`). A `search` is its
box alone under them (`question.searches`), "Search QuickBooks…" (its label is for screen readers),
not required. Picking a match there answers nothing: the match shows as a row like the offered
ones, after them and before a decline's row, its "Use this one" focused, and the box empties for
another search; a second pick replaces the row. The page renders that row hidden and empty (a
`PickedView` in `question.picks`, posting the search's choice and the match as its field), and the
script fills it. `cancel` sits alone in the footer row below, as a ghost. Without the script the
search can't work, so the page shows the offered records, the decline and cancel, as forms that
post.

With nothing offered, the search is a section of its own, as a form, the exits in its button row.
Its submit ("Use this one") is hidden until a match is picked, then shows as the primary button.
After a search that finds nothing (two characters or more, no error, no match picked), the decline
is the primary button until a pick or a search that finds matches. Elsewhere `decline` ("It's not
in QuickBooks") sits in the footer row below the choices. An `answer` shows by its shape: one with
fields is its own section, its submit the one filled button when no record is offered (only the
first form's; later ones are secondary). With no picks, a plain choice before the first form is an
option row (a name clash's "Use the existing record") and the main action, and the forms after it
wait behind "or <its label>…" (`question.disclosed`, a `<details>`): opened, its submit is the main
action, the row's button steps back, and the focus goes to its first field; a refusal of its answer
opens it. A question with neither picks nor forms keeps its choices in one row, the first primary.
A role the engine doesn't know is an `answer`.

From a QuBe Sync that sends no roles, choices show by their shape instead: an item of a `choose` list
(an id ending `:<n>`, no fields) is a quiet option row without a heading, the first form's submit is
the one filled button, and the rest are exits, cancel a ghost. So a screen never has more than one
filled button. The form gets `data-qube-choice-kind` and, with roles, `data-qube-choice-role`; the
button `data-qube-button` (its style).

A field override posts its value as `field.input_name`, so the controller reads it as it reads
ours: a checkbox `"true"`, a number as typed, a rows cell `data[<field>][<row key>][<column>]`.

### The behaviour script

`qube_rails/question.js` has one set of listeners on `document`, keyed only on `data-qube-*`
attributes. It works on any markup that carries them, after Turbo navigation too, needs no build and
no CSP nonce (it's a file, not an inline script), and loads once however often it's included.

- A search: an element with `data-qube-search="<search URL>"`, `data-qube-field="<field>"` and, in a
  rows table, `data-qube-row="<row key>"`, holding a text input `data-qube-search-input`, a hidden
  input `data-qube-search-value` (the one with the name, which gets the picked `value`) and a
  container `data-qube-search-results`. Focusing it empty asks the search URL with `q` empty (the
  list's first active records by name), and so does clearing it; typing two characters or more asks
  it with what's typed; each
  match is a button (classes from `data-qube-result-class`, `role="option"`); picking one (a click,
  or the arrow keys and Enter) fills the hidden input and fires `change` on it and `qube:picked` on
  the box. Escape, a click outside or leaving the box closes the matches. The box gets
  `data-qube-open` while they show, and the input `aria-expanded` and `aria-activedescendant`. Until a
  match is picked, the text input is invalid, so the form isn't sent. Its words come from the box's
  `data-qube-text-no-matches`, `-searching`, `-search-failed`, `-search-changed` (the search
  answered 409: the question changed) and `-pick-a-match` (English without). A match's detail is
  split into `.qube-detail-part` spans at " · ", so a line breaks between parts. A picked box gets
  `data-qube-picked` and an inline `padding-inline-start` for its check, so your input class's
  padding can't put the check over the text.
- A rows field: `data-qube-rows` around it; each record `data-qube-row` with `data-qube-values` (JSON);
  each field `data-qube-col="<column>"` with `data-qube-when` (JSON) and, for a required column,
  `data-qube-required`; each input `data-qube-rows-input` (a radio counts when checked). A field
  whose `when` doesn't hold is `hidden` (and `data-qube-hidden`), its inputs disabled and not
  required, so it's neither sent nor asked for; the script toggles all three as answers change. A
  column's `default` starts checked (or selected) and counts for `when`. The field and the form's
  submit carry `data-qube-needs-script` and `hidden` until the script shows them. Optional:
  `data-qube-rows-set-all="<column>"` holding buttons `data-qube-set-all="<value>"` (sets that column on
  every record offering the value), and a button `data-qube-use-for-all` in a field (shown, with the
  field's `data-qube-text-use-for-all-one` / `-other`, "Use for the other record too" / "Use for the
  other %{count} records too", while the field has a value other records' shown fields lack; copies
  it to them, then shows `<div class="qube-used-for-all" data-qube-used-for-all role="status">` with
  `data-qube-text-used-for-all-one` / `-other` in its place until the value changes). What either
  fills gets `data-qube-filled` for the stylesheet's tint; a record not on show gets it as it's
  shown.
- Steps: a rows field with two records or more shows one at a time. The script marks the field
  `data-qube-stepped` and `data-qube-step="<n>"` (from 0), the record on show
  `data-qube-step-current`, and hides the others (`hidden` and `display: none`, never removed, so the
  form still posts every record). It marks the end of the form's button row
  (`[data-qube-actions-end]`, see below) `data-qube-step-nav` and adds there, before the submit: the
  step count `<span class="qube-rows-step" data-qube-step-line aria-live="polite">` (the field's
  `data-qube-text-step`, "%{position} of %{count}"; a `%{name}` in your own wording is the record's
  detail, else its name, from the header its `aria-labelledby` names), Back (`data-qube-step-back`,
  `data-qube-button="secondary"`, classes from `data-qube-button-secondary-class`; hidden on the
  first record) and Next (`data-qube-step-next`, `data-qube-button="primary"`, classes from
  `data-qube-button-class`; hidden on the last record, never disabled: pressed with the record
  incomplete it focuses what's missing and the browser says why). A form without that row gets one
  after the records. The form's submit shows on the last record only, and
  `data-qube-rows-set-all` is hidden. Next and Back move the focus to the record's
  first control. A refused submit (a field invalid in a hidden record) and Enter before the last
  record show the first record with a problem; a page whose one-shot error (`role="alert"`) names a
  record opens on it. Words from `data-qube-text-back` and `-next` (English without). These classes are all styled
  by `qube_rails.css` as it was before steps, so an app's copy of it still fits.
- No submit is ever disabled: a required field left empty, or a search with text but no pick, is
  the browser's own validation on submit (the search input carries `required` and the "Pick one of
  the matches." message), which focuses it and says what's missing.
- A form choice's button row: `.qube-choice-actions[data-qube-actions]`, holding
  `.qube-choice-actions-start` (cancel) and
  `.qube-choice-actions-end[data-qube-actions-end]` (other exits, then the submit). When a question
  has one form and no picks, its exits' buttons sit in that row and submit their own (hidden,
  empty) forms through the `form` attribute, so it works without the script.
- A search box under offered records: its search's choice has a hidden pick form among the
  question's rows (`form[data-qube-choice-kind=pick][data-qube-choice-role=search]` with the same
  `data-qube-choice`). A picked match fills that form's `data[...]` input, its first text span (the
  name) and second (the detail), shows it and focuses its button; the box empties. The box's own
  form never submits, and its input never says "Pick one of the matches.".
- A form behind "or <its label>…" (`details[data-qube-disclosure]`): opening it focuses its first
  field.
- A search's list opens only for the box being focused or typed in: a box closes as the focus
  leaves it, open or not yet, and an answer that arrives for a box no longer focused is dropped.
- A search choice's form (`form[data-qube-choice-role=search]`, not in a rows field): its own submit
  shows once a match is picked and hides again when the text changes. A search of two characters or
  more that finds nothing (with no match picked under offered records) makes the question's
  decline buttons (`button[data-qube-choice-role=decline]`, a decline form's submit, or a decline
  row's `[data-qube-offered]` action) primary, their classes swapped between the question's
  `data-qube-button-class` and `data-qube-button-secondary-class`; a pick or a search that finds
  matches swaps them back.
- The storyboard: a button `data-qube-copy="<text>"` copies its text.

#### A custom combobox

Your own component can skip the script: it needs only the search route and the hidden input.

```
GET <question action>/search?field=<field>&q=<2 to 100 characters>[&row=<row key>]
  → 200 [{"value": "80000001-1700000000", "label": "Riverbend Electric", "detail": "Customer"}, ...]
```

At most 20 matches, behind your sign-in; the question's action is `question.action_url`
(`field.search_url` is the whole URL). Post the picked `value` under `field.input_name`:

```erb
<%# app/views/qube_rails/question/fields/_search.html.erb %>
<div class="field">
  <%= label_tag field.dom_id, field.label %>
  <%= render "shared/combobox", id: field.dom_id, name: field.input_name, required: field.required,
             url: field.search_url, params: { field: field.search_field, row: field.row_key }.compact %>
</div>
```

where `shared/combobox` is your component, sending `q` with those params and submitting the
chosen `value` in a hidden input named `name`.

### The storyboard

`GET /qube/storyboard` shows every screen your users can meet, from sample data, in your own
layout, so your CSS and `ui_classes` apply: the run status (not sent, starting, an unconfirmed start
with its retry button, running, waiting on a stalled connection (QuickBooks not checking in, or
closed), waiting for an answer, looking stuck with its redeliver button, in
QuickBooks, done, failed with its detail, cancelled), the one-shot error, `manage_connection` for a
connection in each status (one QuBe Sync hasn't made yet, waiting for setup, connected, setup
cancelled) and each stall reason (not checking in, QuickBooks closed), and a question of each
kind (a near match, a missing account, more than one match, a fixed list, number and yes/no fields, a
name clash, a lost answer, a missing customer, records not in QuickBooks yet, and a refused answer). Each screen is a section with
the screen on a flat canvas, with a note and its "Override files" (the partials to override for it, each with a
Copy button); the canvas can be shown as your page is, light or dark. The list of screens links to
each one. `GET /qube/storyboard/<screen>` shows one.

It's on while `config.storyboard` is true (by default, in development), behind your sign-in. It
calls nothing: its searches answer from the samples (`lib/qube_rails/storyboard/*.json`, prompts
shaped as QuBe Sync sends them; in a rows field only the row's kind), its forms post to a no-op that
comes back with "Storyboard: nothing was sent." under the question, and no row is written.

## Wording and translations

Everything the screens say to your users comes from I18n, under `qube_rails.*`, with the engine's
English in its `config/locales/en.yml`. Nothing names QuBe Sync: to your users it's QuickBooks. To
reword a string, set its key in your own locale file (yours load after the engine's); to translate
them, add your locale's keys. A key your locale lacks falls back to the engine's English.

```yaml
# config/locales/qube_rails.en.yml
en:
  qube_rails:
    status:
      running: "Syncing with your accounts"
    errors:
      unreachable: "Couldn't reach the accounting sync just now. Try again in a minute."
```

| Key | English | Where |
| --- | --- | --- |
| `status.in_quickbooks` | In QuickBooks | the status, linked |
| `status.added` | Added to QuickBooks | the status, an add that completed |
| `status.done`, `status.done_with` | Done; Done: %{outcome} | the status, completed |
| `status.done_with_errors` | Done, but some didn't go through | the status, completed on an outcome with errors (`pushed_with_errors`) |
| `status.failed` | Couldn't sync | the status, failed (why is `reason_text`, below it) |
| `status.realtime_required` | This company file's connection needs an upgrade to realtime before this can sync. | the status, a start refused as `realtime_required` that carried no detail |
| `status.not_started` | it couldn't be sent | a failure's message for a start that never went out |
| `status.cancelled` | Cancelled | the status, cancelled (the reason, if any, below it) |
| `status.cancel_reason` | it was stopped before it finished | `Run#cancel_reason_text` with no reason |
| `status.company_file_changed` | its connection was switched to another company file | the `cancel_reason` of a run from before a company file change, ended when its record is started again |
| `status.needs_answer` | Needs your answer | the status, asking a question |
| `status.starting` | Sending to QuickBooks | the status, just started |
| `status.unconfirmed` | Still waiting for QuickBooks | the status, a start unconfirmed for a minute |
| `status.running` | Syncing with QuickBooks | the status, running |
| `status.cancelling` | Cancelling… | the status after your user's cancel is posted, until the run's next event (state `cancelling`, the engine's own) |
| `status.quiet` | No update from QuickBooks for a while. | above the redeliver button |
| `status.check_for_updates` | Check for updates | the redeliver button |
| `status.try_again` | Try sending again | the retry button |
| `status.waiting_for_quickbooks` | Waiting for QuickBooks | the status while its connection is stalled |
| `status.stalled.not_checking_in` | QuickBooks hasn't checked in for a while, so this is waiting. Make sure the computer with QuickBooks is on and the Web Connector is running. | why, when the Web Connector isn't calling in |
| `status.stalled.quickbooks_unavailable` | The Web Connector is checking in but can't open QuickBooks. Open the company file in QuickBooks on that computer. | why, when QuickBooks is closed |
| `status.stalled.other` | Syncing with QuickBooks has stopped for now. Check the computer with QuickBooks and its Web Connector. | any other stall reason |
| `errors.not_starting` | This was already sent, so there's nothing to try again. | a retry of a start that isn't waiting |
| `errors.not_quiet` | This was updated recently. Check again in a few minutes. | a redeliver of a run that isn't quiet |
| `errors.no_update_yet` | There's no update yet. Check again in a few minutes. | a redeliver with nothing to send (409) |
| `errors.checked_just_now` | That was checked a moment ago. Try again in a minute. | a redeliver asked too soon (429) |
| `errors.unreachable` | Couldn't reach QuickBooks' sync service just now. Try again in a minute. | a redeliver QuBe Sync didn't answer |
| `errors.disconnect_unreachable` | Couldn't reach QuickBooks' sync service just now. Try disconnecting again in a minute. | a disconnect QuBe Sync didn't answer |
| `errors.still_syncing` | Something is still syncing with this company file. Let it finish, or answer its question, then disconnect. | a disconnect while work is going |
| `errors.question_changed` | This question changed after the page loaded, so your answer wasn't sent. The page now shows the latest. | an answer to a changed question |
| `errors.question_moved_on` | This question was already answered or has changed, so your answer wasn't sent. If QuickBooks needs anything else, it will ask here. | an answer QuBe Sync says came too late (409, or a 400 such as `not_awaiting_input`) |
| `errors.answer_refused`, `errors.answer_refused_with` | That answer couldn't be used. Check it and try again.; That answer couldn't be used: %{detail} | an answer QuBe Sync refused (422) |
| `start.no_connection` | Connect QuickBooks Desktop first, on your account's page. | the start route, with no connected company file |
| `start.several` | Pick the company file: this account has more than one connected. | the start route, with several and no `connection_id` (or one that isn't the account's connected one) |
| `start.already_added` | It's already in QuickBooks on this company file. | an `adds_to_quickbooks` operation's record already linked |
| `start.missing_reference` | It can't be sent yet: %{reason}. | `MissingReference` (`%{reason}`: its message) |
| `start.realtime_required` | This company file's connection needs an upgrade to realtime before this can be sent. | `RealtimeRequired` |
| `start.being_checked` | It's being matched to the new company file. Try again in a minute. | `LinkBeingChecked` |
| `start.needs_review` | The new company file has it under another name. Confirm the match on your account's page first. | `LinkNeedsReview` |
| `start.old_work` | Its last send to the previous company file is still being settled. Try again in a minute. | `OldFileWorkPending` |
| `start.refused` | QuickBooks' sync service couldn't take it (%{status}). Check its details and try again. | a 4xx from QuBe Sync |
| `start.no_answer` | Couldn't reach QuickBooks' sync service just now. If it isn't confirmed in a minute, try sending it again here. | no answer |
| `connection.unnamed` | QuickBooks Desktop | `qube_rails/manage_connection`'s name for a connection without one |
| `connection.status.pending` | Waiting for setup | its status: not set up yet, or set up again after a company file change |
| `connection.status.connected` | Connected | its status |
| `connection.status.setup_cancelled` | Setup cancelled | its status |
| `connection.status.stalled` | Not syncing right now | its status while stalled |
| `connection.stall.not_checking_in` | Turn on the computer with QuickBooks, and check the Web Connector is running. | what to do when the Web Connector isn't calling in |
| `connection.stall.quickbooks_unavailable` | Open the company file in QuickBooks on that computer. | what to do when QuickBooks is closed |
| `connection.stall.other` | Check the computer with QuickBooks and its Web Connector. | any other stall reason |
| `connection.set_up_again` | Set up QuickBooks again | `qube_rails/manage_connection`'s button to its setup |
| `connection.use_different_company_file` | Use a different company file | `qube_rails/manage_connection`'s button to switch its company file |
| `connection.review_links.intro` | This company file has these records under other names. Check whether each is still the same record. | above `qube_rails/review_links`' list |
| `connection.review_links.renamed` | %{record} “%{old_name}” is “%{new_name}” in QuickBooks now. | each link under review (`%{record}`: its model's name, or the `label:` lambda's) |
| `connection.review_links.same`, `connection.review_links.not_same` | Same record; Not the same | its buttons: `confirm_link`, `reject_link` |
| `question.set_all` | Set all to: | before a rows field's buttons that set every record's choice (each an option's own label) |
| `question.use_for_all` | one: Use for the other record too; other: Use for the other %{count} records too | under a filled field other records ask too (a plain string works too) |
| `question.used_for_all` | one: Also filled in on the other record.; other: Also filled in on the other %{count} records. | where that button was, once pressed |
| `question.choose` | Choose… | a select's first, empty option |
| `question.step` | %{position} of %{count} | a rows field's step count, in the button row before Back (`%{name}`, the record's kind or name, may be added) |
| `question.back`, `question.next` | Back; Next | a rows field's step buttons |
| `question.or` | or | between picks and a form choice |
| `question.use_pick` | Use this one | at the end of each pick's row: what clicking it does |
| `question.disclose_choice` | or %{label}… | a form after a promoted row, closed (`%{label}`: its label, first letter lowercased) |
| `question.search_quickbooks` | Search QuickBooks… | a search box under offered records |
| `question.optional` | (optional) | after the label of a field that may be left empty |
| `question.needs_script` | Answering this needs JavaScript. Turn it on for this page, or answer from a browser that has it. | in place of a rows field without the script (`<noscript>`) |
| `question.pick_a_match` | Pick one of the matches. | a search box with text but no pick, on submit |
| `question.no_matches`, `question.searching`, `question.search_failed` | No matches; Searching…; Search isn't available right now. Try again in a moment. | the search box's matches |
| `question.search_changed` | This question has changed. Reload the page to see the latest. | the search box's matches, when the search answers 409 |

`QubeRails.t(key, **options)` looks one up as the engine does. A question's own words (its message,
details, choices and field labels) are QuBe Sync's prompt, in English. The route constants
(`RunsController::NOT_QUIET` and the rest) are these keys, as Symbols.

## Storage

Rows go with their run: deleting a run deletes its notifications, and deleting a plain request
its deliveries. Disconnecting a connection deletes its runs and requests. Runs are kept until you say
otherwise. To prune ended ones, set `config.prune_runs_after = 90.days` and schedule
`QubeRails::PruneRunsJob` (Solid Queue's `config/recurring.yml`, say):

```yaml
prune_qube_runs:
  class: QubeRails::PruneRunsJob
  schedule: every day at 4am
```

It deletes only ended runs (`Run.prunable`) and ended plain requests (`QueuedRequest.prunable`,
with their deliveries), never within a day of their end: a webhook for a
deleted run answers 404, which QuBe Sync retries for hours. What a record's page shows stays
right: `in_quickbooks` comes from `qube_quickbooks_records`, which are never pruned, and a sync's
next `since` from `qube_sync_marks` (`connection.last_synced_at(workflow)`, or
`last_synced_at` in an operation), which a completed run moves forward. A pruned run's record
whose run had failed, or completed without a link, shows `not_sent` again.


`qube_runs.question` and `qube_runs.links` are JSON kept as text (`QubeRails::JSONCoder`), not a
native json column: the engine runs on PostgreSQL, MySQL and SQLite, from Rails 5.2 (vendored into
older apps) to 8.1, and the native types and what each adapter returns differ. Nothing queries
inside them. Polymorphic ids (`owner_id`, `record_id`) are strings, so integer and UUID keys both
fit.

## Upgrading

From the integration kit's generated code: keep your operation classes (now
`QuickbooksDesktop::... < QubeRails::Operation`; `start` takes the connection row and handlers
gain `run` and `connection`), move `account_id`, `authorize_question!` and
`QubeWebhookJob::OPERATIONS` into the initializer, move the connection handlers into your
`QuickbooksDesktop::ConnectionEvents`, and delete the generated controllers, job, partial,
`QubeSync` module and routes in favour of the mount line. Copy each account's connection into
`qube_connections` (its owner, `qube_id` and status) and drop the `qube_*` columns from your
tables once nothing reads them.

From qube_rails 0.3.x: `bundle update qube_rails`, then `bin/rails qube_rails:install:migrations`
and `bin/rails db:migrate` for `qube_quickbooks_records.external_guid` (nullable; existing links
read nil until they're linked again by `link_added`), `qb_time_modified` and `deleted_at`. If your operations computed a GUID, sent it
on their adds or kept it themselves, drop that: the run stamps the add and `link_added` keeps
what it stamped. An operation says which records the signed-in account owns with `records_for(account)`. Your `connection_events` class
and its config line keep working. Without hooks of your own, you can delete both. If your page
writes the connection's status or stall advice beside `manage_connection`, drop it: the partial
shows them now.

From qube_rails 0.2.1: `bundle update qube_rails`, then `bin/rails qube_rails:install:migrations`
and `bin/rails db:migrate` before the new version serves any traffic or runs any job. The
migration adds `qube_connections.company_file_changed_at` and `company_file_revision`, and
`qube_quickbooks_records.stale_since`, `missing_since`, `review_since` and `review_name`. Every link read (`qb_id_for`, `find_linked`, `in_quickbooks`, `sync_status`...)
now filters on those columns, so without the migration every sync fails, not only
`connection.company_file_changed`.

From qube_rails 0.2.0: `bundle update qube_rails`, then `bin/rails qube_rails:install:migrations`
and `bin/rails db:migrate` for `qube_connections.connection_type` and `qube_runs.headline`.
Existing connection rows read `realtime` until their next event says their type.

From qube_rails 0.1.0 (v1): 0.2.0 shares nothing with it. Its models and tables are yours to keep
or drop.

## Development

```sh
bundle install && bundle exec rspec     # RAILS_VERSION=7.0 for the oldest Rails
DB=postgres DATABASE_URL=postgres://... bundle exec rspec   # or DB=mysql: the scopes' SQL there
bin/syntax-check-2.7                     # every shipped file parses on Ruby 2.7
```

Until qube_sync 0.5.0 is published, the Gemfile takes it from `../wt-qube_sync_rb` (or
`QUBE_SYNC_PATH`) when that checkout is there.

The source is kept Ruby 2.7 and Rails 5.2 compatible, and every call to qube_sync goes through
`QubeRails::Backend`, so QuBe Sync's kit can vendor the same files, with an inline backend, into
an app below the gem's Ruby 3.3 floor.

## License

MIT
