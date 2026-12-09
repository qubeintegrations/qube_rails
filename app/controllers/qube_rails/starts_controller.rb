# frozen_string_literal: true

module QubeRails
  # POST /operations/:operation/:id (start_operation_path), from a page's "Send to QuickBooks"
  # button: starts the operation for the record on the signed-in account's connection, then goes
  # back to the page. A second click gets the same run back (Operation.start). Behind your
  # sign-in and CSRF, as your ApplicationController (config.parent_controller) is.
  #
  # The slug only selects among config.operations; the record comes from the operation's
  # find_for_start(account, id) (records_for(account).find(id)), given the signed-in account
  # (config.current_account), so id is found only among that account's records. Each refusal goes to flash[:qube_rails_error], which the
  # qube_rails/error partial shows.
  class StartsController < QubeRails.config.parent_controller.constantize
    def create
      operation = operation_class
      return head(:not_found) unless operation

      account = QubeRails.config.current_account.call(self)
      unless account
        QubeRails.logger.warn("QuBe Sync: refused a start: config.current_account found no signed-in account")
        return head(:unauthorized)
      end

      record = operation.find_for_start(account, params[:id])
      connections = QubeRails::Connection.owned_by(account).order(:created_at, :id).to_a
      connection = connection_for_start(connections)
      return back_with_error(connection_error(connections)) unless connection
      if operation.adds_to_quickbooks? && connection.sync_status(record, operation: operation::SLUG).in_quickbooks?
        return back_with_error("start.already_added")
      end

      operation.start(record, connection)
      redirect_back fallback_location: "/", status: :see_other
    rescue MissingReference => e
      back_with_error("start.missing_reference", reason: e.message)
    rescue RealtimeRequired
      back_with_error("start.realtime_required")
    rescue LinkBeingChecked
      back_with_error("start.being_checked")
    rescue LinkNeedsReview
      back_with_error("start.needs_review")
    rescue OldFileWorkPending
      back_with_error("start.old_work")
    rescue Backend::APIError => e
      raise unless e.status.to_i.between?(400, 499)

      back_with_error("start.refused", status: e.status)
    rescue *Backend::NETWORK_ERRORS
      back_with_error("start.no_answer")
    end

    private

    # The Operation subclass config.operations names for the slug; nil for any other slug, or a
    # plain request's class. Never a constant from the param itself.
    def operation_class
      name = QubeRails.config.operations[params[:operation].to_s]
      klass = name && name.constantize
      klass if klass.is_a?(Class) && klass < QubeRails::Operation
    end

    # The account's only connected company file, or the connected one connection_id names.
    def connection_for_start(connections)
      connected = connections.select(&:connected?)
      named = params[:connection_id].to_s
      return connected.find { |connection| connection.id.to_s == named } unless named.empty?

      connected.first if connected.size == 1
    end

    def connection_error(connections)
      connections.any?(&:connected?) ? "start.several" : "start.no_connection"
    end

    def back_with_error(key, **options)
      flash[:qube_rails_error] = QubeRails.t(key, **options)
      redirect_back fallback_location: "/", status: :see_other
    end
  end
end
