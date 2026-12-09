# frozen_string_literal: true

module QubeRails
  # Saves a pull_changes sync's records: include it in the sync's Operation and write import
  # (required), same_name and deleted. README, "Saving a sync".
  #
  #   class SyncCustomers < QubeRails::Operation
  #     include QubeRails::Sync
  #     workflow "pull_changes"
  #
  #     def same_name(qb_kind, qb_data)
  #       record.customers.where(name: qb_data["full_name"])
  #     end
  #
  #     def import(qb_kind, qb_data, customer)
  #       customer.assign_attributes(name: qb_data["full_name"], email: qb_data["email"])
  #     end
  #   end
  module Sync
    # A page's records are imported, a deleted notification's entries deleted (each by its type);
    # the rest go to Operation#notification. An old company file's run saves nothing.
    def notification(event)
      return log_event(event) if connection.links_held_reason

      data = event["data"].is_a?(Hash) ? event["data"] : {}
      case event["name"]
      when "page" then import_page(data)
      when "deleted" then delete_entries(data)
      else super
      end
    end

    # Returned by import to skip a record, and by deleted to undo a deletion.
    SKIP = :skip

    # After the sync mark moves: while links wait for their check or your review, their pages were
    # skipped, and a record that failed to import was left out, so the next sync starts over.
    def ended(event)
      super
      links = connection.quickbooks_records
      return unless run.import_failures.to_i.positive? || links.stale.or(links.under_review).exists?

      QubeRails::SyncMark.where(connection_id: connection.id, workflow: self.class::WORKFLOW.to_s).delete_all
    end

    # One record of a page: Connection#import_record with your same_name and import.
    def import_one(qb_kind, qb_data, links: nil)
      connection.import_record(qb_kind, qb_data, same_name: same_name(qb_kind, qb_data), links: links) do |found|
        import(qb_kind, qb_data, found)
      end
    end

    # One deleted entry: Connection#delete_record with your deleted, and twins since the run began.
    def delete_one(qb_kind, gone)
      connection.delete_record(qb_kind, gone, since: run.created_at) { |found| deleted(qb_kind, found) }
    end

    # Your records of qb_kind under qb_data's name: the one no link holds is adopted. Nil adopts none.
    def same_name(_qb_kind, _qb_data)
      nil
    end

    # Fills record (yours, unsaved changes allowed) from qb_data; :skip skips it. record is nil
    # when it's unlinked and same_name is nil: return a new one.
    def import(_qb_kind, _qb_data, _record)
      raise NotImplementedError, "#{self.class.name}#import(qb_kind, qb_data, record) isn't written yet"
    end

    # What a deletion means for your record; the link is already marked. :skip undoes the deletion.
    def deleted(_qb_kind, _record)
      nil
    end

    private

    def import_page(data)
      qb_kind = data["kind"].to_s
      records = Array(data["records"]).select { |qb_data| qb_data.is_a?(Hash) }
      return if qb_kind.empty? || records.empty?

      # A ListID twice in a page: its last.
      records = records.reverse.uniq { |qb_data| Connection.qb_id_of(qb_data) }.reverse
      links = connection.links_by_qb_id(qb_kind, records.map { |qb_data| Connection.qb_id_of(qb_data) })
      records.each { |qb_data| import_isolated(qb_kind, qb_data, links) }
    end

    # One record's failure (a validation, your import raising) leaves the page's others saved: it's
    # logged and counted on the run, and the next sync starts over.
    def import_isolated(qb_kind, qb_data, links)
      import_one(qb_kind, qb_data, links: links)
    rescue NotImplementedError
      raise
    rescue StandardError => e
      QubeRails.logger.error("QuBe Sync: #{self.class.name} run #{run.id}: couldn't import #{qb_kind} " \
                             "#{Connection.qb_id_of(qb_data)}: #{e.class}: #{e.message}")
      run.class.where(id: run.id).update_all(["import_failures = COALESCE(import_failures, 0) + 1"])
      run.import_failures = run.import_failures.to_i + 1
    end

    def delete_entries(data)
      (Array(data["lists"]) + Array(data["transactions"])).each do |gone|
        next unless gone.is_a?(Hash)

        if gone["type"].to_s.empty?
          QubeRails.logger.warn("QuBe Sync: #{self.class.name} run #{run.id}: a deleted entry has no type; skipped")
          next
        end
        delete_one(gone["type"].to_s, gone)
      end
    end
  end
end
