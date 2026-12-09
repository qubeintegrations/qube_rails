# frozen_string_literal: true

module QuickbooksDesktop
  # A pull_changes sync on QubeRails::Sync: its record is the account, whose customers and items
  # it saves.
  class SyncLists < QubeRails::Operation
    include QubeRails::Sync

    WORKFLOW = "pull_changes"
    SLUG = "sync_lists"

    def self.calls
      @calls ||= []
    end

    def same_name(qb_kind, qb_data)
      if qb_kind == "customer"
        QbCustomer.where(account_id: record.id, full_name: qb_data["full_name"])
      else
        QbItem.where(account_id: record.id, name: qb_data["name"])
      end
    end

    # Jobs (a full name under a customer's) are skipped.
    def import(qb_kind, qb_data, found)
      if qb_kind == "customer"
        return :skip if qb_data["full_name"].to_s.include?(":")

        found.assign_attributes(name: qb_data["name"], full_name: qb_data["full_name"], email: qb_data["email"])
      else
        found.assign_attributes(name: qb_data["name"], full_name: qb_data["full_name"],
                                price: qb_data["price"], active: qb_data["is_active"] != false)
      end
    end

    def deleted(qb_kind, found)
      self.class.calls << [:deleted, qb_kind, found]
      found.update!(active: false) unless qb_kind == "customer"
    end

    def ended(event)
      super
      self.class.calls << [:ended]
    end
  end
end
