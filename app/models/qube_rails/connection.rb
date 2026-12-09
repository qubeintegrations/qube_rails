# frozen_string_literal: true

require "erb"
require "time"

module QubeRails
  # One QuickBooks Desktop connection: a company file on a customer's computer, reached through
  # the Web Connector. Its owner is the account (or shop, or whatever your app's customer is)
  # that connected it, and an owner can have any number: two company files, or a new file after
  # a reconnect.
  #
  # qube_id is QuBe Sync's id for it, nil until QuBe Sync answers the create. status is
  # "pending" until the setup ends, then "connected", "setup_cancelled" or "stalled" (with
  # stall_reason), kept up to date by its own webhooks (QubeRails::ConnectionEvents). revision
  # is the last of those applied. A switch to another company file (connection.company_file_changed)
  # sets it back to "pending", marks its QuickBooks links stale and sets company_file_changed_at
  # and company_file_revision (a late one forgets the file without the status).
  # connection_type is "realtime", "standard" or "simulated": as
  # onboarding made it, then as its events (or refresh_type!) say. Workflows don't run on standard.
  #
  # The QuickBooks ids your app learns are kept against it, by list family (link, qb_id_for,
  # find_linked), since a ListID is unique only within one list family of one company file. After a
  # company file change they're stale (unused) until QubeRails::LinkCheck checks them.
  class Connection < ApplicationRecord
    self.table_name = "qube_connections"

    # The ones not connected yet (never set up, set up again after a company file change, or setup
    # cancelled), newest first: what Connect sends back through setup rather than making another.
    scope :never_connected, -> { where(status: %w[pending setup_cancelled]).order(created_at: :desc, id: :desc) }

    STATUSES = %w[pending connected setup_cancelled stalled].freeze

    belongs_to :owner, polymorphic: true
    has_many :runs, class_name: "QubeRails::Run", inverse_of: :connection
    has_many :queued_requests, class_name: "QubeRails::QueuedRequest", inverse_of: :connection
    has_many :quickbooks_records, class_name: "QubeRails::QuickbooksRecord", inverse_of: :connection

    TYPES = %w[realtime standard simulated].freeze

    validates :status, inclusion: { in: STATUSES }
    validates :connection_type, inclusion: { in: TYPES }

    # The connections owner has, whatever its key's type.
    # The row, with its runs (and their notifications), its requests and its QuickBooks links: a connection
    # QuBe Sync no longer has. ConnectionsController#destroy deletes QuBe Sync's first.
    def disconnect!
      transaction do
        QubeRails.config.connection_events_class.new(self).disconnected
        runs.find_each(&:destroy!)
        QubeRails::QueuedRequest.where(connection_id: id).delete_all # its deliveries cascade
        QubeRails::QuickbooksRecord.where(connection_id: id).delete_all
        destroy!
      end
    end

    # When its last completed run of workflow started (nil before one): a sync's next since.
    def last_synced_at(workflow)
      QubeRails::SyncMark.find_by(connection_id: id, workflow: workflow.to_s)&.started_at
    end

    def self.owned_by(owner)
      type, id = key_for(owner)
      where(owner_type: type, owner_id: id)
    end

    # Where its events go: QUBE_WEBHOOK_URL/connections/<id>.
    def webhook_url
      "#{QubeRails.config.webhook_url}/connections/#{ERB::Util.url_encode(id.to_s)}"
    end

    def connected?
      status == "connected"
    end

    # Set up, and not being set up again: connected, or stalled since.
    def set_up?
      %w[connected stalled].include?(status)
    end

    def simulated?
      connection_type == "simulated"
    end

    # Whether to offer "Set up QuickBooks again": QuBe Sync has made it, set up or not (pending after
    # a company file change, or its setup cancelled).
    def set_up_again?
      !qube_id.to_s.empty?
    end

    # Whether to offer "Use a different company file": set up, and not simulated (a simulated
    # connection has no file to switch).
    def company_file_switchable?
      set_up? && !qube_id.to_s.empty? && !simulated?
    end

    # Workflows don't run on it: Operation.start raises RealtimeRequired.
    def standard?
      connection_type == "standard"
    end

    # Reads its type from QuBe Sync again (GET /api/v2/connections/:id) and saves it: after it's
    # upgraded to realtime in the dashboard, before its next event says so. Returns the type.
    #
    # remember: on a row no event has typed (revision nil), revision 0 says QuBe Sync confirmed its
    # type, so Connect doesn't ask again; any event is newer.
    def refresh_type!(client: QubeRails.client, remember: false)
      raise NotConnected, "QuBe Sync: connection #{id} has no qube_id yet" if qube_id.to_s.empty?

      type = client.get_connection(qube_id)["type"].to_s
      changes = TYPES.include?(type) && type != connection_type ? { connection_type: type } : {}
      update!(changes) unless changes.empty?
      # Only over no revision at all: an event applied since this row was loaded keeps its own.
      self.class.where(id: id, revision: nil).update_all(revision: 0) if remember
      connection_type
    end

    # Stalled because the Web Connector isn't checking in (the QuickBooks computer is off, or
    # the Web Connector closed), rather than because it can't open QuickBooks.
    def not_checking_in?
      status == "stalled" && stall_reason == "not_checking_in"
    end

    # Clock difference allowed between this app and QuBe Sync.
    CLOCK_SKEW_SECONDS = 5 * 60

    # For a row without a qube_id: QuBe Sync's connection made for it, when a create landed but
    # its id was never saved (it didn't commit, or the process died between the call and the
    # save). Saves and returns the id, or nil, so a second connection is never made for one row.
    #
    # It lists the app's connections (GET /api/v2/connections, which isn't paged) and adopts one
    # only when exactly one has this row's webhook URL, is unclaimed (it has never connected, or
    # it's simulated: a simulated connection connects as it's made), was made at or after this row
    # (its created_at), and has the row's name when the row has one. So a row id used again (MySQL 5.7 after a restart, a restored database) never takes
    # an old connection. A connection with no created_at (a server from before v2 sent it) is
    # never adopted. The listing only runs for a row without an id, which is rare.
    def adopt_qube_connection
      return qube_id unless qube_id.to_s.empty?

      listed = Array(QubeRails.client.list_connections).select { |made| made.is_a?(Hash) }
      if listed.any? { |made| made["created_at"].to_s.empty? && same_url?(made) }
        QubeRails.logger.warn("QuBe Sync: connection #{id}: QuBe Sync's connections carry no created_at, so " \
                              "none is adopted; a new one is made instead")
      end
      candidates = listed.select { |made| made_for_this_row?(made) }
      if candidates.size > 1
        QubeRails.logger.warn("QuBe Sync: connection #{id} has no qube_id and #{candidates.size} of QuBe Sync's " \
                              "connections could be its; adopted none")
        return nil
      end
      found = candidates.first
      return nil unless found

      QubeRails.logger.info("QuBe Sync: connection #{id} adopted QuBe Sync's connection #{found["id"]}, " \
                            "made for it before its id was saved")
      type = found["type"].to_s
      update!({ qube_id: found["id"] }.merge(TYPES.include?(type) ? { connection_type: type } : {}))
      qube_id
    end

    # Keeps record's QuickBooks id for kind ("invoice", "customer", "item_service"...) on this
    # connection, with its EditSequence, its name (FullName, or RefNumber) and, for an add, the
    # external_guid the run stamped it with (Operation#link_added passes it; qb_guid_for reads
    # it), and returns the row. Linked again with another id and no external_guid, the row's GUID
    # is dropped, as it was the old id's. A record has one id per kind, so linking it again
    # replaces its id. An id already linked
    # in that kind's family (QuickbooksRecord.family_for) to another of your records moves to this
    # one, and that's logged: the same QuickBooks record can stand for one of yours at a time. The
    # same record and id linked with another kind of the family (an item converted from service
    # to non-inventory) changes the row's kind.
    #
    # Inside holding_links (a handler of a run or request from before the last company file change)
    # the row is written stale, for LinkCheck to look up on the file it opens now, and it never
    # displaces a current link (then it writes nothing and returns nil).
    #
    # time_modified (the data's TimeModified) is kept for import_record's staleness check. A
    # link says the QuickBooks record is there, so it clears a deletion mark.
    def link(record, qb_kind:, qb_id:, edit_sequence: nil, name: nil, external_guid: nil, time_modified: nil)
      kind = qb_kind.to_s
      qb_id = qb_id.to_s
      raise ArgumentError, "link needs a qb_id" if qb_id.empty?

      held = links_held_reason
      family = QuickbooksRecord.family_for(kind)
      type, id = self.class.key_for(record)
      attempts = 0
      begin
        # A savepoint, so a unique-key race inside a caller's transaction (the job's row lock)
        # can be retried.
        transaction(requires_new: true) do
          taken = quickbooks_records.lock.find_by(list: family, qb_id: qb_id)
          mine = quickbooks_records.lock.find_by(qb_kind: kind, record_type: type, record_id: id)
          if held && [taken, mine].any? { |found| found&.current? }
            QubeRails.logger.info("QuBe Sync: connection #{self.id}: kept no #{kind} link for #{qb_id}, " \
                                  "a current link stands: #{held}")
            next nil
          end
          if replaced?(mine, by: taken)
            QubeRails.logger.info("QuBe Sync: connection #{self.id}: #{type} #{id}'s #{kind} " \
                                  "#{mine.qb_id} replaced by #{qb_id}")
            mine.destroy!
          end
          if moved?(taken, to: [type, id])
            QubeRails.logger.warn("QuBe Sync: connection #{self.id}: #{kind} #{qb_id} moved from " \
                                  "#{taken.record_type} #{taken.record_id} to #{type} #{id}")
          end
          row = taken || mine || quickbooks_records.build
          row.assign_attributes(qb_kind: kind, qb_id: qb_id, record_type: type, record_id: id)
          row.edit_sequence = edit_sequence unless edit_sequence.nil?
          row.name = name unless name.nil?
          row.qb_time_modified = time_modified unless time_modified.nil?
          row.qb_time_modified = nil if row.qb_id_changed? && time_modified.nil?
          row.deleted_at = nil
          guid = external_guid.to_s
          if !guid.empty?
            row.external_guid = guid
          elsif row.qb_id_changed?
            row.external_guid = nil
          end
          # Learned on the file it opens now: no longer the old file's. Held: to be checked.
          row.stale_since = held ? Time.now : nil
          row.missing_since = nil
          row.review_since = nil
          row.review_name = nil
          row.save!
          row
        end
      rescue ActiveRecord::RecordNotUnique
        # Another worker linked the same record or id at the same moment: once more, now it's
        # there to find.
        attempts += 1
        retry if attempts < 2
        raise
      end
    end

    HELD_LINKS = :qube_rails_held_links

    # Runs the block with link writing nothing on this connection (reason is logged), whichever
    # object reaches it: kept per connection id, fiber-local. For the old company file's answers.
    def holding_links(reason)
      held = Thread.current[HELD_LINKS]
      Thread.current[HELD_LINKS] = (held || {}).merge(id => reason)
      yield
    ensure
      Thread.current[HELD_LINKS] = held
    end

    # Why link writes nothing here now, or nil.
    def links_held_reason
      (Thread.current[HELD_LINKS] || {})[id]
    end

    # Saves one QuickBooks record's data (qb_data, as a sync page or a query answers it) to your
    # record for it, in one transaction, and returns your record, or nil when it's skipped: links
    # are held, its link waits for a check, or the data is older than what was saved or than its
    # deletion (TimeModified before the saved one, or before deleted_at). README, "Saving a sync".
    #
    # Your record is the one linked to its id here, else the one record in same_name (your records
    # with its name) no link holds, else same_name.new. The block fills it; :skip skips it. Without
    # same_name an unlinked record is yielded as nil, and the block returns a new one to save.
    # Then it's saved and linked with its EditSequence, name and TimeModified.
    # links: a page's rows from links_by_qb_id, to save a lookup per record.
    def import_record(qb_kind, qb_data, same_name: nil, links: nil)
      kind = qb_kind.to_s
      qb_id = self.class.qb_id_of(qb_data)
      raise ArgumentError, "import_record needs qb_data with a list_id or txn_id" if qb_id.empty?
      return held_skip(kind, qb_id) if links_held_reason

      modified = self.class.qb_time(qb_data["time_modified"])
      transaction(requires_new: true) do
        row = links ? links[qb_id] : family_link(kind, qb_id)
        next nil if older_than_saved?(row, modified)

        record = (row && row.record) || unclaimed_record(same_name) || (same_name && same_name.new)
        given = yield(record)
        record ||= given if given.is_a?(ActiveRecord::Base)
        next nil if given == :skip || record.nil?

        record.save!
        link(record, qb_kind: kind, qb_id: qb_id, edit_sequence: qb_data["edit_sequence"],
                     name: self.class.name_of(qb_data), time_modified: modified)
        record
      end
    end

    # Marks the QuickBooks record gone (an entry of a deleted notification: its list_id or txn_id,
    # and time_deleted) deleted on this connection, in one transaction: its link, or a bare new one,
    # loses your record and keeps deleted_at, so data modified before it is skipped from then on.
    # The block gets the record it held (not called for none); :skip undoes it all. With since (the
    # sync's start), a record made since then under the same name (re-added in QuickBooks, so a
    # new ListID) gives its values and link back to the old one, and goes. Returns the old record.
    def delete_record(qb_kind, gone, since: nil)
      kind = qb_kind.to_s
      qb_id = self.class.qb_id_of(gone)
      raise ArgumentError, "delete_record needs an entry with a list_id or txn_id" if qb_id.empty?
      return held_skip(kind, qb_id) if links_held_reason

      deleted_at = self.class.qb_time(gone["time_deleted"]) || Time.now
      # Its own savepoint, so false (Rollback) undoes it inside the job's transaction too.
      transaction(requires_new: true) do
        row = family_link(kind, qb_id) || quickbooks_records.build(qb_kind: kind, qb_id: qb_id)
        next nil if deletion_older?(row, deleted_at)
        # A link waiting for its check or your review is LinkCheck's to settle, as its pages are.
        next nil if row.persisted? && (row.stale_since || row.review_since)

        record = row.record
        name = row.name || self.class.name_of(gone)
        row.assign_attributes(record_type: nil, record_id: nil, deleted_at: deleted_at, name: name,
                              stale_since: nil, missing_since: nil, review_since: nil, review_name: nil)
        row.save!
        next nil unless record
        raise ActiveRecord::Rollback if block_given? && yield(record) == :skip

        take_back_twin(row, record, since) if since
        record
      end
    end

    # This connection's links for qb_ids in kind's family, current or not, by qb_id: one query.
    def links_by_qb_id(qb_kind, qb_ids)
      family = QuickbooksRecord.family_for(qb_kind)
      ids = qb_ids.map(&:to_s).reject(&:empty?).uniq
      return {} if ids.empty?

      quickbooks_records.where(list: family, qb_id: ids).to_a.index_by(&:qb_id)
    end

    # A record's ListID, else its TxnID, as text.
    def self.qb_id_of(data)
      return "" unless data.is_a?(Hash)

      list_id = data["list_id"].to_s
      list_id.empty? ? data["txn_id"].to_s : list_id
    end

    # The name a link keeps: FullName, else Name, else RefNumber.
    def self.name_of(data)
      [data["full_name"], data["name"], data["ref_number"]].find { |value| !value.to_s.empty? }
    end

    # A QuickBooks time (with its offset) as an instant, or nil.
    def self.qb_time(value)
      return value if value.nil? || value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

      Time.iso8601(value.to_s)
    rescue ArgumentError
      begin
        Time.parse(value.to_s)
      rescue ArgumentError
        nil
      end
    end

    # Made before the customer last switched this connection to another company file: the old file's.
    def before_company_file_change?(row)
      !company_file_changed_at.nil? && !row.created_at.nil? && row.created_at < company_file_changed_at
    end

    # record's QuickBooks id for kind on this connection, or nil: its link of that kind, else,
    # outside the name family, its one link in that kind's family (an item linked as
    # item_service, asked for as item or item_non_inventory). In the name family each kind is its
    # own QuickBooks record (a customer and a vendor are two names), so a customer's id is never
    # handed out as a vendor's. Raises ArgumentError when the family has several and none is that
    # kind.
    def qb_id_for(record, qb_kind:)
      row = linked_row(record, qb_kind)
      row && row.qb_id
    end

    # The external_guid record's add was stamped with (braces, upper case, as QuickBooks writes
    # it), from the same link qb_id_for reads, or nil: no link, or one that didn't come from an
    # add's answer. What resolve_transaction takes as external_guid to tell candidates apart.
    def qb_guid_for(record, qb_kind:)
      row = linked_row(record, qb_kind)
      row && row.external_guid
    end

    # The current link qb_id_for and qb_guid_for read.
    def linked_row(record, kind)
      type, id = self.class.key_for(record)
      mine = quickbooks_records.current.where(record_type: type, record_id: id)
      exact = mine.find_by(qb_kind: kind.to_s)
      family = QuickbooksRecord.family_for(kind)
      return exact if exact || family == "name"

      only_one(mine.where(list: family), "#{type} #{id}'s #{kind}")
    end
    private :linked_row

    # Its links still to be checked against the company file it opens now.
    def stale_links
      quickbooks_records.stale
    end

    # Its links the company file it opens now doesn't have: unused, checked again on the next change.
    def missing_links
      quickbooks_records.missing
    end

    # Its links the new company file has under another name: unused until confirm_link or reject_link.
    def review_links
      quickbooks_records.under_review
    end

    # At most this many show in the review_links partial, oldest first.
    REVIEW_LINKS_SHOWN = 100

    # While record's link here waits for its check, nothing is sent for it (Operation.start and
    # Request.queue raise LinkBeingChecked), so a record already in QuickBooks isn't added again.
    def checking_link?(record)
      own_links(record).stale.exists?
    end

    # While record's link here waits for your decision (review_links), nothing is sent for it either
    # (LinkNeedsReview).
    def link_under_review?(record)
      own_links(record).under_review.exists?
    end

    # A held record first makes sure its links' check is going (LinkCheck.revive), in case the last
    # one failed or was lost.
    def wait_for_link_check!(record, what)
      stale_kinds = own_links(record).stale.distinct.pluck(:qb_kind)
      unless stale_kinds.empty?
        LinkCheck.revive(self, stale_kinds)
        stale_kinds = own_links(record).stale.distinct.pluck(:qb_kind)
      end
      unless stale_kinds.empty?
        raise LinkBeingChecked, "QuBe Sync: #{record.class.name} #{record.id}'s link on connection #{id} is being " \
                                "checked on its new company file; send #{what} again once it's settled"
      end
      return unless link_under_review?(record)

      raise LinkNeedsReview, "QuBe Sync: #{record.class.name} #{record.id}'s link on connection #{id} has another " \
                             "name on its new company file; confirm_link or reject_link it, then send #{what} again"
    end

    # A link under review is the same record after all: current again, with the name QuickBooks has.
    def confirm_link(link)
      transaction do
        link = own_review_link(link)
        link.update!(name: link.review_name.nil? ? link.name : link.review_name, review_since: nil, review_name: nil,
                     missing_since: nil, stale_since: nil)
        link
      end
    end

    # A link under review isn't the same record: kept as missing, so the record is matched by name
    # (or added) when it's next sent.
    def reject_link(link)
      transaction do
        link = own_review_link(link)
        link.update!(review_since: nil, review_name: nil, missing_since: Time.now)
        link
      end
    end

    # Queues the checks of its stale links (QubeRails::LinkCheck), when it's connected and has any.
    # The engine does this on its events; call it to start them again after a check failed.
    def check_stale_links
      LinkCheck.start(self)
    end

    # Where record stands with QuickBooks on this connection for operation (its SLUG): a
    # QubeRails::SyncStatus, worked out from its runs and its link, never stored.
    def sync_status(record, operation:)
      SyncStatus.for(self, record, operation: operation)
    end

    # Your records in scope (a model or a relation) with a QuickBooks link on this connection, or
    # without one: for list pages and filters, one query each. They join on
    # qube_quickbooks_records' record index, by your table's primary key as text.
    def in_quickbooks(scope)
      scope.where(linked_here(scope))
    end

    def not_in_quickbooks(scope)
      scope.where.not(linked_here(scope))
    end

    # Your records in scope whose run of operation on this connection is waiting for your user's
    # answer, or still on its way (starting or running): their latest run, since a start returns
    # the run that hasn't ended rather than starting another.
    def needing_answer(scope, operation:)
      scope.where(run_here(scope, operation, %w[awaiting_input]))
    end

    def sending(scope, operation:)
      scope.where(run_here(scope, operation, %w[starting running]))
    end

    # Your record linked to that QuickBooks id, or nil.
    def find_linked(qb_id, qb_kind: nil)
      row = quickbooks_record(qb_id, qb_kind: qb_kind)
      row && row.record
    end

    # The current (not stale) row for that QuickBooks id (with its kind, edit_sequence and name), or nil. With a kind,
    # it's looked up in that kind's family; without one, in every family, and an id found in more
    # than one (the same counter value is a customer and an account) raises ArgumentError, so the
    # caller says which kind it means.
    def quickbooks_record(qb_id, qb_kind: nil)
      rows = quickbooks_records.current.where(qb_id: qb_id.to_s)
      return rows.find_by(list: QuickbooksRecord.family_for(qb_kind)) if qb_kind

      only_one(rows, "QuickBooks id #{qb_id}")
    end

    private

    # This connection's link for that id in kind's family, in any state.
    def family_link(kind, qb_id)
      quickbooks_records.lock.find_by(list: QuickbooksRecord.family_for(kind), qb_id: qb_id)
    end

    def held_skip(kind, qb_id)
      QubeRails.logger.info("QuBe Sync: connection #{id}: skipped #{kind} #{qb_id}: #{links_held_reason}")
      nil
    end

    # Data to skip: its link waits for a check, or it was modified before the deletion or the data
    # saved (a tie is saved). Data modified after a deletion revives the id (QuickBooks doesn't
    # reuse ListIDs, so it shouldn't happen). A link the check found missing takes any data.
    def older_than_saved?(row, modified)
      return false if row.nil?
      return true if row.stale? || row.under_review?
      return modified.nil? || modified < row.deleted_at if row.deleted?
      return false if row.missing? || row.qb_time_modified.nil? || modified.nil?

      modified < row.qb_time_modified
    end

    # A deletion older than the data saved since (the id re-added), or than the one marked already.
    def deletion_older?(row, deleted_at)
      return deleted_at <= row.deleted_at if row.deleted?

      !row.qb_time_modified.nil? && deleted_at < row.qb_time_modified
    end

    # The one record in same_name that isn't in use, or nil.
    def unclaimed_record(same_name)
      return nil if same_name.nil?

      found = same_name.limit(2).to_a
      found.size == 1 && !in_use?(found.first) ? found.first : nil
    end

    # Linked on another connection (another company file's), or current here.
    def in_use?(record)
      type, record_id = self.class.key_for(record)
      links = QuickbooksRecord.where(record_type: type, record_id: record_id)
      links.where.not(connection_id: id).exists? || links.where(connection_id: id).current.exists?
    end

    # The twin a sync made for a record deleted and re-added in QuickBooks: linked here since the
    # sync started, in the same family, with the deleted one's name. record takes its values and its
    # link, and the twin goes. Something that refers to the twin keeps both, and that's logged.
    def take_back_twin(row, record, since)
      return if row.name.to_s.empty?

      type, record_id = self.class.key_for(record)
      return if record.destroyed?

      twin_row = quickbooks_records.current.where(qb_kind: row.qb_kind, name: row.name, record_type: type)
                                   .where.not(record_id: record_id).where("created_at >= ?", since)
                                   .order(:id).first
      twin = twin_row && twin_row.record
      return unless twin
      # Only a record the sync made: without created_at, none is known to be.
      return unless twin.respond_to?(:created_at) && twin.created_at && twin.created_at >= since

      transaction(requires_new: true) do
        values = twin.attributes.except(twin.class.primary_key, "created_at", "updated_at")
        twin.destroy!
        record.update!(values)
        twin_row.update!(record_type: type, record_id: record_id)
      end
      QubeRails.logger.info("QuBe Sync: connection #{id}: #{type} #{record_id} took #{row.qb_kind} " \
                            "#{twin_row.qb_id} back from #{twin.class.name} #{twin.id}")
    rescue ActiveRecord::ActiveRecordError => e
      QubeRails.logger.warn("QuBe Sync: connection #{id}: kept #{twin.class.name} #{twin.id} beside " \
                            "#{type} #{record_id}: #{e.class}")
    end

    def own_links(record)
      type, id = self.class.key_for(record)
      quickbooks_records.where(record_type: type, record_id: id)
    end

    def own_review_link(link)
      # Locked, so two settles of one link at once can't both take it.
      row = review_links.lock.find_by(id: link.respond_to?(:id) ? link.id : link)
      raise ArgumentError, "QuBe Sync: link #{link.inspect} isn't under review on connection #{id}" unless row

      row
    end

    # The record's own link is a different row from the one holding this qb_id, so it gives way.
    def replaced?(mine, by:)
      !mine.nil? && !by.nil? && by.id != mine.id
    end

    # This qb_id was linked to another of your records.
    def moved?(taken, to:)
      !taken.nil? && !taken.record_id.nil? && [taken.record_type, taken.record_id] != to
    end

    def same_url?(made)
      made["webhook_url"].to_s.chomp("/") == webhook_url
    end

    def made_for_this_row?(made)
      return false if made["id"].to_s.empty?
      return false unless same_url?(made)
      return false unless unclaimed?(made)
      return false unless name.to_s.empty? || made["name"] == name

      made_at = parse_time(made["created_at"])
      return false unless made_at && created_at

      made_at >= created_at - CLOCK_SKEW_SECONDS
    end

    # Nobody can have set it up: it has never connected, or it's simulated and connected itself
    # when it was made. Either way, only the lost answer to the create carried its setup link.
    def unclaimed?(made)
      made["last_connected_at"].nil? || made["type"] == "simulated"
    end

    def parse_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    # EXISTS a link on this connection for each row of scope's table.
    def linked_here(scope)
      model = scope.all.klass
      QuickbooksRecord.current.where(connection_id: id, record_type: model.base_class.name)
                      .where("qube_quickbooks_records.record_id = #{id_as_text(model, QuickbooksRecord)}")
                      .arel.exists
    end

    # EXISTS a run of operation on this connection, in one of states, for each row of scope's
    # table.
    def run_here(scope, operation, states)
      model = scope.all.klass
      Run.where(connection_id: id, operation: operation.to_s, record_type: model.base_class.name,
                state: states)
         .where("qube_runs.record_id = #{id_as_text(model, Run)}")
         .arel.exists
    end

    # The app's primary key as the text the engine keeps ids as (integer or UUID alike), to
    # compare with engine_model's record_id. Elsewhere a VARCHAR, which compares without padding.
    # MySQL casts only to CHAR, in the connection's collation, which can differ from the
    # column's (an "illegal mix of collations"), so it's given the column's.
    def id_as_text(model, engine_model)
      db = model.connection
      column = "#{db.quote_table_name(model.table_name)}.#{db.quote_column_name(model.primary_key)}"
      return "CAST(#{column} AS VARCHAR(255))" unless mysql?(db)

      collation = engine_model.columns_hash["record_id"].collation
      return "CAST(#{column} AS CHAR)" unless collation

      "CONVERT(CAST(#{column} AS CHAR) USING #{collation.split("_").first}) COLLATE #{collation}"
    end

    def mysql?(db)
      db.adapter_name.match?(/mysql|trilogy/i)
    end

    def only_one(scope, what)
      rows = scope.limit(2).to_a
      if rows.size > 1
        kinds = scope.pluck(:qb_kind).sort.join(", ")
        raise ArgumentError, "QuBe Sync: #{what} is linked as more than one kind (#{kinds}): pass qb_kind:"
      end
      rows.first
    end
  end
end
