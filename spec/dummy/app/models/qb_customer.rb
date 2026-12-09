# frozen_string_literal: true

# A customer a sync saves (QuickbooksDesktop::SyncLists). An order that refers to one keeps it.
class QbCustomer < ApplicationRecord
  belongs_to :account
  has_many :qb_orders, dependent: :restrict_with_exception
end
