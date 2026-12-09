# frozen_string_literal: true

# A link's QuickBooks kind is qb_kind, as the engine's arguments name it.
class RenameQubeQuickbooksRecordsKind < ActiveRecord::Migration[5.2]
  def change
    rename_column :qube_quickbooks_records, :kind, :qb_kind
  end
end
