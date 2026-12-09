# frozen_string_literal: true

class Invoice < ApplicationRecord
  belongs_to :account
  belongs_to :customer, optional: true
  has_many :lines, class_name: "InvoiceLine"
end
