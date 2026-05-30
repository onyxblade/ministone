# frozen_string_literal: true

require "prism"
require "set"

module Ministone
  # A DSL base. A Scope keeps literals as plain Ruby values and dispatches a
  # call to the receiver's *own real method* via public_send, but only where the
  # scope has `permit`-ted that method on that class, e.g.:
  #
  #   class Calc < Ministone::Scope
  #     permit self    => %i[probe],          # the scope's own public methods
  #            Integer => %i[+ - *],          # real Integer#+ etc.
  #            String  => %i[upcase downcase]  # real String#upcase etc.
  #
  #     def probe(value) = (@probed = value; self)
  #   end
  #
  #   Calc.new.evaluate("probe('foo'.upcase)")  # => probed == "FOO"
  #
  # SAFETY. A Scope never evals: it parses with Prism and tree-walks. The permit
  # allowlist is the security boundary -- only listed methods are reachable.
  # public_send adds defense in depth (it cannot reach private/protected methods,
  # so this class's own walk internals below, and escapes like Kernel#eval, are
  # unreachable even if a name slipped through). `permit` also refuses a fixed
  # set of public reflection escapes (FORBIDDEN). What it does NOT guard against
  # is resource-exhaustion methods (`**`, String#*, ...) or methods whose return
  # value's own permitted methods compose into an escape; for untrusted input the
  # author must keep the list to safe, data-only methods.
  class Scope
    # Public reflection/eval escapes that `permit` refuses outright. Not the
    # boundary (the allowlist is) and not exhaustive -- just a footgun guard so
    # an author cannot accidentally hand the DSL arbitrary dispatch.
    FORBIDDEN = Set.new(%i[
      send __send__ public_send
      eval instance_eval instance_exec class_eval module_eval class_exec module_exec
      method public_method singleton_method methods
      define_method define_singleton_method
      instance_variable_get instance_variable_set instance_variable_defined?
      class singleton_class binding object_id __id__
    ]).freeze

    class << self
      # Class => Set of method names callable from the DSL on a receiver of that
      # class (or a subclass), inherited from ancestors.
      def permits
        @permits ||=
          if superclass.respond_to?(:permits)
            superclass.permits.transform_values(&:dup)
          else
            {}
          end
      end

      # Whitelist real methods, e.g. `permit String => %i[upcase], Integer => :+`.
      # Key by the scope's own class (`permit self => ...`) to expose the scope's
      # own public methods to bare calls. See the class docstring for the safety
      # contract.
      def permit(mapping)
        mapping.each do |klass, names|
          raise ArgumentError, "permit key must be a Module, got #{klass.inspect}" unless klass.is_a?(Module)

          names = Array(names).map(&:to_sym)
          unsafe = names.select { |name| FORBIDDEN.include?(name) }
          raise ArgumentError, "refusing to permit unsafe method(s): #{unsafe.join(', ')}" unless unsafe.empty?

          (permits[klass] ||= Set.new).merge(names)
        end
        self
      end

      # Does this scope permit `name` on a (native or Scope) value of value_class?
      def permitted?(value_class, name)
        permits.any? { |klass, names| value_class <= klass && names.include?(name) }
      end
    end

    # Interpret a chunk of DSL source with self as the top-level scope. Returns
    # the value of the last statement (self for an empty source).
    def evaluate(source)
      result = Prism.parse(source)
      raise Error, "parse failed: #{format_parse_errors(result)}" if result.failure?

      interpret_statements(result.value.statements)
    end

    protected

    def interpret_statements(node)
      value = self
      node.body.each { |stmt| value = interpret(stmt) }
      value
    end

    # Literals are plain Ruby values. A literal therefore cannot be a call
    # receiver unless its class was `permit`-ted (then a permitted real method
    # runs on it).
    def interpret(node)
      case node
      when Prism::CallNode then interpret_call(node)
      when Prism::ParenthesesNode then node.body ? interpret_statements(node.body) : self
      when Prism::IntegerNode, Prism::FloatNode then node.value
      when Prism::StringNode then node.unescaped
      when Prism::SymbolNode then node.unescaped.to_sym
      when Prism::TrueNode then true
      when Prism::FalseNode then false
      when Prism::NilNode then nil
      when Prism::ArrayNode then node.elements.map { |e| interpret(e) }
      when Prism::HashNode then interpret_hash(node)
      else
        raise Error, "unsupported syntax #{node.type} at #{location(node)}"
      end
    end

    def interpret_call(node)
      raise Error, "safe navigation (&.) is not supported at #{location(node)}" if node.safe_navigation?

      receiver = node.receiver ? interpret(node.receiver) : self
      name = node.name

      unless self.class.permitted?(receiver.class, name)
        raise Error, "undefined DSL method `#{name}` on #{describe(receiver)} at #{location(node)}"
      end

      args, kwargs = interpret_arguments(node.arguments)
      result = dispatch(receiver, name, args, kwargs, node)

      block = node.block
      if block.is_a?(Prism::BlockNode) && block.body
        unless result.is_a?(Scope)
          raise Error, "`#{name}` returned #{result.class}, which cannot take a block, at #{location(node)}"
        end

        result.interpret_statements(block.body)
      end

      result
    end

    # The only place a DSL-chosen name reaches Ruby. public_send is gated by the
    # permit check above and cannot reach private/protected methods (including
    # this class's own walk internals). Method-level failures surface as a tagged
    # Ministone::Error rather than a raw Ruby exception.
    def dispatch(receiver, name, args, kwargs, node)
      if kwargs.empty?
        receiver.public_send(name, *args)
      else
        receiver.public_send(name, *args, **kwargs)
      end
    rescue ArgumentError, TypeError, RangeError, ZeroDivisionError, NoMethodError => e
      raise Error, "`#{name}` on #{receiver.class} failed: #{e.message} at #{location(node)}"
    end

    def interpret_arguments(args_node)
      return [[], {}] unless args_node

      positional = []
      kwargs = {}
      args_node.arguments.each do |arg|
        if arg.is_a?(Prism::KeywordHashNode)
          kwargs = interpret_keywords(arg)
        else
          positional << interpret(arg)
        end
      end
      [positional, kwargs]
    end

    def interpret_keywords(node)
      node.elements.each_with_object({}) do |assoc, kwargs|
        key = assoc.key
        unless key.is_a?(Prism::SymbolNode)
          raise Error, "unsupported keyword key #{key.type} at #{location(key)}"
        end

        kwargs[key.unescaped.to_sym] = interpret(assoc.value)
      end
    end

    def interpret_hash(node)
      node.elements.each_with_object({}) do |assoc, hash|
        unless assoc.is_a?(Prism::AssocNode)
          raise Error, "unsupported hash entry #{assoc.type} at #{location(assoc)}"
        end

        hash[interpret(assoc.key)] = interpret(assoc.value)
      end
    end

    def describe(receiver)
      receiver.is_a?(Scope) ? receiver.class : "#{receiver.inspect} (#{receiver.class})"
    end

    def location(node) = "line #{node.location.start_line}"

    def format_parse_errors(result)
      result.errors.map { |e| "#{e.message} (line #{e.location.start_line})" }.join(", ")
    end
  end
end
