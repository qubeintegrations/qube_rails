# frozen_string_literal: true

# For a sync's saves (QubeRails::Sync): the TimeModified of the QuickBooks data last saved, so older
# data is skipped, the deletion's TimeDeleted, which marks a link deleted, and a run's records
# that failed to import, so the next sync starts over.
class AddQubeQuickbooksRecordSyncColumns < ActiveRecord::Migration[5.2]
  def change
    add_column :qube_quickbooks_records, :qb_time_modified, :datetime
    add_column :qube_quickbooks_records, :deleted_at, :datetime
    add_column :qube_runs, :import_failures, :integer
  end
end
