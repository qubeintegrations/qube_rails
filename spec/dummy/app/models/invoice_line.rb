# frozen_string_literal: true

class InvoiceLine < ApplicationRecord
  belongs_to :invoice
  belongs_to :item, optional: true
end
