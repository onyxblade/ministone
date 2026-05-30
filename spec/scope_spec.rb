# frozen_string_literal: true

# Ministone::Scope keeps literals as plain Ruby values and dispatches to a
# receiver's *real* method via public_send, gated by the `permit` allowlist.
# Example scopes live in spec/support/example_scope.rb.
RSpec.describe Ministone::Scope do
  def calc(source)
    scope = CalcScope.new
    scope.evaluate(source)
    scope
  end

  describe "native literals (no lifting)" do
    it "passes a literal through as a plain Ruby value, not a stub" do
      expect(calc("probe 42").probed).to eq(42)
      expect(calc("probe :sym").probed).to eq(:sym)
      expect(calc("probe 'hi'").probed).to eq("hi")
      expect(calc("probe [1, :two]").probed).to eq([1, :two])
      expect(calc("probe({a: 1})").probed).to eq({ a: 1 })
    end
  end

  describe "permitted real methods on native receivers" do
    it "calls a permitted method on a string literal" do
      expect(calc("probe('foo'.upcase)").probed).to eq("FOO")
    end

    it "chains permitted methods, re-checking the allowlist at each step" do
      expect(calc("probe('foo'.upcase.reverse)").probed).to eq("OOF")
    end

    it "runs real arithmetic through permitted operators, honoring precedence" do
      expect(calc("probe(2 + 3 * 4)").probed).to eq(14)
      expect(calc("probe((2 + 3) * 4)").probed).to eq(20)
    end
  end

  describe "the bare scope itself" do
    it "dispatches a bare call to the scope's own permitted method" do
      expect(calc("probe 1").probed).to eq(1)
    end

    it "chains on a self-returning scope method" do
      expect(calc("probe(1).probe(2)").probed).to eq(2)
    end
  end

  describe "the allowlist is the security boundary" do
    it "rejects a real method that was not permitted" do
      expect { calc("probe('foo'.bytes)") }
        .to raise_error(Ministone::Error, /undefined DSL method `bytes` on "foo" \(String\)/)
    end

    it "rejects a reflection escape even though it is a real public method" do
      expect { calc("probe('foo'.instance_eval)") }
        .to raise_error(Ministone::Error, /undefined DSL method `instance_eval`/)
    end

    it "rejects an unpermitted public method on the scope itself" do
      # `probed` is a real public attr_reader, but it was never permitted.
      expect { calc("probed") }
        .to raise_error(Ministone::Error, /undefined DSL method `probed`/)
    end

    it "cannot reach the walk internals even if a name is forced through" do
      # `interpret` is a real method on Scope but protected, so public_send
      # cannot reach it -- it surfaces as a tagged failure, not a walk.
      forced = Class.new(Ministone::Scope) { permit self => %i[interpret] }
      expect { forced.new.evaluate("interpret") }
        .to raise_error(Ministone::Error, /`interpret` on .* failed/)
    end
  end

  describe "permit's own guardrail" do
    it "refuses to whitelist a known escape method at declaration time" do
      expect { Class.new(Ministone::Scope) { permit String => :instance_eval } }
        .to raise_error(ArgumentError, /refusing to permit unsafe method\(s\): instance_eval/)
    end

    it "rejects a non-Module permit key" do
      expect { Class.new(Ministone::Scope) { permit "String" => :upcase } }
        .to raise_error(ArgumentError, /permit key must be a Module/)
    end
  end

  describe "blocks" do
    it "interprets a trailing block against a returned child scope" do
      form = FormScope.new
      form.evaluate(<<~DSL)
        field :name do
          label "Full name"
        end
      DSL

      expect(form.fields.map(&:name)).to eq([:name])
      expect(form.fields.first.label_text).to eq("Full name")
    end

    it "rejects a block on a call that returns a native value" do
      expect { calc("probe('foo'.upcase { 1 })") }
        .to raise_error(Ministone::Error, /returned String, which cannot take a block/)
    end
  end

  describe "syntax it refuses" do
    it "rejects safe navigation" do
      expect { calc("probe(1)&.probe(2)") }
        .to raise_error(Ministone::Error, /safe navigation \(&\.\) is not supported/)
    end

    it "tags the offending line" do
      expect { calc("probe(\n  'foo'.bytes\n)") }
        .to raise_error(Ministone::Error, /undefined DSL method `bytes`.* at line 2/)
    end
  end

  describe "type/arity failures surface cleanly" do
    it "wraps a Ruby ArgumentError from a permitted method as a tagged Error" do
      # String#upcase takes no positional args; calling it with one is an
      # ArgumentError, surfaced with the line rather than leaking out raw.
      expect { calc("probe('foo'.upcase(:bogus))") }
        .to raise_error(Ministone::Error, /`upcase` on String failed:.* at line 1/)
    end
  end

  describe "permits inheritance" do
    it "inherits and extends a parent scope's allowlist" do
      child = Class.new(CalcScope) { permit String => %i[strip] }
      scope = child.new
      scope.evaluate("probe('  hi  '.strip.upcase)") # strip (child) + upcase (parent)
      expect(scope.probed).to eq("HI")
    end

    it "does not leak the child's additions back to the parent" do
      Class.new(CalcScope) { permit String => %i[strip] }
      expect { calc("probe('x'.strip)") }
        .to raise_error(Ministone::Error, /undefined DSL method `strip`/)
    end
  end
end
