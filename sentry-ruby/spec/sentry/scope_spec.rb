# frozen_string_literal: true

RSpec.describe Sentry::Scope do
  let(:new_breadcrumb) do
    new_breadcrumb = Sentry::Breadcrumb.new
    new_breadcrumb.message = "foo"
    new_breadcrumb
  end

  let(:configuration) { Sentry::Configuration.new }
  let(:client) { Sentry::Client.new(configuration) }
  let(:hub) do
    Sentry::Hub.new(client, subject)
  end

  describe "#initialize" do
    it "contains correct defaults" do
      expect(subject.breadcrumbs).to be_a(Sentry::BreadcrumbBuffer)
      expect(subject.contexts[:os].keys).to match_array([:name, :version, :build, :kernel_version, :machine])
      expect(subject.contexts.dig(:runtime, :version)).to match(/ruby/)
      expect(subject.extra).to eq({})
      expect(subject.tags).to eq({})
      expect(subject.user).to eq({})
      expect(subject.fingerprint).to eq([])
      expect(subject.transaction_name).to eq(nil)
      expect(subject.transaction_source).to eq(nil)
      expect(subject.propagation_context).to be_a(Sentry::PropagationContext)
    end

    it "allows setting breadcrumb buffer's size limit" do
      scope = described_class.new(max_breadcrumbs: 10)
      expect(scope.breadcrumbs.buffer.count).to eq(10)
    end
  end

  describe ".runtime_context" do
    it "doesn't freeze strings it doesn't own" do
      described_class.runtime_context

      expect(RbConfig::CONFIG["ruby_install_name"]).not_to be_frozen
    end
  end

  describe "#dup" do
    it "copies the values instead of just references to values" do
      copy = subject.dup

      copy.breadcrumbs.record(new_breadcrumb)
      copy.contexts.merge!(os: {})
      copy.extra.merge!(foo: "bar")
      copy.tags.merge!(foo: "bar")
      copy.user.merge!(foo: "bar")
      copy.set_transaction_name("foo", source: :url)
      copy.fingerprint << "bar"
      copy.set_attribute("foo", "bar")

      expect(subject.breadcrumbs.to_h).to eq({ values: [] })
      expect(subject.contexts[:os].keys).to match_array([:name, :version, :build, :kernel_version, :machine])
      expect(subject.contexts.dig(:runtime, :version)).to match(/ruby/)
      expect(subject.extra).to eq({})
      expect(subject.tags).to eq({})
      expect(subject.user).to eq({})
      expect(subject.fingerprint).to eq([])
      expect(subject.transaction_name).to eq(nil)
      expect(subject.transaction_source).to eq(nil)
      expect(subject.span).to eq(nil)
      expect(subject.attributes).to eq({})
    end

    it "shares the frozen os and runtime contexts instead of copying them" do
      copy = subject.dup

      expect(copy.contexts[:os]).to be(subject.contexts[:os])
      expect(copy.contexts[:runtime]).to be(subject.contexts[:runtime])
      expect(copy.contexts[:os]).to be_frozen
      expect(copy.contexts[:runtime]).to be_frozen
    end

    it "deep-copies other contexts, even frozen ones" do
      subject.set_context(:app, { deps: [] }.freeze)
      copy = subject.dup

      copy.contexts[:app][:deps] << "leak"

      expect(subject.contexts[:app]).to eq({ deps: [] })
    end

    it "deep-copies contexts that are not frozen" do
      subject.set_context(:character, { name: "John", traits: { age: 25 } })
      copy = subject.dup

      copy.contexts[:character][:name] << " Doe"
      copy.contexts[:character][:traits][:age] = 26

      expect(subject.contexts[:character]).to eq({ name: "John", traits: { age: 25 } })
    end

    it "copies event_processors so mutations don't affect the original" do
      subject.add_event_processor { |event, _hint| event }
      copy = subject.dup

      copy.add_event_processor { |event, _hint| event }

      expect(subject.event_processors.length).to eq(1)
      expect(copy.event_processors.length).to eq(2)
    end

    it "deep-copies span as well" do
      perform_basic_setup

      span = Sentry::Transaction.new(sampled: true)
      subject.set_span(span)
      copy = subject.dup

      span.start_child

      expect(copy.span.span_recorder.spans.count).to eq(1)
      expect(subject.span.span_recorder.spans.count).to eq(2)
    end
  end

  describe "#add_breadcrumb" do
    it "adds the breadcrumb to the buffer" do
      expect(subject.breadcrumbs.empty?).to eq(true)

      subject.add_breadcrumb(new_breadcrumb)

      expect(subject.breadcrumbs.peek).to eq(new_breadcrumb)
    end
  end

  describe "#clear_breadcrumbs" do
    subject do
      described_class.new(max_breadcrumbs: 10)
    end

    before do
      subject.add_breadcrumb(new_breadcrumb)

      expect(subject.breadcrumbs.peek).to eq(new_breadcrumb)
    end

    it "clears all breadcrumbs by replacing the buffer object" do
      subject.clear_breadcrumbs

      expect(subject.breadcrumbs.empty?).to eq(true)
      expect(subject.breadcrumbs.buffer.size).to eq(10)
    end
  end

  describe "#add_event_processor" do
    it "adds the processor to the scope" do
      expect(subject.event_processors.count).to eq(0)

      expect do
        subject.add_event_processor { |e| e }
      end.to change { subject.event_processors.count }.by(1)
    end
  end

  describe ".add_global_event_processor" do
    after { described_class.global_event_processors.clear }

    it "adds the global processor to the scope" do
      expect(described_class.global_event_processors.count).to eq(0)

      expect do
        described_class.add_global_event_processor { |e| e }
      end.to change { described_class.global_event_processors.count }.by(1)
    end
  end

  describe "#clear" do
    it "resets the scope's data" do
      subject.set_tags({ foo: "bar" })
      subject.set_extras({ additional_info: "hello" })
      subject.set_user({ id: 1 })
      subject.set_transaction_name("WelcomeController#index")
      subject.set_span(Sentry::Transaction.new(op: "foo"))
      subject.set_fingerprint(["foo"])
      subject.set_attribute("foo", "bar")
      scope_id = subject.object_id

      subject.clear

      expect(subject.object_id).to eq(scope_id)
      expect(subject.breadcrumbs).to be_a(Sentry::BreadcrumbBuffer)
      expect(subject.contexts[:os].keys).to match_array([:name, :version, :build, :kernel_version, :machine])
      expect(subject.contexts.dig(:runtime, :version)).to match(/ruby/)
      expect(subject.extra).to eq({})
      expect(subject.tags).to eq({})
      expect(subject.user).to eq({})
      expect(subject.fingerprint).to eq([])
      expect(subject.transaction_name).to eq(nil)
      expect(subject.transaction_source).to eq(nil)
      expect(subject.span).to eq(nil)
      expect(subject.attributes).to eq({})
    end
  end

  describe "#get_transaction & #get_span" do
    before do
      # because initializing transactions requires an active hub
      perform_basic_setup
    end

    let(:transaction) do
      Sentry::Transaction.new(op: "parent")
    end

    context "with span in the scope" do
      let(:span) do
        transaction.start_child(op: "child")
      end

      before do
        subject.set_span(span)
      end

      it "gets the span from the scope" do
        expect(subject.get_span).to eq(span)
      end

      it "gets the transaction from the span recorder" do
        expect(subject.get_transaction).to eq(transaction)
      end
    end

    context "without span in the scope" do
      it "returns nil" do
        expect(subject.get_transaction).to eq(nil)
      end

      it "returns nil" do
        expect(subject.get_span).to eq(nil)
      end
    end
  end

  describe "#get_trace_context" do
    before { perform_basic_setup }

    context "with span" do
      let(:transaction) { Sentry::Transaction.new(op: "test") }

      before do
        subject.set_span(transaction)
      end

      it "returns the span's trace context with dynamic_sampling_context" do
        trace_context = subject.get_trace_context
        expect(trace_context[:trace_id]).to eq(transaction.trace_id)
        expect(trace_context[:span_id]).to eq(transaction.span_id)
        expect(trace_context[:op]).to eq("test")
        expect(trace_context[:dynamic_sampling_context]).to eq(transaction.get_dynamic_sampling_context)
      end

      it "prioritizes span over external propagation context" do
        Sentry.register_external_propagation_context do
          ["abc123def456789012345678901234ab", "1234567890abcdef"]
        end

        trace_context = subject.get_trace_context
        expect(trace_context[:trace_id]).to eq(transaction.trace_id)
        expect(trace_context[:dynamic_sampling_context]).to eq(transaction.get_dynamic_sampling_context)

        Sentry.clear_external_propagation_context
      end
    end

    context "with external propagation context" do
      let(:external_trace_id) { "abc123def456789012345678901234ab" }
      let(:external_span_id) { "1234567890abcdef" }

      before do
        Sentry.register_external_propagation_context do
          [external_trace_id, external_span_id]
        end
      end

      after do
        Sentry.clear_external_propagation_context
      end

      it "returns the external propagation context's trace context" do
        trace_context = subject.get_trace_context
        expect(trace_context[:trace_id]).to eq(external_trace_id)
        expect(trace_context[:span_id]).to eq(external_span_id)
      end
    end

    context "when external propagation context callback returns nil" do
      before do
        Sentry.register_external_propagation_context do
          nil
        end
      end

      after do
        Sentry.clear_external_propagation_context
      end

      it "falls back to local propagation context with dynamic_sampling_context" do
        trace_context = subject.get_trace_context
        expect(trace_context[:trace_id]).to eq(subject.propagation_context.trace_id)
        expect(trace_context[:span_id]).to eq(subject.propagation_context.span_id)
        expect(trace_context[:dynamic_sampling_context]).to eq(subject.propagation_context.get_dynamic_sampling_context)
      end
    end
  end

  describe "#apply_to_event" do
    before { perform_basic_setup }

    let(:client) do
      Sentry.get_current_client
    end

    subject do
      scope = described_class.new
      scope.set_tags({ foo: "bar" })
      scope.set_extras({ additional_info: "hello" })
      scope.set_user({ id: 1 })
      scope.set_transaction_name("WelcomeController#index", source: :view)
      scope.set_fingerprint(["foo"])
      scope.add_attachment(bytes: "file-data", filename: "test.txt")
      scope
    end

    let(:event) { client.event_from_message("test message") }
    let(:check_in_event) { client.event_from_check_in("test_slug", :ok) }

    it "applies the contextual data to event" do
      subject.apply_to_event(event)
      expect(event.tags).to eq({ foo: "bar" })
      expect(event.user).to eq({ id: 1 })
      expect(event.extra).to eq({ additional_info: "hello" })
      expect(event.transaction).to eq("WelcomeController#index")
      expect(event.transaction_info).to eq({ source: :view })
      expect(event.breadcrumbs).to be_a(Sentry::BreadcrumbBuffer)
      expect(event.fingerprint).to eq(["foo"])
      expect(event.contexts).to include(:trace)
      expect(event.contexts[:os].keys).to match_array([:name, :version, :build, :kernel_version, :machine])
      expect(event.contexts.dig(:runtime, :version)).to match(/ruby/)

      attachment = event.attachments.first
      expect(attachment.filename).to eql("test.txt")
      expect(attachment.bytes).to eql("file-data")
    end

    it "gives the event its own os and runtime contexts" do
      subject.apply_to_event(event)

      event.contexts[:os][:name] = "changed"
      event.contexts[:runtime][:extra] = 1

      expect(event.contexts[:os]).not_to be_frozen
      expect(described_class.os_context[:name]).not_to eq("changed")
      expect(described_class.runtime_context).not_to have_key(:extra)
    end

    it "does not apply the contextual data to a check-in event" do
      subject.apply_to_event(check_in_event)
      expect(check_in_event.tags).to eq({})
      expect(check_in_event.user).to eq({})
      expect(check_in_event.extra).to eq({})
      expect(check_in_event.transaction).to eq(nil)
      expect(check_in_event.transaction_info).to eq(nil)
      expect(check_in_event.breadcrumbs).to eq(nil)
      expect(check_in_event.fingerprint).to eq([])
      expect(check_in_event.contexts).to include(:trace)
    end

    it "doesn't override event's pre-existing data" do
      event.tags = { foo: "baz" }
      event.user = { id: 2 }
      event.extra = { additional_info: "nothing" }
      event.contexts = { os: nil }

      subject.apply_to_event(event)
      expect(event.tags).to eq({ foo: "baz" })
      expect(event.user).to eq({ id: 2 })
      expect(event.extra[:additional_info]).to eq("nothing")
      expect(event.contexts[:os]).to eq(nil)
    end

    it "applies event processors to the event" do
      subject.add_event_processor do |event, hint|
        event.tags = { processed: true }
        event.extra = hint
        event
      end

      subject.apply_to_event(event, { foo: "bar" })

      expect(event.tags).to eq({ processed: true })
      expect(event.extra).to eq({ foo: "bar" })
    end

    context "with global event processor" do
      before do
        described_class.add_global_event_processor do |event, hint|
          event.tags = { bar: 99 }
          event.extra = hint
          event
        end
      end

      after { described_class.global_event_processors.clear }

      it "applies global event processors to the event" do
        subject.apply_to_event(event, { foo: 42 })

        expect(event.tags).to eq({ bar: 99 })
        expect(event.extra).to eq({ foo: 42 })
      end

      it "scope event processors take precedence over global event processors" do
        subject.add_event_processor do |event, hint|
          event.tags = { foo: 42 }
          event
        end

        subject.apply_to_event(event)
        expect(event.tags).to eq({ foo: 42 })
      end
    end

    it "sets trace context and dynamic_sampling_context from span if there's a span" do
      transaction = Sentry::Transaction.new(op: "foo")
      subject.set_span(transaction)

      subject.apply_to_event(event)

      expect(event.contexts[:trace]).to eq(transaction.get_trace_context)
      expect(event.contexts[:trace]).not_to have_key(:dynamic_sampling_context)
      expect(event.contexts.dig(:trace, :op)).to eq("foo")
      expect(event.dynamic_sampling_context).to eq(transaction.get_dynamic_sampling_context)
    end

    it "sets trace context and dynamic_sampling_context from propagation context if there's no span" do
      subject.apply_to_event(event)
      expect(event.contexts[:trace]).to eq(subject.propagation_context.get_trace_context)
      expect(event.contexts[:trace]).not_to have_key(:dynamic_sampling_context)
      expect(event.dynamic_sampling_context).to eq(subject.propagation_context.get_dynamic_sampling_context)
    end

    context "with Rack", when: :rack_available? do
      let(:env) do
        Rack::MockRequest.env_for("/test", {})
      end

      subject do
        scope = described_class.new
        scope.set_rack_env(env)
        scope
      end

      it "sets the request info the Event" do
        subject.apply_to_event(event)

        expect(event.to_h.dig(:request, :url)).to eq("http://example.org/test")
      end
    end
  end

  describe "#generate_propagation_context" do
    it "initializes new propagation context without env" do
      expect(Sentry::PropagationContext).to receive(:new).with(subject, nil)
      subject.generate_propagation_context
    end

    it "initializes new propagation context without env" do
      env = { foo: 42 }
      expect(Sentry::PropagationContext).to receive(:new).with(subject, env)
      subject.generate_propagation_context(env)
    end
  end

  describe '#update_from_options' do
    it 'updates data from arguments' do
      result = subject.update_from_options(
        contexts: { context: 1 },
        extra: { foo: 42 },
        tags: { tag: 2 },
        user: { name: 'jane' },
        level: :info,
        fingerprint: 'ABCD'
      )

      expect(subject.contexts).to include(context: 1)
      expect(subject.extra).to eq({ foo: 42 })
      expect(subject.tags).to eq({ tag: 2 })
      expect(subject.user).to eq({ name: 'jane' })
      expect(subject.level).to eq(:info)
      expect(subject.fingerprint).to eq('ABCD')
      expect(result).to eq([])
    end

    it 'returns unsupported option keys' do
      result = subject.update_from_options(foo: 42, bar: 43)
      expect(result).to eq([:foo, :bar])
    end
  end

  describe "#add_attachment" do
    before { perform_basic_setup }

    let(:opts) do
      { bytes: "file-data", filename: "test.txt" }
    end

    subject do
      described_class.new
    end

    it "adds a new attachment" do
      attachment = subject.add_attachment(**opts)

      expect(attachment.bytes).to eq("file-data")
      expect(attachment.filename).to eq("test.txt")
    end
  end

  describe "#apply_to_telemetry" do
    before do
      perform_basic_setup do |config|
        config.environment = "test"
        config.release = "1.2.3"
        config.server_name = "my-server"
      end
    end

    shared_examples "telemetry event user data" do
      context "with user data" do
        before { subject.set_user({ id: 123, username: "john_doe", email: "john@example.com" }) }

        it "adds user attributes" do
          subject.apply_to_telemetry(telemetry_event)

          hash = telemetry_event.to_h
          expect(hash[:attributes]["user.id"]).to eq({ value: 123, type: "integer" })
          expect(hash[:attributes]["user.name"]).to eq({ value: "john_doe", type: "string" })
          expect(hash[:attributes]["user.email"]).to eq({ value: "john@example.com", type: "string" })
        end
      end

      context "without user data" do
        it "does not add user attributes when user is empty" do
          subject.apply_to_telemetry(telemetry_event)

          hash = telemetry_event.to_h
          expect(hash[:attributes]).not_to have_key("user.id")
          expect(hash[:attributes]).not_to have_key("user.name")
          expect(hash[:attributes]).not_to have_key("user.email")
        end
      end
    end

    shared_examples "telemetry event trace data" do
      it "sets trace_id and span_id from propagation context when no span is set" do
        subject.apply_to_telemetry(telemetry_event)
        hash = telemetry_event.to_h

        trace_context = subject.propagation_context.get_trace_context
        expect(hash[:trace_id]).to eq(trace_context[:trace_id])
        expect(hash[:span_id]).to eq(trace_context[:span_id])
      end

      it "sets trace_id and span_id from span when span is set" do
        transaction = Sentry::Transaction.new(op: "test_op")
        subject.set_span(transaction)

        subject.apply_to_telemetry(telemetry_event)
        hash = telemetry_event.to_h

        trace_context = transaction.get_trace_context
        expect(hash[:trace_id]).to eq(trace_context[:trace_id])
        expect(hash[:span_id]).to eq(trace_context[:span_id])
      end
    end

    shared_examples "telemetry event default attributes" do
      it "includes default attributes from configuration" do
        subject.apply_to_telemetry(telemetry_event)
        hash = telemetry_event.to_h
        attributes = hash[:attributes]

        expect(attributes["sentry.environment"]).to eq({ type: "string", value: "test" })
        expect(attributes["sentry.release"]).to eq({ type: "string", value: "1.2.3" })
        expect(attributes["sentry.sdk.name"]).to eq({ type: "string", value: Sentry.sdk_meta["name"] })
        expect(attributes["sentry.sdk.version"]).to eq({ type: "string", value: Sentry.sdk_meta["version"] })
        expect(attributes["server.address"]).to eq({ type: "string", value: "my-server" })
      end
    end

    shared_examples "telemetry event scope attributes" do
      it "applies scope attributes with inferred types" do
        subject.set_attribute("app.flag", true)
        subject.set_attribute("app.count", 3)

        subject.apply_to_telemetry(telemetry_event)
        attributes = telemetry_event.to_h[:attributes]

        expect(attributes["app.flag"]).to eq({ value: true, type: "boolean" })
        expect(attributes["app.count"]).to eq({ value: 3, type: "integer" })
      end

      it "carries the unit through when set via the object form" do
        subject.set_attribute("app.duration", { value: 3600, unit: "second" })

        subject.apply_to_telemetry(telemetry_event)
        attributes = telemetry_event.to_h[:attributes]

        expect(attributes["app.duration"]).to eq({ value: 3600, type: "integer", unit: "second" })
      end

      it "carries the unit through when set via the unit: param" do
        subject.set_attribute("app.duration", 3600, unit: "second")

        subject.apply_to_telemetry(telemetry_event)
        attributes = telemetry_event.to_h[:attributes]

        expect(attributes["app.duration"]).to eq({ value: 3600, type: "integer", unit: "second" })
      end

      it "does not overwrite an attribute already set on the telemetry item" do
        telemetry_event.attributes["app.flag"] = false
        subject.set_attribute("app.flag", true)

        subject.apply_to_telemetry(telemetry_event)
        attributes = telemetry_event.to_h[:attributes]

        expect(attributes["app.flag"]).to eq({ value: false, type: "boolean" })
      end

      it "treats String and Symbol keys as the same when applying precedence" do
        telemetry_event.attributes[:user_id] = 1
        subject.set_attribute("user_id", 2)

        subject.apply_to_telemetry(telemetry_event)
        attributes = telemetry_event.to_h[:attributes]

        expect(attributes.keys.map(&:to_s).count("user_id")).to eq(1)
        expect(attributes[:user_id]).to eq({ value: 1, type: "integer" })
      end
    end

    context "with MetricEvent" do
      let(:telemetry_event) do
        Sentry::MetricEvent.new(name: "test.metric", type: :counter, value: 1)
      end

      include_examples "telemetry event user data"
      include_examples "telemetry event trace data"
      include_examples "telemetry event default attributes"
      include_examples "telemetry event scope attributes"
    end

    context "with LogEvent" do
      let(:telemetry_event) do
        Sentry.get_current_client.event_from_log("test log message", level: :info)
      end

      include_examples "telemetry event user data"
      include_examples "telemetry event trace data"
      include_examples "telemetry event default attributes"
      include_examples "telemetry event scope attributes"
    end
  end
end
