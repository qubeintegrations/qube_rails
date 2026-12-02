# frozen_string_literal: true

QubeRails::Engine.routes.draw do
  # A "Connect QuickBooks Desktop" button posts here (with an optional name), for a new
  # connection; a connection's "Set up again" posts to its onboarding. QuBe Sync's setup doesn't
  # come back to your app: it tells the connection by webhook.
  post "quickbooks/connections", to: "connections#create", as: :connections
  post "quickbooks/connections/:id/onboarding", to: "connections#onboarding", as: :connection_onboarding
  # Its "Use a different company file": QuBe Sync's page for switching it to another file.
  post "quickbooks/connections/:id/company_file", to: "connections#company_file", as: :connection_company_file
  # A link the new company file has under another name, settled from the review_links partial.
  post "quickbooks/connections/:id/links/:link_id/confirm", to: "connections#confirm_link", as: :connection_confirm_link
  post "quickbooks/connections/:id/links/:link_id/reject", to: "connections#reject_link", as: :connection_reject_link
  delete "quickbooks/connections/:id", to: "connections#destroy", as: :connection

  # A page's "Send to QuickBooks" button: starts that operation (a config.operations slug) for
  # the record, with an optional connection_id (QubeRails::StartsController).
  post "operations/:operation/:id", to: "starts#create", as: :start_operation

  # Each run's webhook URL is QUBE_WEBHOOK_URL/runs/<run id> (QubeRails::Run#webhook_url), and a
  # connection's is QUBE_WEBHOOK_URL/connections/<connection id>.
  post "webhooks/qube/runs/:id", to: "webhooks#run_event", as: :run_webhook
  post "webhooks/qube/connections/:id", to: "webhooks#connection_event", as: :connection_webhook
  # A plain request's: QUBE_WEBHOOK_URL/requests/<id> (QubeRails::QueuedRequest#webhook_url).
  post "webhooks/qube/requests/:id", to: "webhooks#request_event", as: :request_webhook

  # A start QuBe Sync never confirmed, sent again, from the run status partial.
  post "qube/runs/:id/retry_start", to: "runs#retry_start", as: :retry_start

  # A run that looks stuck, its latest event sent again, from the run status partial.
  post "qube/runs/:id/redeliver", to: "runs#redeliver", as: :redeliver

  # Your user's answer to a run's question, from the question partial, and a record field's
  # search.
  post "qube/questions/runs/:id", to: "questions#create", as: :question
  get "qube/questions/runs/:id/search", to: "questions#search", as: :question_search

  # Every screen with sample data, while config.storyboard is true: a search answered from the
  # samples, and a no-op every form posts to.
  get "qube/storyboard", to: "storyboard#index", as: :storyboard
  get "qube/storyboard/:screen", to: "storyboard#show", as: :storyboard_screen
  get "qube/storyboard/:screen/search", to: "storyboard#search", as: :storyboard_search
  post "qube/storyboard/:screen/answer", to: "storyboard#answer", as: :storyboard_answer
end
