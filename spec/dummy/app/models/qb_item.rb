# frozen_string_literal: true

# An item a sync saves, of any item kind (QuickbooksDesktop::SyncLists).
class QbItem < ApplicationRecord
  belongs_to :account
end
