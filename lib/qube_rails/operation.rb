# frozen_string_literal: true

require "securerandom"

module QubeRails
  # One way your app starts a workflow, and what it does with that run's webhooks: subclass it
  # once per operation, in app/services/quickbooks_desktop/, and list it in config.operations by
  # its SLUG.
  #
  #   module QuickbooksDesktop
  #     class CreateInvoice < QubeRails::Operation
  #       WORKFLOW = "add_transaction"
  #       SLUG = "create_invoice"
  #
  #       def input
  #         { operation: "invoice.create", params: { ref_number: record.number } }
  #       end
  #
  #       def ended(event)
  #         link_added(event, qb_kind: "invoice") # its TxnID, and the external_guid the run stamped
  #       end
  #     end
  #   end
  #
  #   run = QuickbooksDesktop::CreateInvoice.start(invoice, connection)
  #
  # Or declare it: workflow, sends, an input block and on (QubeRails::Mapping).
  #
  # Each run is a row in qube_runs (QubeRails::Run), written before the run starts, and its
  # webhook URL is QUBE_WEBHOOK_URL/runs/<run id>, so the webhook job hands each event back to the
  # same class with the record, the run and its connection found again. Your record's table
  # needs no QuBe columns: the run keeps its reference, revision, state and question, and the
  # QuickBooks ids an ending carries go on the connection (connection.link), keyed by kind.
  class Operation
    # Starts the operation's run for record, one your app has saved, on connection (a
    # QubeRails::Connection the customer has finished onboarding, so it has a qube_id), and
    # returns the run row. The row is written first, with a new reference
    # (<slug>-<record id>-<uuid>) and state "starting", since a webhook can arrive before this
    # returns, and keeps the input it was started with.
    #
    # The reference is also the Idempotency-Key. When QuBe Sync refuses the start (a 4xx: bad
    # input, a workflow that isn't published) or the input raises, the row is marked "failed"
    # and the error raised: nothing was started, and starting again makes a new run. When the
    # start gets no answer (a timeout, a 5xx, a dropped connection) it may have started, so the
    # row stays "starting" and the error is raised: send it again with run.retry_start!, never a
    # new start, or a run that did start runs twice (two invoices).
    #
    # Workflows run on realtime connections: on a standard one (connection.standard?) it raises
    # RealtimeRequired before writing a run or calling QuBe Sync. A start QuBe Sync refuses for
    # that (422 realtime_required) is kept as "realtime_required", with the error, and raises
    # RealtimeRequired; once the connection is upgraded, run.retry_start! sends it again.
    #
    # While record's last run of this operation on connection hasn't ended (completed, failed or
    # cancelled), it starts nothing new: it returns that run (run.reused? is true), sending its
    # start again first when QuBe Sync hasn't confirmed it, with the same reference and input. The
    # reference is the Idempotency-Key, so a second click gets the same run back from QuBe Sync,
    # never a second invoice. A new reference is made only once the last run has ended.
    def self.start(record, connection)
      unless made_by_qube_sync?(connection)
        raise NotConnected, "QuBe Sync: #{name}.start needs a connection QuBe Sync has made (one with a " \
                            "qube_id): the customer finishes onboarding first"
      end

      raise_realtime_required(connection) if connection.standard?
      # First, so a live old run is cancelled even while the record's links are checked.
      OldFileWork.settle_run(QubeRails::Run.where(connection: connection).latest_for(record, self::SLUG), connection)
      connection.wait_for_link_check!(record, name)

      run, input_error = claim_run(record, connection)
      raise input_error if input_error
      return retry_start(run) if run.reused?

      send_start(run, run.input)
    end

    # Sends a start that got no answer again (run.retry_start! calls it): the same reference as
    # the Idempotency-Key, the same workflow, input and webhook URL. QuBe Sync answers a repeat of
    # a start it took with the run that start made (201, Idempotent-Replayed: true) rather than
    # starting another, for as long as that run is kept (60 days after it ends); a start it never
    # took starts now. Returns the run; a run already answered is returned as it is. A start
    # refused as realtime_required is sent again too: QuBe Sync stored nothing for it.
    #
    # A run from before its connection's company file change is never sent again: it's settled with
    # QuBe Sync (OldFileWork) and the record started afresh, or OldFileWorkPending is raised.
    def self.retry_start(run)
      return run if run.qube_run_id
      unless RETRYABLE_STATES.include?(run.state)
        raise ArgumentError, "QuBe Sync: run #{run.id} is #{run.state}: only a start that got no answer, or " \
                             "one refused as realtime_required, is sent again"
      end
      return start_afresh(run) if run.connection.before_company_file_change?(run)

      raise_realtime_required(run.connection) if run.connection.standard?

      run.update_columns(state: "starting", error: nil, updated_at: Time.now) if run.realtime_required?
      send_start(run, run.input)
    end

    RETRYABLE_STATES = %w[starting realtime_required].freeze

    # An old file's unconfirmed start: settled with QuBe Sync, then the record started as it is now.
    def self.start_afresh(run)
      record = record_for(run)
      raise ArgumentError, "QuBe Sync: run #{run.id}'s #{run.record_type} #{run.record_id} is gone" unless record

      OldFileWork.settle_run(run, run.connection)

      start(record, run.connection)
    end
    private_class_method :start_afresh

    def self.raise_realtime_required(connection)
      raise RealtimeRequired, "QuBe Sync: workflows run on realtime connections, and connection #{connection.id} " \
                              "is standard. Upgrade it to realtime from its page in the QuBe Sync dashboard (its " \
                              "type can't be changed through the API), then start the run again."
    end
    private_class_method :raise_realtime_required

    # The record's run that hasn't ended on connection (reused), or a new row with a new reference
    # and its input, written together under the connection row's lock: two starts of one record at
    # once (a double click) find the same row, so they send the same reference and input. Returns
    # [run, error]: the error an input raised, raised once the lock's transaction has kept the row.
    def self.claim_run(record, connection)
      connection.with_lock do
        going = QubeRails::Run.where(connection: connection).latest_for(record, self::SLUG)
        # Made from before the change since start settled it: settled on the next try.
        OldFileWork.pending!(going, "it's being settled") if OldFileWork.old?(going, connection)
        next [going.tap { |run| run.reused = true }, nil] if going && !going.ended?

        new_run(record, connection)
      end
    end
    private_class_method :claim_run

    # [run, nil], or for an input that raises, the run kept as "failed" (nothing was started) and
    # the error.
    def self.new_run(record, connection)
      run = QubeRails::Run.new(
        connection: connection, operation: self::SLUG, record: record,
        reference: "#{self::SLUG}-#{record.id}-#{SecureRandom.uuid}", state: "starting", revision: 0
      )
      begin
        # As JSON reads it back, so a retry sends exactly what the first start did.
        run.input = JSONCoder.load(JSONCoder.dump(new(record, run).input))
      rescue StandardError, NotImplementedError => e # an input not written yet, too
        run.update!(state: "failed")
        return [run, e]
      end
      run.save!
      [run, nil]
    end
    private_class_method :new_run

    def self.send_start(run, input)
      run.update_columns(updated_at: Time.now) # OldFileWork's margin counts from the last send
      started =
        begin
          QubeRails.client.start_run(run.connection.qube_id, self::WORKFLOW, input,
                                     reference: run.reference, webhook_url: run.webhook_url)
        rescue Backend::APIError => e
          if e.status == 422 && refusal_code(e) == "realtime_required"
            mark_realtime_required(run, refusal_detail(e))
            raise RealtimeRequired, refusal_detail(e)
          end
          mark_failed(run, e) if refused?(e)
          raise
        end
      record_start(run, started.is_a?(Hash) ? started : {})
      run
    end
    private_class_method :send_start

    # A 4xx: nothing started. But 409, the Idempotency-Key in use by another call still in flight
    # (the other click of a double click): that start may land, so the run stays "starting".
    def self.refused?(error)
      error.status.between?(400, 499) && error.status != 409
    end
    private_class_method :refused?

    # errors.code and errors.detail, from the gem's APIError or the inline client's body.
    def self.refusal_code(error)
      return error.code if error.respond_to?(:code)

      refusal_errors(error)["code"]
    end
    private_class_method :refusal_code

    def self.refusal_detail(error)
      errors = error.respond_to?(:errors) && error.errors.is_a?(Hash) ? error.errors : refusal_errors(error)
      errors["detail"] || "Workflows run on realtime connections, and this one is standard."
    end
    private_class_method :refusal_detail

    def self.refusal_errors(error)
      parsed = JSON.parse(error.body.to_s)
      parsed.is_a?(Hash) && parsed["errors"].is_a?(Hash) ? parsed["errors"] : {}
    rescue JSON::ParserError
      {}
    end
    private_class_method :refusal_errors

    # Kept, not failed: QuBe Sync stored nothing, so the same start works once it's upgraded.
    def self.mark_realtime_required(run, detail)
      run.error = { "code" => "realtime_required", "detail" => detail }
      run.state = "realtime_required"
      run.save!
    end
    private_class_method :mark_realtime_required

    # Failed with QuBe Sync's refusal as its error, so the run status says why.
    def self.mark_failed(run, error)
      refusal = { "code" => "refused", "message" => refusal_message(error),
                  "detail" => "QuBe Sync refused the start (#{error.status})." }
      run.update_columns(state: "failed", error: refusal, updated_at: Time.now)
    end
    private_class_method :mark_failed

    # A sentence from a refusal's body: {"errors": a sentence, {code, detail}, {field: [messages]}
    # or [{path, message}]}, or {"error": a sentence}.
    def self.refusal_message(error)
      parsed = JSON.parse(error.body.to_s)
      parsed = {} unless parsed.is_a?(Hash)
      text = refusal_text(parsed.key?("errors") ? parsed["errors"] : parsed["error"])
      text.to_s.strip.empty? ? QubeRails.t("status.not_started") : text.strip
    rescue JSON::ParserError
      QubeRails.t("status.not_started")
    end
    private_class_method :refusal_message

    def self.refusal_text(errors)
      case errors
      when String then errors
      when Array
        errors.map { |e| e.is_a?(Hash) ? [e["path"], e["message"]].compact.join(": ") : e.to_s }.join("; ")
      when Hash
        return errors["detail"] if errors["detail"].is_a?(String)

        errors.map { |field, messages| "#{field.to_s.tr("_", " ")} #{Array(messages).join(", ")}" }.join("; ")
      end
    end
    private_class_method :refusal_text

    # The run's id, links and state from QuBe Sync's answer. Its webhooks may have come first, so
    # the state is taken only while the row still says "starting".
    def self.record_start(run, started)
      links = started["links"].is_a?(Hash) ? started["links"] : {}
      run.with_lock do
        run.qube_run_id = started["id"]
        run.run_url = links["self"] || links["run"] # a WorkflowRun's link is self; a webhook's, run
        run.cancel_url = links["cancel"]
        run.state = started["state"] if run.state == "starting" && started["state"]
        run.save!
      end
    end
    private_class_method :record_start

    # A QubeRails::Connection QuBe Sync has made: one with a qube_id.
    def self.made_by_qube_sync?(connection)
      connection.is_a?(QubeRails::Connection) && !connection.qube_id.to_s.empty?
    end
    private_class_method :made_by_qube_sync?

    # The workflow the operation starts, and its slug (config.operations' key), which defaults to
    # the class's name: workflow "add_transaction" in CreateInvoice is SLUG "create_invoice".
    def self.workflow(key, slug: nil)
      const_set(:WORKFLOW, key.to_s)
      const_set(:SLUG, slug || name.to_s.split("::").last.gsub(/([A-Z\d]+)([A-Z][a-z])/, '\\1_\\2')
                                     .gsub(/([a-z\d])([A-Z])/, '\\1_\\2').downcase)
    end

    # The record's model, and what to load with it: how a run finds its record again.
    #   model Invoice, includes: { lines: :item }
    def self.model(klass, includes: nil)
      @model = klass
      @model_includes = includes
    end

    # The QuickBooks operation the run sends, when the workflow takes one with its body
    # (add_transaction's operation and params): the input is { operation:, params: <the input block> }.
    #   sends "invoice.create"
    def self.sends(operation, body: "params", key: "operation")
      @sends = { operation: operation, body: body.to_sym, key: key.to_sym }
    end

    def self.sent
      return @sends if defined?(@sends)

      superclass.respond_to?(:sent) ? superclass.sent : nil
    end

    # The run's input, built from the record (QubeRails::Mapping): a block, which becomes this
    # class's Mapping, or a Mapping subclass two operations share.
    #   input do
    #     field "txn_date", from: "issued_at", as: :date
    #   end
    def self.input(klass = nil, &block)
      if block
        remove_const(:Mapping) if const_defined?(:Mapping, false)
        klass = const_set(:Mapping, Class.new(QubeRails::Mapping))
        klass.class_eval(&block)
      end
      @input = klass if klass
      return @input if defined?(@input)

      superclass.respond_to?(:input) ? superclass.input : nil
    end

    # What an ending does, after the input's refs are linked: link: the kind an add's TxnID is
    # linked under (link_added), or { qb_kind:, qb_id:, edit_sequence: } read from the event's
    # paths; then update: the record's columns, each from the event's path
    # ("output.record.ref_number"), { from:, as: }, or { method: :name } given the event; then
    # call: the operation's methods, given the event.
    #   on "added", link: "invoice", update: { number: "output.record.ref_number" }
    def self.on(outcome, link: nil, update: {}, call: [])
      check_link(outcome, link) if link.is_a?(Hash)
      own_endings[outcome.to_s] = { link: link, update: update.to_h, call: Array(call) }
    end

    def self.check_link(outcome, link)
      unknown = link.keys.map(&:to_sym) - %i[qb_kind qb_id edit_sequence]
      missing = %i[qb_kind qb_id].reject { |key| link[key] }
      return if unknown.empty? && missing.empty?

      raise ArgumentError, "QuBe Sync: on #{outcome.to_s.inspect}: link: takes qb_kind:, qb_id: and " \
                           "edit_sequence:#{unknown.empty? ? "" : ", not #{unknown.join(", ")}"}"
    end
    private_class_method :check_link

    def self.endings
      inherited = superclass.respond_to?(:endings) ? superclass.endings : {}
      inherited.merge(own_endings)
    end

    def self.own_endings
      @own_endings ||= {}
    end
    private_class_method :own_endings

    # The records the signed-in account owns (config.current_account), as a relation: a start
    # button's id (start_operation_path) comes from the URL, and is found only among them, or one
    # customer starts another's. Unwritten, it raises.
    #   def self.records_for(account)
    #     account.invoices
    #   end
    def self.records_for(_account)
      raise NotImplementedError, "#{name}.records_for(account) isn't written: return the records the " \
                                 "signed-in account owns, e.g. account.invoices"
    end

    # The start button's record: records_for(account).find(id). An app may write its own instead.
    def self.find_for_start(account, id)
      records_for(account).find(id)
    end

    # In an operation that adds its record: the start route refuses one already in QuickBooks on
    # that connection.
    def self.adds_to_quickbooks
      @adds_to_quickbooks = true
    end

    def self.adds_to_quickbooks?
      return @adds_to_quickbooks if defined?(@adds_to_quickbooks)

      superclass.respond_to?(:adds_to_quickbooks?) ? superclass.adds_to_quickbooks? : false
    end

    # Your record, by the id its run keeps (a String). Leave it out and the run finds it by its
    # record_type (run.record); write it to load what input and the handlers read with it:
    #   def self.find_record(id)
    #     Invoice.includes(lines: :item).find(id)
    #   end
    def self.find_record(id)
      raise NotImplementedError, "#{name}.find_record(#{id.inspect}) isn't written: leave it out to " \
                                 "find the record by the run's record_type"
    end

    # The run's record: find_record when the operation writes one, else its model's, else the
    # run's own lookup.
    def self.record_for(run)
      if method(:find_record).owner != QubeRails::Operation.singleton_class
        find_record(run.record_id)
      elsif model_class
        scope = model_includes ? model_class.includes(model_includes) : model_class
        scope.find_by(id: run.record_id)
      else
        run.record
      end
    end

    def self.model_class
      return @model if defined?(@model)

      superclass.respond_to?(:model_class) ? superclass.model_class : nil
    end

    def self.model_includes
      return @model_includes if defined?(@model_includes)

      superclass.respond_to?(:model_includes) ? superclass.model_includes : nil
    end

    attr_reader :record, :run

    def initialize(record, run)
      @record = record
      @run = run
    end

    # The connection the run is on (a QubeRails::Connection): where the QuickBooks ids an ending
    # carries are kept (connection.link), and where the ones the input names are read
    # (connection.qb_id_for).
    def connection
      run.connection
    end

    # When this connection's last completed run of WORKFLOW started (nil before one): an
    # incremental sync's since.
    def last_synced_at
      connection.last_synced_at(self.class::WORKFLOW)
    end

    # The run's input, from the record. Each operation says how. It returns a Hash; with typed
    # workflow starts (`bin/rails g qube_rails:workflows`, which writes app/qube/qube_workflows.rb),
    # it can return the workflow's own input method's, whose operation bodies are typed and
    # documented as the operation's params:
    #   def input
    #     QubeWorkflows::AddTransaction.invoice_input({ customer_ref: quickbooks_ref(...), ... })
    #   end
    # whose RBS type is QubeWorkflows::AddTransaction::invoice_input (the workflow's module, then
    # <branch>_input, or input for a workflow whose input has no branches).
    def input
      raise NotImplementedError, "#{self.class.name}#input isn't written yet" unless mapped

      sent = self.class.sent
      tree = sent ? { sent[:key] => sent[:operation], sent[:body] => mapped.body } : mapped.body
      adds = mapped.quickbooks_adds
      tree[:adds] = adds unless adds.empty?
      tree
    end

    # The operation's declared input (self.class.input) for this record and run, or nil.
    def mapped
      return @mapped if defined?(@mapped)

      @mapped = self.class.input&.new(self)
    end

    # One of the run's webhooks, from the webhook job, as the qube_sync gem parsed it: a
    # WorkflowRunEvent or a NotificationEvent. Deliveries come at least once and, from a queue
    # with more than one worker, in any order:
    # - an event whose reference isn't the run's, or whose connection_id isn't its connection's
    #   qube_id (a signed body posted to another run's URL), is logged and skipped;
    # - a notification is taken once, by its delivery_id (in qube_notifications, with what the
    #   handler writes; the dedupe setting);
    # - any other event is applied only when its revision is newer than the last one applied.
    # It holds the run row's lock while it does (with_lock, which reads it again), so two workers
    # never apply one run's events at once, and what a handler writes is saved with the revision
    # or not at all.
    #
    # Once an event has changed the run, pages showing record's run (the engine's partials) are
    # told to refresh (QubeRails.broadcast_refresh), so a new question or an ending shows without
    # a reload in an app with turbo-rails.
    def handle(event)
      before = run.revision
      run.with_lock { apply(event) }
      QubeRails.broadcast_refresh(record) unless run.revision == before
      OldFileWork.check_held_links(connection) if connection.before_company_file_change?(run)
    end

    # A question the run asks: kept whole on the run, with its links (where to answer it, and
    # where a record field searches), for the question partial (qube_rails/_question) to show on
    # the record's page. Your user's choice answers it, through the question routes: nothing here
    # picks one, and the run waits for as long as it takes. A newer event that isn't a question
    # forgets it.
    def question(event)
      prompt = event.prompt
      return unless prompt # answered already: this delivery was a retry

      links = event.links || {}
      run.question = prompt
      run.links = { "decisions" => links["decisions"], "search" => links["search"] }
    end

    # What an operation does with the rest of its run's events: each operation says, and until it
    # does, each logs. The engine has already kept every ending on the run (state, outcome, error,
    # cancel_reason, ended_at: the qube_rails/run_status partial shows it), so these are for your
    # own records: an invoice marked sent, a sync's last-finished time.
    def notification(event)
      mapped&.link_refs(event) if event["name"] == "records"
      log_event(event)
    end

    def ended(event)
      mapped&.link_refs(event)
      apply_ending(event)
      log_event(event)
    end

    def failed(event)
      apply_ending(event)
      log_event(event)
    end

    # How the input refers to one of your records in QuickBooks: { list_id: } when it's linked on
    # this run's connection (connection.qb_id_for), else { full_name: name }, or nil when there's
    # neither. Refer by id where you can: a name can match another record, or none after a
    # rename.
    #   customer_ref: quickbooks_ref(record.customer, qb_kind: "customer", name: record.customer&.name)
    def quickbooks_ref(app_record, qb_kind:, name: nil)
      list_id = app_record && connection.qb_id_for(app_record, qb_kind: qb_kind)
      return { list_id: list_id } if list_id
      return nil if name.nil? || name.to_s.empty?

      { full_name: name }
    end

    # Links your record (record, unless you pass another) to the transaction an add's ending
    # carries, on this run's connection: output.record's txn_id (a list add's list_id), its
    # edit_sequence, its ref_number (or full_name) as the name, and its external_guid, the GUID
    # the run stamped the add with and QuickBooks echoes on the record it added. Your app never
    # makes or sends a GUID: qb_guid_for reads this one back for a resolve. Returns the row, or
    # nil when the ending carries no added record (another outcome) or links are held.
    #   link_added(event, qb_kind: "invoice") if event.outcome == "added"
    def link_added(event, qb_kind:, app_record: record)
      output = event["output"]
      added = output.is_a?(Hash) ? output["record"] : nil
      return nil unless added.is_a?(Hash)

      qb_id = added["txn_id"].to_s.empty? ? added["list_id"] : added["txn_id"]
      return nil if qb_id.to_s.empty?

      connection.link(app_record, qb_kind: qb_kind, qb_id: qb_id, edit_sequence: added["edit_sequence"],
                                  name: added["ref_number"] || added["full_name"],
                                  external_guid: added["external_guid"])
    end

    # What this run's connection keeps for one of your transactions, as a resolve_transaction
    # (or update) input takes it: { txn_id:, external_guid: }, each left out when there's none.
    #   def input
    #     { query: { operation: "time_tracking.query", params: { ... } },
    #       **transaction_keys(record, qb_kind: "time_tracking") }
    #   end
    def transaction_keys(app_record, qb_kind:)
      return {} unless app_record

      { txn_id: connection.qb_id_for(app_record, qb_kind: qb_kind),
        external_guid: connection.qb_guid_for(app_record, qb_kind: qb_kind) }.compact
    end

    # Links the QuickBooks records a run settled to the records of yours your block returns for
    # them, on this run's connection, so the next run refers to them by id (and quickbooks_ref
    # sends { list_id: }). Takes either event that carries them (docs/workflow-record-events.md in
    # QuBe Sync):
    #   - a "records" notification, sent as each pass settles them: event.data["records"], each
    #     with paths, action (picked, created, ...), kind, sent and record;
    #   - an ending: event.output["refs"], { path => { list_id, type } } for every reference.
    # The block gets the input's path ("customer_ref", "invoice_line_add.0.item_ref") and the
    # entry (list_id, type, and from a notification also kind, action, full_name, edit_sequence,
    # sent), and returns your record, or nil to skip it. Returns the rows linked.
    #   link_references(event) do |path, entry|
    #     record.customer if path == "customer_ref"
    #   end
    def link_references(event)
      self.class.linkable(event).each_with_object([]) do |(path, entry), linked|
        app_record = yield(path, entry)
        next unless app_record

        kind = entry["type"].to_s.empty? ? entry["kind"] : entry["type"]
        row = connection.link(app_record, qb_kind: kind, qb_id: entry["list_id"],
                                          edit_sequence: entry["edit_sequence"], name: entry["full_name"])
        linked << row if row
      end
    end

    # The [path, entry] pairs link_references links, from a "records" notification or an ending.
    def self.linkable(event)
      records = event["name"] == "records" && event["data"].is_a?(Hash) ? event["data"]["records"] : nil
      return linkable_records(records) if records.is_a?(Array)

      output = event["output"]
      refs = output.is_a?(Hash) ? output["refs"] : nil
      return [] unless refs.is_a?(Hash)

      refs.filter_map do |path, entry|
        next unless entry.is_a?(Hash) && !entry["list_id"].to_s.empty?

        [path, { "list_id" => entry["list_id"], "type" => entry["type"] }]
      end
    end

    def self.linkable_records(records)
      records.flat_map do |entry|
        found = entry.is_a?(Hash) ? entry["record"] : nil
        next [] unless found.is_a?(Hash) && !found["list_id"].to_s.empty?

        shown = found.slice("list_id", "type", "full_name", "edit_sequence")
                     .merge(entry.slice("kind", "action", "sent"))
        Array(entry["paths"]).map { |path| [path, shown] }
      end
    end

    # After your user's choice is in: the question is forgotten, unless the run has asked another
    # since (its token is the question's own). taken: the run has moved past the question (QuBe
    # Sync took this answer, or said it was answered or asked again), so it reads as running until
    # its next webhook (which waits on the Web Connector's next poll). cancelling: the answer was
    # its cancel, so it reads "Cancelling…" (state "cancelling", this engine's own) until then.
    def answered(token, taken: false, cancelling: false)
      run.with_lock do
        question = run.open_question
        if question && question["token"] == token
          run.question = nil
          run.links = nil
          run.state = cancelling ? "cancelling" : "running" if taken
          run.save!
        end
      end
    end

    private

    # An ending's `on`: its link, its update, then its calls.
    def apply_ending(event)
      ending = self.class.endings[event["outcome"].to_s] || { link: nil, update: {}, call: [] }
      link_ending(event, ending[:link]) if ending[:link]
      update_ending(event, ending[:update]) unless ending[:update].empty?
      ending[:call].each { |name| send(name, event) }
    end

    def update_ending(event, columns)
      record.update!(columns.to_h { |column, source| [column, ending_value(event, source)] })
    end

    def ending_value(event, source)
      return send(source[:method], event) if source.is_a?(Hash) && source[:method]

      path, as = source.is_a?(Hash) ? [source[:from], source[:as]] : [source, nil]
      Mapping.event_value(event, path, as)
    end

    def link_ending(event, how)
      return link_added(event, qb_kind: how) unless how.is_a?(Hash)

      qb_id = Mapping.event_value(event, how[:qb_id])
      return if qb_id.to_s.empty?

      sequence = how[:edit_sequence] && Mapping.event_value(event, how[:edit_sequence])
      connection.link(record, qb_kind: how[:qb_kind], qb_id: qb_id, edit_sequence: sequence)
    end

    # Only a run's events and its notifications carry a reference: any other event posted to this
    # URL is skipped with the rest that aren't this run's.
    def apply(event)
      unless this_run?(event)
        QubeRails.logger.warn("QuBe Sync: #{self.class.name} run #{run.id} skipped #{event.event} for " \
                              "#{event.reference.inspect} on #{event["connection_id"].inspect}: not this run")
        return
      end

      return unless event.type == "notification" || event.type == "workflow_run"

      if connection.before_company_file_change?(run)
        QubeRails.logger.warn("QuBe Sync: #{self.class.name} run #{run.id} was started before its connection's " \
                              "company file changed: #{event.event} keeps its links stale, to be checked, and no sync mark")
        connection.holding_links("run #{run.id} is the old company file's") { apply_event(event, old_file: true) }
      else
        apply_event(event, old_file: false)
      end
    end

    def apply_event(event, old_file:)
      if event.type == "notification"
        take_once(event.dedupe_key) { notification(event) } # its delivery_id
        return
      end
      # Applied already, or older than what was.
      return unless event.newer_than?(run.revision)

      # The run as of this event, before your handler runs, so every ending is on the run row
      # whatever the handler does: state, outcome, and a failure's error or a cancel's reason.
      run.state = event.run_state || run_state_for(event)
      run.outcome = event.outcome
      run.headline = event["headline"] if event["headline"].is_a?(String)
      if ended?(event)
        run.ended_at ||= Time.now
        run.error = event["error"] if event.failed? # raw: qube_sync 0.6 types event.error
        run.cancel_reason = event.cancel_reason if event.cancelled?
        run.cancel_url = nil # links.cancel works only until the run ends
      end

      if event.awaiting_input?
        question(event)
      elsif event.completed?
        QubeRails::SyncMark.advance(connection, self.class::WORKFLOW, run.created_at) unless old_file
        ended(event)
      elsif stopped?(event)
        failed(event)
      end
      # A newer event that isn't a question: the one saved was answered, or the run ended.
      unless event.awaiting_input?
        run.question = nil
        run.links = nil
      end
      run.revision = event.revision
      run.save!
    end

    # The event names this run: its reference, on its connection.
    def this_run?(event)
      same_reference?(event) && on_this_connection?(event)
    end

    def same_reference?(event)
      !event.reference.nil? && event.reference == run.reference
    end

    def on_this_connection?(event)
      qube_id = run.connection.qube_id
      !qube_id.nil? && event["connection_id"] == qube_id
    end

    # The run is over: completed, failed or cancelled.
    def ended?(event)
      event.completed? || stopped?(event)
    end

    # The run ended without completing: failed or cancelled, which the failed handler takes.
    def stopped?(event)
      event.failed? || event.cancelled?
    end

    def run_state_for(event)
      if event.awaiting_input? then "awaiting_input"
      elsif event.completed? then "completed"
      elsif event.failed? then "failed"
      elsif event.cancelled? then "cancelled"
      else run.state
      end
    end

    # Runs the block once per delivery_id of this run, kept in the dedupe store (config.dedupe).
    # The default store writes its row inside this run's lock and transaction, so the row and the
    # handler's writes commit together, or neither does.
    def take_once(delivery_id)
      store = QubeRails.config.dedupe
      return store.once(run, delivery_id) { yield } if store.respond_to?(:once)

      key = "qube-sync/delivery/#{delivery_id}"
      return if store.seen?(key) # a retry of one already taken

      yield
      store.remember(key)
    end

    # The input without its nil values, at every depth: what a mapped operation's input sends, so
    # a field your record doesn't have yet is left out rather than sent as null.
    def without_nils(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, inner), kept|
          kept[key] = without_nils(inner) unless inner.nil?
        end
      when Array
        value.compact.map { |inner| without_nils(inner) }
      else
        value
      end
    end

    # All a handler does until you fill it in.
    def log_event(event)
      detail = event.dig("prompt", "id") || event["name"] || event["outcome"]
      line = "QuBe Sync: #{self.class.name} #{record.id} (run #{run.id}): #{event.event} #{detail} " \
             "(#{event.reference})"
      if event.type == "workflow_run" && stopped?(event)
        QubeRails.logger.warn(line)
      else
        QubeRails.logger.info(line)
      end
    end
  end
end
