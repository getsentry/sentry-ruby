# frozen_string_literal: true

RSpec.describe Sentry::Scope do
  let(:new_breadcrumb) do
    new_breadcrumb = Sentry::Breadcrumb.new
    new_breadcrumb.message = "foo"
    new_breadcrumb
  end

  describe "#set_rack_env", when: :rack_available? do
    let(:env) do
      Rack::MockRequest.env_for("/test", {})
    end
    it "sets the rack env" do
      subject.set_rack_env(env)

      expect(subject.rack_env).to eq(env)
    end
    it "sets empty hash when the env is nil" do
      subject.set_rack_env({})

      expect(subject.rack_env).to eq({})
    end
  end

  describe "#set_span" do
    before do
      perform_basic_setup do |config|
        config.traces_sample_rate = 1.0
      end
    end

    let(:transaction) do
      Sentry.start_transaction(name: "test transaction")
    end

    let(:span) { Sentry::Span.new(op: "foo", transaction: transaction) }

    it "sets the Span" do
      subject.set_span(span)

      expect(subject.span).to eq(span)
    end

    it "sets the Transaction" do
      subject.set_span(transaction)

      expect(subject.span).to eq(transaction)
    end

    it "raises error when passed non-Span argument" do
      expect do
        subject.set_span(1)
      end.to raise_error(ArgumentError)
    end
  end

  describe "#set_user" do
    it "raises error when passed non-hash argument" do
      expect do
        subject.set_user(1)
      end.to raise_error(ArgumentError)
    end

    it "sets the user" do
      subject.set_user({ id: 1, name: "Jack" })

      expect(subject.user).to eq({ id: 1, name: "Jack" })
    end

    it "unsets user when given empty data" do
      subject.set_user({ id: 1, name: "Jack" })

      subject.set_user({})

      expect(subject.user).to eq({})
    end
  end

  describe "#set_conversation_id" do
    it "sets the conversation ID" do
      subject.set_conversation_id("conv_123")

      expect(subject.conversation_id).to eq("conv_123")
    end
  end

  describe "#set_extras" do
    it "raises error when passed non-hash argument" do
      expect do
        subject.set_extras(1)
      end.to raise_error(ArgumentError)
    end

    it "merges the extras" do
      subject.set_extras({ bar: "baz" })
      expect(subject.extra).to eq({ bar: "baz" })

      subject.set_extras({ foo: "bar" })
      expect(subject.extra).to eq({ bar: "baz", foo: "bar" })
    end
  end

  describe "#set_extra" do
    it "merges the key value with existing extra" do
      subject.set_extras({ bar: "baz" })

      subject.set_extra(:foo, "bar")

      expect(subject.extra).to eq({ foo: "bar", bar: "baz" })
    end
  end

  describe "#set_contexts" do
    it "raises error when passed non-hash argument" do
      expect do
        subject.set_contexts(1)
      end.to raise_error(ArgumentError)
    end

    it "raises error when passed non-hash context value" do
      expect do
        subject.set_contexts({ character: "John" })
      end.to raise_error(ArgumentError)
    end

    it "merges the context hash" do
      subject.set_contexts({ character: { name: "John" } })
      expect(subject.contexts).to include({ character: { name: "John" } })

      subject.set_contexts({ character: { name: "John", age: 25 } })
      subject.set_contexts({ another_character: { name: "Jane", age: 20 } })
      expect(subject.contexts).to include({ character: { name: "John", age: 25 } })
      expect(subject.contexts).to include({ another_character: { name: "Jane", age: 20 } })
    end

    it "merges context with the same key" do
      subject.set_contexts({ character: { name: "John" } })
      subject.set_contexts({ character: { age: 25 } })
      expect(subject.contexts).to include({ character: { name: "John", age: 25 } })
    end

    it "allows overwriting old values" do
      subject.set_contexts({ character: { name: "John" } })
      subject.set_contexts({ character: { name: "Jimmy" } })
      expect(subject.contexts).to include({ character: { name: "Jimmy" } })
    end
  end

  describe "#set_context" do
    it "raises error when passed non-hash value" do
      expect do
        subject.set_context(:character, "John")
      end.to raise_error(ArgumentError)
    end

    it "merges the key value with existing context" do
      subject.set_context(:character, { name: "John" })
      expect(subject.contexts).to include({ character: { name: "John" } })

      subject.set_context(:character, { name: "John", age: 25 })
      expect(subject.contexts).to include({ character: { name: "John", age: 25 } })

      subject.set_context(:another_character, { name: "Jane", age: 20 })
      expect(subject.contexts).to include(
        {
          character: { name: "John", age: 25 },
          another_character: { name: "Jane", age: 20 }
        }
      )
    end

    it "merges context with the same key" do
      subject.set_context(:character, { name: "John" })
      subject.set_context(:character, { age: 25 })
      expect(subject.contexts).to include({ character: { name: "John", age: 25 } })
    end

    it "allows overwriting old values" do
      subject.set_context(:character, { name: "John" })
      subject.set_context(:character, { name: "Jimmy" })
      expect(subject.contexts).to include({ character: { name: "Jimmy" } })
    end
  end

  describe "#set_tags" do
    it "raises error when passed non-hash argument" do
      expect do
        subject.set_tags(1)
      end.to raise_error(ArgumentError)
    end

    it "merges tags" do
      subject.set_tags({ bar: "baz" })
      expect(subject.tags).to eq({ bar: "baz" })

      subject.set_tags({ foo: "bar" })
      expect(subject.tags).to eq({ bar: "baz", foo: "bar" })
    end
  end

  describe "#set_tag" do
    it "merges the key value with existing tag" do
      subject.set_tags({ bar: "baz" })

      subject.set_tag(:foo, "bar")

      expect(subject.tags).to eq({ foo: "bar", bar: "baz" })
    end
  end

  describe "#set_level" do
    it "sets the scope's level" do
      subject.set_level(:info)

      expect(subject.level).to eq(:info)
    end
  end

  describe "#set_transaction_name" do
    it "sets the transaction name" do
      subject.set_transaction_name("WelcomeController#home")

      expect(subject.transaction_name).to eq("WelcomeController#home")
    end
  end

  describe "#set_fingerprint" do
    it "replaces the fingerprint" do
      subject.set_fingerprint(["foo"])

      expect(subject.fingerprint).to eq(["foo"])

      subject.set_fingerprint(["bar"])

      expect(subject.fingerprint).to eq(["bar"])
    end
  end

  describe "#set_attributes" do
    it "merges the given attributes into the scope" do
      subject.set_attributes("foo" => "bar")
      subject.set_attributes("baz" => 42)

      expect(subject.attributes).to eq({ "foo" => "bar", "baz" => 42 })
    end

    it "overwrites an existing attribute with the same key" do
      subject.set_attributes("foo" => "bar")
      subject.set_attributes("foo" => "qux")

      expect(subject.attributes).to eq({ "foo" => "qux" })
    end

    it "normalizes symbol keys to strings" do
      subject.set_attributes(foo: "bar")
      subject.set_attributes("foo" => "qux")

      expect(subject.attributes).to eq({ "foo" => "qux" })
    end

    it "raises when the argument is not a Hash" do
      expect { subject.set_attributes("foo") }.to raise_error(ArgumentError)
    end
  end

  describe "#set_attribute" do
    it "sets a single attribute" do
      subject.set_attribute("foo", "bar")

      expect(subject.attributes).to eq({ "foo" => "bar" })
    end

    it "overwrites an existing attribute" do
      subject.set_attribute("foo", "bar")
      subject.set_attribute("foo", "qux")

      expect(subject.attributes).to eq({ "foo" => "qux" })
    end

    it "supports the object form with a unit" do
      subject.set_attribute("duration", { value: 3600, unit: "second" })

      expect(subject.attributes).to eq({ "duration" => { value: 3600, unit: "second" } })
    end

    it "wraps the value when given the optional unit: param" do
      subject.set_attribute("duration", 3600, unit: "second")

      expect(subject.attributes).to eq({ "duration" => { value: 3600, unit: "second" } })
    end

    it "normalizes a symbol key to a string" do
      subject.set_attribute(:foo, "bar")

      expect(subject.attributes).to eq({ "foo" => "bar" })
    end
  end

  describe "#remove_attribute" do
    it "removes the attribute" do
      subject.set_attribute("foo", "bar")
      subject.remove_attribute("foo")

      expect(subject.attributes).to eq({})
    end

    it "is a no-op when the attribute is not set" do
      expect { subject.remove_attribute("missing") }.not_to raise_error
      expect(subject.attributes).to eq({})
    end

    it "removes an attribute set with a symbol key" do
      subject.set_attribute(:foo, "bar")
      subject.remove_attribute(:foo)

      expect(subject.attributes).to eq({})
    end
  end
end
