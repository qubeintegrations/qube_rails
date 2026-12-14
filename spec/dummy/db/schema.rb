# frozen_string_literal: true

# The app's own tables, with no QuBe columns: the engine's migration (loaded after this, in
# rails_helper) adds its three.
ActiveRecord::Schema.define do
  create_table :accounts, force: true do |t|
    t.string :name
  end

  create_table :invoices, force: true do |t|
    t.integer :account_id
    t.integer :customer_id
    t.string :number
    t.string :status
    t.datetime :issued_at
    t.string :ref_number
  end

  create_table :customers, force: true do |t|
    t.integer :account_id
    t.string :name
    t.string :email
  end

  create_table :items, force: true do |t|
    t.string :name
  end

  # A sync's records (QubeRails::Sync): customers and items as QuickBooks lists them, and orders
  # that refer to a customer.
  create_table :qb_customers, force: true do |t|
    t.integer :account_id
    t.string :name
    t.string :full_name
    t.string :email
    t.timestamps
  end

  create_table :qb_items, force: true do |t|
    t.integer :account_id
    t.string :name
    t.string :full_name
    t.decimal :price, precision: 15, scale: 5 # QuickBooks PRICETYPE; MySQL defaults to scale 0
    t.boolean :active, default: true, null: false
    t.timestamps
  end

  create_table :qb_orders, force: true do |t|
    t.integer :qb_customer_id
  end

  create_table :invoice_lines, force: true do |t|
    t.integer :invoice_id
    t.integer :item_id
    t.string :description
    t.decimal :amount, precision: 15, scale: 2 # QuickBooks AMTTYPE
  end
end
