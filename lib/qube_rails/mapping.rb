# frozen_string_literal: true

module QubeRails
  # How an operation's record becomes its run's input; what an ending writes back is the operation's `on`.
  # Declare it in the operation with an `input` block (or name a QubeRails::Mapping subclass):
  #
  #   class CreateInvoice < QubeRails::Operation
  #     workflow "add_transaction"
  #     sends "invoice.create"
  #     model Invoice, includes: { lines: :item }
  #
  #     input do
  #       field "txn_date", from: "approved_at", as: :date
  #       field "memo", method: :memo
  #       ref "customer_ref", to: "customer", qb_kind: "customer", name: "name", required: true
  #       each "invoice_line_add", from: "lines" do
  #         field "amount", from: "total", as: :number
  #         ref "item_ref", to: "item", qb_kind: "item", name: "name"
  #       end
  #     end
  #
  #     on "added", link: "invoice", update: { number: "output.record.ref_number" }
  #   end
  #
  # With `sends`, paths are inside the operation's body (params); without, they're the input's,
  # and `within "update" do ... end` nests them. Paths read past a missing association (nil), and
  # the input leaves out nils. Every ref is linked back to its record when a "records"
  # notification or an ending names it. A `method:` helper, or a block, is the operation's: it
  # sees record, connection and run.
  class Mapping
    # The declarations an each's block makes, and the top level's.
    class Declarations
      attr_reader :entries

      def initialize
        @entries = []
        @prefix = []
      end

      def set(path, value)
        add(path) { |_mapping, _row| value }
      end

      # A value read from the record (from:), returned by an operation method (method:), or the
      # block's, given the row inside an each.
      def field(path, from: nil, as: nil, method: nil, root: nil, &block)
        unless [from, method, block].compact.length == 1
          raise ArgumentError, "QuBe Sync: #{path}: a field takes one of from:, method: or a block"
        end

        add(path) do |mapping, row|
          value =
            if method then mapping.call_helper(method, row)
            elsif block then mapping.evaluate(block, row)
            else Mapping.dig(mapping.scope(row, root), from)
            end
          Mapping.convert(value, as)
        end
      end

      # The QuickBooks id (or GUID) linked to the record at `of` on the run's connection.
      def qb_id(path, qb_kind:, of: nil, as: nil, root: nil)
        linked(path, of, root, guid: false) do |mapping, owner|
          Mapping.convert(mapping.connection.qb_id_for(owner, qb_kind: qb_kind), as)
        end
      end

      def qb_guid(path, qb_kind:, of: nil, root: nil)
        linked(path, of, root, guid: true) do |mapping, owner|
          mapping.connection.qb_guid_for(owner, qb_kind: qb_kind)
        end
      end

      # The record at `to` as a reference: its ListID on the run's connection, else its name.
      # linked: true sends only the ListID, for a record that must already be in QuickBooks
      # (one your app imports from it): one that isn't linked raises MissingReference.
      def ref(path, to:, qb_kind:, name: nil, required: false, linked: false, root: nil)
        raise ArgumentError, "QuBe Sync: #{path}: a linked ref is sent by its ListID, not a name" if linked && name

        key = path.to_s.split(".").last
        owner = ->(mapping, row) { Mapping.dig(mapping.scope(row, root), to) }
        add(path, link: owner) do |mapping, row|
          record = owner.call(mapping, row)
          value = mapping.quickbooks_ref(record, qb_kind: qb_kind, name: name && Mapping.dig(record, name))
          raise MissingReference, "#{key}: #{to} isn't linked to QuickBooks yet" if value.nil? && linked && record
          if value.nil? && required
            raise MissingReference, "#{key}: #{to} has no QuickBooks link and no name"
          end

          value
        end
      end

      # A list, one element per row at `from`; the block's paths are relative to the row.
      def each(path, from:, root: nil, &block)
        inner = Declarations.new
        inner.instance_eval(&block)
        @entries << { path: @prefix + Mapping.segments(path), each: inner,
                      rows: ->(mapping, row) { Array(Mapping.dig(mapping.scope(row, root), from)) } }
      end

      # The block's paths under `path`: within "update" do field "memo", ... end is update.memo.
      def within(path, &block)
        outer = @prefix
        @prefix = outer + Mapping.segments(path)
        instance_eval(&block)
      ensure
        @prefix = outer
      end

      # A record for the run to add when QuickBooks has none by its name: left out once the record
      # at `from` is linked on the connection. add: and fields: name the record's own fields.
      # Or method: an operation method that returns an array of adds ({ kind:, add:, fields: }), or nil.
      def adds(kind = nil, from: nil, add: nil, fields: {}, root: nil, method: nil)
        if method
          raise ArgumentError, "QuBe Sync: adds takes method: alone" if kind || from || add

          return @entries << { adds: { method: method } }
        end
        raise ArgumentError, "QuBe Sync: adds needs a kind, from: and add:, or method:" unless kind && from && add

        @entries << { adds: { kind: kind.to_s, from: from, root: root, add: add, fields: fields } }
      end

      private

      def add(path, link: nil, &value)
        @entries << { path: @prefix + Mapping.segments(path), value: value, link: link }
      end

      def linked(path, of, root, guid:)
        owner = ->(mapping, row) { of ? Mapping.dig(mapping.scope(row, root), of) : mapping.scope(row, root) }
        segments = @prefix + Mapping.segments(path)
        # A ref's ListID is linked back as the ref is.
        ref_id = !guid && segments.length > 1 && segments[-1] == "list_id" && segments[-2].end_with?("_ref")
        value = lambda do |mapping, row|
          record = owner.call(mapping, row)
          record && yield(mapping, record)
        end
        @entries << { path: segments, value: value, link: ref_id ? owner : nil,
                      link_path: ref_id ? segments[0..-2] : nil }
      end
    end

    class << self
      def declarations
        @declarations ||= Declarations.new
      end

      def set(path, value)
        declarations.set(path, value)
      end

      def field(path, **options, &block)
        declarations.field(path, **options, &block)
      end

      def qb_id(path, **options)
        declarations.qb_id(path, **options)
      end

      def qb_guid(path, **options)
        declarations.qb_guid(path, **options)
      end

      def ref(path, **options)
        declarations.ref(path, **options)
      end

      def each(path, **options, &block)
        declarations.each(path, **options, &block)
      end

      def within(path, &block)
        declarations.within(path, &block)
      end

      def adds(kind = nil, **options)
        declarations.adds(kind, **options)
      end

      def segments(path)
        path.to_s.split(".")
      end

      # Reads a dotted path through records and hashes, past a nil.
      def dig(value, path)
        return value if path.nil? || path.to_s.empty?

        segments(path).reduce(value) do |current, segment|
          if current.nil? then nil
          elsif current.is_a?(Hash) then current.key?(segment) ? current[segment] : current[segment.to_sym]
          else current.public_send(segment)
          end
        end
      end

      # The value at an event's dotted path ("output.record.txn_id"), converted as `as` says.
      def event_value(event, path, as = nil)
        first, *rest = segments(path)
        value = event[first]
        value = rest.empty? ? value : (value.is_a?(Hash) ? value.dig(*rest) : nil)
        convert(value, as)
      end

      def convert(value, as)
        return value if value.nil? || as.nil?

        case as.to_sym
        when :string then value.to_s
        when :number then Float(value, exception: false)
        when :integer then Float(value, exception: false)&.to_i
        when :date then value.respond_to?(:to_date) ? value.to_date&.iso8601 : value
        else raise ArgumentError, "QuBe Sync: as: #{as.inspect} isn't one of :string, :number, :integer, :date"
        end
      end
    end

    attr_reader :operation

    def initialize(operation)
      @operation = operation
    end

    def record
      operation.record
    end

    def run
      operation.run
    end

    def connection
      operation.connection
    end

    def quickbooks_ref(app_record, qb_kind:, name: nil)
      operation.quickbooks_ref(app_record, qb_kind: qb_kind, name: name)
    end

    # The input's fields (the body's, with sends), nils left out.
    def body
      build(self.class.declarations, record)
    end

    # Each record the run adds when QuickBooks has none by its name.
    def quickbooks_adds
      self.class.declarations.entries.flat_map do |entry|
        add = entry[:adds]
        next [] unless add
        next Array(helper(add[:method])) if add[:method]

        owner = Mapping.dig(scope(record, add[:root]), add[:from])
        next [] if owner.nil? || connection.qb_id_for(owner, qb_kind: add[:kind])

        [{ kind: add[:kind], add: add_fields(owner, add[:add]), fields: add_fields(owner, add[:fields]) }]
      end
    end

    # Links each ref the event names (a "records" notification's, an ending's) to its record.
    def link_refs(event)
      operation.link_references(event) { |path, _entry| linked_record(path) }
    end

    # The app record a path the run names stands for: "customer_ref", "invoice_line_add.0.item_ref".
    def linked_record(path)
      refs_in(self.class.declarations.entries, record, []).each do |ref_path, owner|
        return owner.call if ref_path == path
      end
      nil
    end

    def call_helper(name, row)
      row.equal?(record) ? helper(name) : helper(name, row)
    end

    # A block runs on the operation, given the row inside an each.
    def evaluate(block, row)
      block.arity.zero? ? operation.instance_exec(&block) : operation.instance_exec(row, &block)
    end

    # A helper the mapping class defines, else the operation's (never Object's or Kernel's).
    def helper(name, *args)
      own =
        begin
          self.class.instance_method(name).owner < Mapping
        rescue NameError
          false
        end
      own ? send(name, *args) : operation.send(name, *args)
    end

    def scope(row, root)
      root.to_s == "record" ? record : row
    end

    # Everything else is the operation's: record, connection, run, quickbooks_ref and its helpers.
    def method_missing(name, *args, &block)
      operation.respond_to?(name, true) ? operation.send(name, *args, &block) : super
    end
    ruby2_keywords(:method_missing)

    def respond_to_missing?(name, include_private = false)
      operation.respond_to?(name, true) || super
    end

    private

    def build(declarations, row)
      declarations.entries.each_with_object({}) do |entry, tree|
        next unless entry[:path]

        value =
          if entry[:each]
            entry[:rows].call(self, row).map { |element| build(entry[:each], element) }
          else
            entry[:value].call(self, row)
          end
        put(tree, entry[:path], value) unless value.nil?
      end
    end

    def put(tree, segments, value)
      *parents, last = segments
      inner = parents.reduce(tree) { |node, segment| node[segment.to_sym] ||= {} }
      inner[last.to_sym] = value
    end

    def add_fields(owner, fields)
      fields.each_with_object({}) do |(field, source), kept|
        value =
          if source.is_a?(Hash) then Mapping.convert(Mapping.dig(owner, source[:from]), source[:as])
          else Mapping.dig(owner, source)
          end
        kept[field.to_sym] = value unless value.nil?
      end
    end

    # [path, -> { app record }] for every ref, each row's under its index. A leading params is
    # dropped, as the run names a body's paths.
    def refs_in(entries, row, prefix)
      entries.flat_map do |entry|
        next [] unless entry[:path]

        segments = entry[:link_path] || entry[:path]
        segments = segments.drop(1) if prefix.empty? && segments.first == "params"
        if entry[:each]
          entry[:rows].call(self, row).each_with_index.flat_map do |element, index|
            refs_in(entry[:each].entries, element, prefix + segments + [index.to_s])
          end
        elsif entry[:link]
          [[(prefix + segments).join("."), -> { entry[:link].call(self, row) }]]
        else
          []
        end
      end
    end
  end
end
