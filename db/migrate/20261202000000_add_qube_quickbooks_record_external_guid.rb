# frozen_string_literal: true

# The external_guid an add was stamped with, kept beside its TxnID: QuickBooks doesn't keep
# reference numbers unique, and time entries have none, so resolve_transaction tells several
# candidates apart by it. Nil for a link that came from anything but an add's answer.
class AddQubeQuickbooksRecordExternalGuid < ActiveRecord::Migration[5.2]
  def change
    add_column :qube_quickbooks_records, :external_guid, :string, limit: 100
  end
end
