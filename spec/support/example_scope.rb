# frozen_string_literal: true

# Example scopes used by the specs. Literals stay native; only permitted real
# methods are callable on them.

# Exercises permitted methods on native receivers (arithmetic, string ops) and
# a bare call against the scope's own permitted method.
class CalcScope < Ministone::Scope
  permit self    => %i[probe],
         Integer => %i[+ - * abs],
         String  => %i[upcase downcase reverse length]

  attr_reader :probed

  def probe(value)
    @probed = value
    self
  end
end

# Exercises block nesting: a permitted method returns a child Scope, and the
# trailing block is interpreted against it.
class FieldScope < Ministone::Scope
  permit self => %i[label]

  attr_reader :name, :label_text

  def initialize(name)
    @name = name
  end

  def label(text)
    @label_text = text
    self
  end
end

class FormScope < Ministone::Scope
  permit self => %i[field]

  attr_reader :fields

  def initialize
    @fields = []
  end

  def field(name)
    FieldScope.new(name).tap { |f| @fields << f }
  end
end
