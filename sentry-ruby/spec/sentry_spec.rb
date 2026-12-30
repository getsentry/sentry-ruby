# frozen_string_literal: true

require 'contexts/with_request_mock'

RSpec.describe Sentry do
  include_context "with request mock"

  before do
    perform_basic_setup
  end

  let(:event) do
    Sentry::ErrorEvent.new(configuration: Sentry::Configuration.new)
  end

  describe ".init" do
    context "with block argument" do
      it "initializes the current hub and main hub" do
        described_class.init do |config|
          config.dsn = Sentry::TestHelper::DUMMY_DSN
        end

        current_hub = described_class.get_current_hub
        expect(current_hub).to be_a(Sentry::Hub)
        expect(current_hub.current_scope).to be_a(Sentry::Scope)
        expect(subject.get_main_hub).to eq(current_hub)
      end
    end

    context "without block argument" do
      it "initializes the current hub and main hub" do
        ENV['SENTRY_DSN'] = Sentry::TestHelper::DUMMY_DSN

        described_class.init

        current_hub = described_class.get_current_hub
        expect(current_hub).to be_a(Sentry::Hub)
        expect(current_hub.current_scope).to be_a(Sentry::Scope)
        expect(subject.get_main_hub).to eq(current_hub)
      end
    end

    it "initializes Scope with correct max_breadcrumbs" do
      described_class.init do |config|
        config.max_breadcrumbs = 1
      end

      current_scope = described_class.get_current_scope
      expect(current_scope.breadcrumbs.buffer.size).to eq(1)
    end

    context "with config.auto_session_tracking = true" do
      it "initializes session flusher" do
        described_class.init do |config|
          config.auto_session_tracking = true
        end

        expect(described_class.session_flusher).to be_a(Sentry::SessionFlusher)
      end

      context "when it's not under the enabled environment" do
        it "doesn't initialize any session flusher" do
          described_class.init do |config|
            config.auto_session_tracking = true
            config.enabled_environments = ["production"]
          end

          expect(described_class.session_flusher).to be_nil
        end
      end
    end
  end

  describe "#clone_hub_to_current_thread" do
    it "clones a new hub to the current thread" do
      main_hub = described_class.get_main_hub

      new_thread = Thread.new do
        described_class.clone_hub_to_current_thread
        thread_hub = described_class.get_current_hub

        expect(thread_hub).to be_a(Sentry::Hub)
        expect(thread_hub).not_to eq(main_hub)
        expect(thread_hub.current_client).to eq(main_hub.current_client)
        expect(described_class.get_main_hub).to eq(main_hub)
      end

      new_thread.join
    end

    it "stores the hub in a thread variable (instead of just fiber variable)" do
      Sentry.set_tags(outside_fiber: true)

      fiber = Fiber.new do
        Sentry.set_tags(inside_fiber: true)
      end

      fiber.resume

      expect(Sentry.get_current_scope.tags).to eq({ outside_fiber: true, inside_fiber: true })
    end
  end

  describe ".configure_scope" do
    it "yields the current hub's scope" do
      scope = nil
      described_class.configure_scope { |s| scope = s }

      expect(scope).to eq(described_class.get_current_hub.current_scope)
    end
  end

  describe "fiber isolation", when: { fiber_storage?: [] } do
    before do
      perform_basic_setup { |config| config.hub_isolation_level = :fiber }
    end

    after do
      described_class.set_current_hub_internal(nil)
      described_class.instance_variable_set(:@hub_isolation_level, :thread)
    end

    # Regression for cross-request contamination on fiber-based servers (Falcon,
    # async), where concurrent requests are sibling fibers on one thread: a scope
    # held across a reactor yield must not be visible to the others.
    it "keeps each sibling fiber's scope isolated across a yield" do
      transport = described_class.get_main_hub.current_client.transport
      transport.events.clear

      # Deliberately no clone_hub_to_current_thread: real request fibers never
      # call it, so the implicit path is the one that has to isolate.
      requests = 3.times.map do |i|
        Fiber.new do
          described_class.configure_scope { |scope| scope.set_user(id: i) }
          Fiber.yield # simulate yielding to the reactor mid-request
          described_class.capture_message(i.to_s)
        end
      end

      requests.each(&:resume) # every request sets its user, then yields
      requests.each(&:resume) # every request now captures its event

      attributed = transport.events.to_h { |e| [e.message.to_i, e.user[:id]] }
      expect(attributed).to eq({ 0 => 0, 1 => 1, 2 => 2 })
    end

    it "gives a child fiber the parent's context in its own hub" do
      described_class.clone_hub_to_current_thread
      described_class.set_tags(request: "req-1")
      parent_hub = described_class.get_current_hub

      child_tags, child_hub = Fiber.new do
        described_class.set_tags(subtask: true)
        [described_class.get_current_scope.tags, described_class.get_current_hub]
      end.resume

      expect(child_tags).to eq({ request: "req-1", subtask: true })
      expect(child_hub).not_to be(parent_hub)
      expect(described_class.get_current_scope.tags).to eq({ request: "req-1" })
    end

    # Fiber storage is inherited by Thread.new too, so a worker pool started
    # after anything seeded a hub would otherwise share it across every worker.
    it "gives a thread started from a fiber its own hub" do
      described_class.clone_hub_to_current_thread
      parent_hub = described_class.get_current_hub

      hubs = 4.times.map { Thread.new { described_class.get_current_hub } }.map(&:value)

      expect(hubs.uniq.size).to eq(4)
      expect(hubs).not_to include(parent_hub)
    end

    # Isolating the scope must not detach the trace: on Async servers the
    # fan-out inside a request is exactly what we need spans for.
    it "records a child fiber's spans on the parent's transaction" do
      perform_basic_setup do |config|
        config.hub_isolation_level = :fiber
        config.traces_sample_rate = 1.0
      end

      transaction = described_class.start_transaction(name: "req", op: "http.server")
      described_class.get_current_scope.set_span(transaction)

      # Threads are deliberately not covered here: the fiber-storage polyfill
      # used on Ruby < 3.2 does not inherit into Thread.new, so a thread there
      # starts from the main hub and cannot stay on this trace.
      Fiber.new { described_class.with_child_span(op: "child.in.fiber") { } }.resume
      transaction.finish

      expect(transaction.span_recorder.spans.map(&:op)).to eq(["http.server", "child.in.fiber"])
    end

    it "keeps concurrent threads' with_scope blocks from seeing each other's tags" do
      described_class.clone_hub_to_current_thread
      ready = Queue.new
      gate = Queue.new

      threads = 4.times.map do |i|
        Thread.new do
          described_class.with_scope do |scope|
            scope.set_tags(job: i)
            ready << :in
            gate.pop # hold every job open inside its own scope
            described_class.get_current_scope.tags[:job]
          end
        end
      end

      4.times { ready.pop }
      4.times { gate << :go }

      expect(threads.map(&:value)).to eq([0, 1, 2, 3])
    end

    it "stores the hub in a fiber variable (instead of a thread variable)" do
      described_class.set_tags(outside_fiber: true)

      fiber = Fiber.new do
        described_class.clone_hub_to_current_thread
        described_class.set_tags(inside_fiber: true)
        described_class.get_current_scope.tags
      end

      inside_tags = fiber.resume

      expect(inside_tags).to eq({ outside_fiber: true, inside_fiber: true })
      expect(described_class.get_current_scope.tags).to eq({ outside_fiber: true })
    end
  end

  shared_examples "capture_helper" do
    context "with sending_allowed? condition" do
      before do
        expect(Sentry.configuration).to receive(:sending_allowed?).and_return(false)
        capture_subject
      end

      it "doesn't build the event" do
        # don't even initialize event objects
        expect(Sentry::Event).not_to receive(:new)
        described_class.send(capture_helper, capture_subject)
      end
    end

    context "with sending allowed but sending to dsn not allowed" do
      before do
        allow(Sentry.configuration).to receive(:sending_allowed?).and_return(true)
        allow(Sentry.configuration).to receive(:sending_to_dsn_allowed?).and_return(false)
      end

      it "doesn't send the event nor assign last_event_id" do
        described_class.send(capture_helper, capture_subject)
        expect(sentry_events).to be_empty
      end
    end

    context "when rate limited" do
      let(:string_io) { StringIO.new }
      before do
        perform_basic_setup do |config|
          config.sdk_logger = Logger.new(string_io)
          config.transport.transport_class = Sentry::HTTPTransport
        end

        Sentry.get_current_client.transport.rate_limits.merge!("error" => Time.now + 100)
      end

      it "stops the event and logs correct message" do
        described_class.send(capture_helper, capture_subject)

        expect(string_io.string).to match(/\[Transport\] Envelope item \[event\] not sent: rate limiting/)
      end
    end
  end

  describe "log and metric rate limits" do
    let(:sent_items) { [] }
    let(:processed_telemetry) { { "log" => [], "trace_metric" => [] } }

    around do |example|
      Timecop.freeze(Time.utc(2026, 1, 1)) { example.run }
    end

    before do
      perform_basic_setup do |config|
        config.transport.transport_class = Sentry::HTTPTransport
        config.transport.encoding = "json"
        config.send_client_reports = true
        config.auto_session_tracking = false
        config.before_send_log = ->(log) { record_processed_telemetry("log", log) }
        config.before_send_metric = ->(metric) { record_processed_telemetry("trace_metric", metric) }
      end
    end

    shared_examples "telemetry rate-limit backoff" do |type:, count_category:, byte_category:, unaffected_type:, count_delay:, byte_delay:|
      it "drops batches during byte-only backoff", :aggregate_failures do
        receive_rate_limits("60:#{byte_category}:project")

        %w[first second].each do |name|
          described_class.logger.info("backoff.#{name}")
          described_class.metrics.count("backoff.#{name}")
        end
        described_class.capture_message("Unaffected error")
        described_class.get_current_client.flush

        expect(sent_items.map(&:first)).to contain_exactly("event", unaffected_type)
        expect(sent_items.assoc("event")&.last).to include("message" => "Unaffected error")
        expect_telemetry_batch(unaffected_type, "backoff")
        sent_items.clear
        expect_backoff_report(type, count_category, byte_category)
        sent_items.clear

        Timecop.freeze(Time.now + 61) do
          capture_batch.call("recovered")
          described_class.get_current_client.flush

          expect(sent_items.map(&:first)).to eq([type])
          expect_telemetry_batch(type, "recovered")
        end
      end

      it "drops batches until both count and byte limits expire", :aggregate_failures do
        start = Time.now
        receive_rate_limits("#{count_delay}:#{count_category}:project, #{byte_delay}:#{byte_category}:project")

        capture_batch.call("overlap")
        described_class.get_current_client.flush

        expect(sent_items).to be_empty
        expect_backoff_report(type, count_category, byte_category)
        sent_items.clear

        Timecop.freeze(start + 31) do
          capture_batch.call("remaining_limit")
          described_class.get_current_client.flush

          expect(sent_items).to be_empty
          expect_backoff_report(type, count_category, byte_category)
          sent_items.clear
        end

        Timecop.freeze(start + 61) do
          capture_batch.call("recovered")
          described_class.get_current_client.flush

          expect(sent_items.map(&:first)).to eq([type])
          expect_telemetry_batch(type, "recovered")
        end
      end
    end

    context "for logs" do
      it_behaves_like "telemetry rate-limit backoff",
                      type: "log",
                      count_category: "log_item",
                      byte_category: "log_byte",
                      unaffected_type: "trace_metric",
                      count_delay: 30,
                      byte_delay: 60 do
        let(:capture_batch) do
          ->(label) do
            described_class.logger.info("#{label}.first")
            described_class.logger.info("#{label}.second")
          end
        end
      end
    end

    context "for metrics" do
      it_behaves_like "telemetry rate-limit backoff",
                      type: "trace_metric",
                      count_category: "trace_metric",
                      byte_category: "trace_metric_byte",
                      unaffected_type: "log",
                      count_delay: 60,
                      byte_delay: 30 do
        let(:capture_batch) do
          ->(label) do
            described_class.metrics.count("#{label}.first")
            described_class.metrics.count("#{label}.second")
          end
        end
      end
    end

    def receive_rate_limits(header)
      sentry_stub_request(build_fake_response("200", headers: { "X-Sentry-Rate-Limits" => header }))
      described_class.capture_message("Receive rate limits")

      stub_normal_response do |request|
        request.body.lines.drop(1).each_slice(2) do |item_header, payload|
          sent_items << [JSON.parse(item_header).fetch("type"), JSON.parse(payload)]
        end
      end
    end

    def expect_telemetry_batch(type, label)
      payload = sent_items.assoc(type)&.last || {}
      field = type == "log" ? "body" : "name"
      expect(payload.fetch("items", []).map { |item| item.fetch(field) })
        .to contain_exactly("#{label}.first", "#{label}.second")
    end

    def record_processed_telemetry(type, event)
      processed_telemetry.fetch(type) << event.to_h
      event
    end

    def expect_backoff_report(type, count_category, byte_category)
      described_class.get_current_client.flush

      expect(sent_items.map(&:first)).to eq(["client_report"])
      payload = sent_items.assoc("client_report")&.last || {}
      batch = processed_telemetry.fetch(type)
      byte_size = JSON.generate(items: batch).bytesize
      batch.clear
      expect(payload.fetch("discarded_events", [])).to contain_exactly(
        { "reason" => "ratelimit_backoff", "category" => count_category, "quantity" => 2 },
        { "reason" => "ratelimit_backoff", "category" => byte_category, "quantity" => byte_size }
      )
    end
  end

  describe ".send_event" do
    let(:event) { Sentry.get_current_client.event_from_message("test message") }

    before do
      Sentry.configuration.before_send = lambda do |event, hint|
        event.tags[:hint] = hint
        event
      end
    end

    it "sends the event" do
      described_class.send_event(event)

      expect(sentry_events.count).to eq(1)
    end

    it "sends the event with hint" do
      described_class.send_event(event, { foo: "bar" })

      expect(sentry_events.count).to eq(1)
      event = last_sentry_event
      expect(event.tags[:hint][:foo]).to eq("bar")
    end

    context "with spotlight" do
      before { perform_basic_setup { |c| c.spotlight = true } }

      it "sends the event to spotlight too", webmock: false do
        sentry_stub_request(build_fake_response("200")) do |request, http_obj|
          expect(request["Content-Type"]).to eq("application/x-sentry-envelope")
          expect(request["Content-Encoding"]).to eq("gzip")
          expect(http_obj.address).to eq("localhost")
          expect(http_obj.port).to eq(8969)
        end

        described_class.send_event(event)
      end
    end
  end

  describe ".capture_event" do
    it_behaves_like "capture_helper" do
      let(:capture_helper) { :capture_event }
      let(:capture_subject) { event }
    end

    it "sends the event via current hub" do
      expect do
        described_class.capture_event(event)
      end.to change { sentry_events.count }.by(1)
    end
  end

  describe ".capture_exception" do
    let(:exception) { ZeroDivisionError.new("divided by 0") }

    it_behaves_like "capture_helper" do
      let(:capture_helper) { :capture_exception }
      let(:capture_subject) { exception }
    end

    it "returns ErrorEvent" do
      event = described_class.capture_exception(exception)
      expect(event).to be_a(Sentry::ErrorEvent)
    end

    it "sends the exception via current hub" do
      expect do
        described_class.capture_exception(exception)
      end.to change { sentry_events.count }.by(1)
    end

    it "doesn't send captured exception" do
      expect do
        described_class.capture_exception(exception)
      end.to change { sentry_events.count }.by(1)

      expect do
        described_class.capture_exception(exception)
      end.to change { sentry_events.count }.by(0)
    end

    it "doesn't do anything if the exception is excluded" do
      Sentry.get_current_client.configuration.excluded_exceptions = ["ZeroDivisionError"]

      expect do
        described_class.capture_exception(exception)
      end.to change { sentry_events.count }.by(0)
    end

    it "passes ignore_exclusions hint" do
      Sentry.get_current_client.configuration.excluded_exceptions = ["ZeroDivisionError"]

      expect do
        described_class.capture_exception(exception, hint: { ignore_exclusions: true })
      end.to change { sentry_events.count }.by(1)
    end

    describe 'mechanism' do
      it 'has default mechanism' do
        event = described_class.capture_exception(exception)
        mechanism = event.exception.values.first.mechanism
        expect(mechanism).to be_a(Sentry::Mechanism)
        expect(mechanism.type).to eq('generic')
        expect(mechanism.handled).to eq(true)
      end

      it 'has custom mechanism if passed' do
        mech = Sentry::Mechanism.new(type: 'custom', handled: false)
        event = described_class.capture_exception(exception, hint: { mechanism: mech })
        mechanism = event.exception.values.first.mechanism
        expect(mechanism).to be_a(Sentry::Mechanism)
        expect(mechanism.type).to eq('custom')
        expect(mechanism.handled).to eq(false)
      end
    end

    context "with data_collection.stack_frame_variables = false (default)" do
      it "doens't capture local variables" do
        begin
          1/0
        rescue => e
          described_class.capture_exception(e)
        end

        event = last_sentry_event.to_h
        last_frame = event.dig(:exception, :values, 0, :stacktrace, :frames).last
        expect(last_frame[:vars]).to eq(nil)
      end
    end

    context "with data_collection.stack_frame_variables = true" do
      before do
        perform_basic_setup do |config|
          config.data_collection.stack_frame_variables = true
        end
      end

      after do
        Sentry.exception_locals_tp.disable
      end

      it 'captures the exception with locals' do
        begin
          a = 1
          b = 0
          a/b
        rescue => e
          described_class.capture_exception(e)
        end

        event = last_sentry_event.to_h
        last_frame = event.dig(:exception, :values, 0, :stacktrace, :frames).last
        expect(last_frame[:vars]).to include({ a: "1", b: "0" })
      end

      it 'does not throw SDK internal exception with empty frames' do
        expect do
          begin
            raise StandardError, 'Stuff', []
          rescue => e
            Sentry.capture_exception(e)
          end
        end.not_to raise_error
      end
    end
  end

  describe ".with_exception_captured" do
    it "returns the block's result" do
      result = described_class.with_exception_captured { 2 }

      expect(result).to eq(2)
      expect(sentry_events.count).to eq(0)
    end

    it "rescues and reports the exception happened inside the block" do
      expect do
        described_class.with_exception_captured(tags: { foo: "bar" }) { 1/0 }
      end.to raise_error(ZeroDivisionError)

      expect(sentry_events.count).to eq(1)
      expect(sentry_events.first.tags).to eq(foo: "bar")
    end
  end

  describe ".capture_message" do
    let(:message) { "Test" }

    it_behaves_like "capture_helper" do
      let(:capture_helper) { :capture_message }
      let(:capture_subject) { message }
    end

    it "sends the message via current hub" do
      expect do
        described_class.capture_message("Test", tags: { foo: "baz" })
      end.to change { sentry_events.count }.by(1)
    end

    it "returns ErrorEvent" do
      event = described_class.capture_message(message)
      expect(event).to be_a(Sentry::ErrorEvent)
    end
  end

  describe ".capture_log" do
    before do
      perform_basic_setup do |config|
        config.traces_sample_rate = 1.0
        config.max_log_events = 1
      end
    end

    it "sends a log event with trace_id" do
      expect do
        Sentry.with_scope do |scope|
          described_class.capture_log("Test", level: :info, tags: { foo: "baz" })
        end
      end.to_not change { sentry_events.count }

      Sentry.get_current_client.flush

      expect(sentry_envelopes.count).to be(1)

      log_event = sentry_logs.first

      expect(log_event[:level]).to eq("info")
      expect(log_event[:trace_id]).to_not be(nil)
      expect(log_event[:span_id]).to_not be(nil)
    end

    it "sends a log event with span_id" do
      transaction = Sentry.start_transaction(name: "test_transaction", op: "test.op")
      span = transaction.start_child(op: "child span")

      Sentry.get_current_scope.set_span(span)

      described_class.capture_log("Test", level: :info, tags: { foo: "baz" })

      transaction.finish

      Sentry.get_current_client.flush

      # 2 envelopes: log and transaction
      expect(sentry_envelopes.size).to be(2)

      log_event = sentry_logs.first

      expect(log_event[:level]).to eq("info")
      expect(log_event[:trace_id]).to eq(span.trace_id)
      expect(log_event[:span_id]).to eq(span.span_id)
    end

    it "includes sentry.origin attribute when origin is provided" do
      expect do
        described_class.capture_log("Database query executed", level: :info, origin: "auto.log.rails.log_subscriber")
      end.to_not change { sentry_events.count }

      Sentry.get_current_client.flush

      expect(sentry_envelopes.count).to eq(1)

      log_event = sentry_logs.first

      expect(log_event[:level]).to eq("info")
      expect(log_event[:body]).to eq("Database query executed")
      expect(log_event[:attributes]).to have_key("sentry.origin")
      expect(log_event[:attributes]["sentry.origin"]).to eq({ value: "auto.log.rails.log_subscriber", type: "string" })
    end

    it "does not include sentry.origin attribute when origin is not provided" do
      expect do
        described_class.capture_log("Manual log message", level: :info)
      end.to_not change { sentry_events.count }

      Sentry.get_current_client.flush

      expect(sentry_envelopes.count).to eq(1)

      log_event = sentry_logs.first

      expect(log_event[:level]).to eq("info")
      expect(log_event[:body]).to eq("Manual log message")
      expect(log_event[:attributes]).not_to have_key("sentry.origin")
    end
  end

  describe ".start_transaction" do
    describe "sampler example" do
      before do
        perform_basic_setup do |config|
          config.traces_sampler = lambda do |sampling_context|
            # if this is the continuation of a trace, just use that decision (rate controlled by the caller)
            unless sampling_context[:parent_sampled].nil?
              next sampling_context[:parent_sampled]
            end

            # transaction_context is the transaction object in hash form
            # keep in mind that sampling happens right after the transaction is initialized
            # e.g. at the beginning of the request
            transaction_context = sampling_context[:transaction_context]

            # transaction_context helps you sample transactions with more sophistication
            # for example, you can provide different sample rates based on the operation or name
            op = transaction_context[:op]
            transaction_name = transaction_context[:name]

            case op
            when /request/
              case transaction_name
              when /health_check/
                0.0
              when /payment/
                0.5
              when /api/
                0.2
              else
                0.1
              end
            when /sidekiq/
              0.01 # you may want to set a lower rate for background jobs if the number is large
            else
              0.0 # ignore all other transactions
            end
          end
        end
      end

      it "prioritizes parent's sampling decision" do
        sampled_trace = "d298e6b033f84659928a2267c3879aaa-2a35b8e9a1b974f4-1"
        unsampled_trace = "d298e6b033f84659928a2267c3879aaa-2a35b8e9a1b974f4-0"
        not_sampled_trace = "d298e6b033f84659928a2267c3879aaa-2a35b8e9a1b974f4-"

        transaction = Sentry.continue_trace({ "sentry-trace" => sampled_trace }, op: "rack.request", name: "/payment")
        described_class.start_transaction(transaction: transaction)

        expect(transaction.sampled).to eq(true)

        transaction = Sentry.continue_trace({ "sentry-trace" => unsampled_trace }, op: "rack.request", name: "/payment")
        described_class.start_transaction(transaction: transaction)

        expect(transaction.sampled).to eq(false)

        transaction = described_class.start_transaction(
          op: "rack.request", name: "/payment", sample_rand: 0.4
        )

        expect(transaction.sampled).to eq(true)
      end

      it "skips /health_check" do
        transaction = described_class.start_transaction(op: "rack.request", name: "/health_check")
        expect(transaction.sampled).to eq(false)
      end

      it "gives /payment 0.5 of rate" do
        transaction = described_class.start_transaction(op: "rack.request", name: "/payment", sample_rand: 0.4)
        expect(transaction.sampled).to eq(true)

        transaction = described_class.start_transaction(op: "rack.request", name: "/payment", sample_rand: 0.6)
        expect(transaction.sampled).to eq(false)
      end

      it "gives /api 0.2 of rate" do
        transaction = described_class.start_transaction(op: "rack.request", name: "/api", sample_rand: 0.1)
        expect(transaction.sampled).to eq(true)

        transaction = described_class.start_transaction(op: "rack.request", name: "/api", sample_rand: 0.3)
        expect(transaction.sampled).to eq(false)
      end

      it "gives other paths 0.1 of rate" do
        transaction = described_class.start_transaction(op: "rack.request", name: "/orders", sample_rand: 0.05)
        expect(transaction.sampled).to eq(true)

        transaction = described_class.start_transaction(op: "rack.request", name: "/orders", sample_rand: 0.2)
        expect(transaction.sampled).to eq(false)
      end

      it "gives sidekiq ops 0.01 of rate" do
        transaction = described_class.start_transaction(op: "sidekiq", sample_rand: 0.005)
        expect(transaction.sampled).to eq(true)

        transaction = described_class.start_transaction(op: "sidekiq", sample_rand: 0.02)
        expect(transaction.sampled).to eq(false)
      end
    end

    context "when tracing is enabled" do
      before do
        Sentry.configuration.traces_sample_rate = 1.0
      end

      it "starts a new transaction" do
        transaction = described_class.start_transaction(op: "foo")
        expect(transaction).to be_a(Sentry::Transaction)
        expect(transaction.op).to eq("foo")
      end

      context "when given an transaction object" do
        it "adds sample decision to it" do
          transaction = Sentry::Transaction.new(name: "test")
          transaction = described_class.start_transaction(transaction: transaction)
          expect(transaction.sampled).to eq(true)
        end

        it "provides proper sampling context to the traces_sampler" do
          context = nil
          Sentry.configuration.traces_sampler = lambda do |sampling_context|
            context = sampling_context
          end

          described_class.start_transaction(op: "foo")

          expect(context[:parent_sampled]).to be_nil
          expect(context[:transaction_context][:op]).to eq("foo")
        end

        it "passes parent_sampled to the sampling_context" do
          context = nil
          Sentry.configuration.traces_sampler = lambda do |sampling_context|
            context = sampling_context
          end

          described_class.start_transaction(parent_sampled: true)
          expect(context[:parent_sampled]).to eq(true)
        end
      end

      context "when given a custom_sampling_context" do
        it "takes that into account" do
          context = nil
          Sentry.configuration.traces_sampler = lambda do |sampling_context|
            context = sampling_context
          end

          described_class.start_transaction(custom_sampling_context: { foo: "bar" })

          expect(context).to include({ foo: "bar" })
        end
      end

      context "when event reporting is not enabled" do
        let(:string_io) { StringIO.new }
        let(:logger) do
          ::Logger.new(string_io)
        end
        before do
          Sentry.configuration.sdk_logger = logger
          Sentry.configuration.enabled_environments = ["production"]
        end

        it "sets @sampled to false and return" do
          transaction = described_class.start_transaction
          expect(transaction).to eq(nil)
          expect(string_io.string).not_to include(
            "[Tracing]"
          )
        end
      end
    end

    context "when tracing is disabled" do
      it "returns nil" do
        expect(described_class.start_transaction(op: "foo")).to eq(nil)
      end
    end

    context "when instrumenter is not :sentry" do
      before do
        perform_basic_setup do |config|
          config.traces_sample_rate = 1.0
          config.instrumenter = :otel
        end
      end

      it "noops without explicit instrumenter" do
        expect(described_class.start_transaction(op: "foo")).to eq(nil)
      end

      it "creates transaction with explicit instrumenter" do
        transaction = described_class.start_transaction(op: "foo", instrumenter: :otel)
        expect(transaction).to be_a(Sentry::Transaction)
      end
    end
  end

  describe ".with_child_span" do
    context "when the current span is nil" do
      before do
        expect(described_class.get_current_scope.get_span).to eq(nil)
      end

      it "yields the block with nil" do
        span = nil
        executed = false

        result = described_class.with_child_span do |child_span|
          span = child_span
          executed = true
          "foobar"
        end

        expect(result).to eq("foobar")
        expect(span).to eq(nil)
        expect(executed).to eq(true)
      end
    end

    context "when the block exits early" do
      let(:transaction) { described_class.start_transaction(name: "request", sampled: true) }

      before do
        perform_basic_setup { |config| config.traces_sample_rate = 1.0 }
        described_class.get_current_scope.set_span(transaction)
      end

      def return_from_child_span
        Sentry.with_child_span(op: "child") { return :returned }
      end

      def expect_finished_child_span
        expect(Sentry.get_current_scope.get_span).to equal(transaction)
        transaction.finish
        expect(last_sentry_event.spans.size).to eq(1)
        expect(last_sentry_event.spans.first).to include(op: "child", timestamp: be_a(Float))
      end

      it "records the span when the block breaks" do
        result = described_class.with_child_span(op: "child") { break :returned }

        expect(result).to eq(:returned)
        expect_finished_child_span
      end

      it "records the span when the block returns from its enclosing method" do
        expect(return_from_child_span).to eq(:returned)
        expect_finished_child_span
      end

      it "records the span when the block throws" do
        result = catch(:finished) do
          described_class.with_child_span(op: "child") { throw :finished, :returned }
        end

        expect(result).to eq(:returned)
        expect_finished_child_span
      end

      it "finishes the span and propagates exceptions outside StandardError" do
        exception = Class.new(Exception).new("stop")

        expect do
          described_class.with_child_span(op: "child") { raise exception }
        end.to raise_error { |raised| expect(raised).to equal(exception) }

        expect_finished_child_span
      end
    end

    context "when the current span is present" do
      let(:parent_span) do
        transaction = described_class.start_transaction(op: "foo")
        Sentry::Span.new(op: "parent", transaction: transaction)
      end

      before do
        described_class.get_current_scope.set_span(parent_span)
      end

      it "records the child span and attaches it to the parent span" do
        child_span = nil

        result = described_class.with_child_span(op: "child") do |span|
          child_span = span
          "foobar"
        end

        expect(result).to eq("foobar")
        expect(child_span.parent_span_id).to eq(parent_span.span_id)
        expect(child_span.timestamp).to be_a(Float)
      end

      context "when instrumenter is not :sentry" do
        before do
          perform_basic_setup do |config|
            config.traces_sample_rate = 1.0
            config.instrumenter = :otel
          end

          described_class.get_current_scope.set_span(parent_span)
        end

        it "yields block with nil without explicit instrumenter" do
          span = nil
          executed = false

          result = described_class.with_child_span do |child_span|
            span = child_span
            executed = true
            "foobar"
          end

          expect(result).to eq("foobar")
          expect(span).to eq(nil)
          expect(executed).to eq(true)
        end

        it "records the child span with explicit instrumenter" do
          child_span = nil

          result = described_class.with_child_span(instrumenter: :otel, op: "child") do |span|
            child_span = span
            "foobar"
          end

          expect(result).to eq("foobar")
          expect(child_span.parent_span_id).to eq(parent_span.span_id)
          expect(child_span.timestamp).to be_a(Float)
        end
      end
    end
  end

  describe ".last_event_id" do
    it "gets the last_event_id from current_hub" do
      expect(described_class.get_current_hub).to receive(:last_event_id)

      described_class.last_event_id
    end
  end

  describe ".add_breadcrumb" do
    it "adds breadcrumb to the current scope" do
      crumb = Sentry::Breadcrumb.new(message: "foo")
      described_class.add_breadcrumb(crumb)

      expect(described_class.get_current_scope.breadcrumbs.peek).to eq(crumb)
    end

    it "triggers before_breadcrumb callback" do
      Sentry.configuration.before_breadcrumb = lambda do |breadcrumb, hint|
        nil
      end

      crumb = Sentry::Breadcrumb.new(message: "foo")

      described_class.add_breadcrumb(crumb)

      expect(described_class.get_current_scope.breadcrumbs.peek).to eq(nil)
    end
  end

  describe ".set_tags" do
    it "adds tags to the current scope" do
      described_class.set_tags(foo: "bar")

      expect(described_class.get_current_scope.tags).to eq(foo: "bar")
    end
  end

  describe ".set_extras" do
    it "adds extras to the current scope" do
      described_class.set_extras(foo: "bar")

      expect(described_class.get_current_scope.extra).to eq(foo: "bar")
    end
  end

  describe ".set_context" do
    it "adds context to the current scope" do
      described_class.set_context("character", { name: "John", age: 25 })

      expect(described_class.get_current_scope.contexts).to include("character" => { name: "John", age: 25 })
    end
  end

  describe ".set_user" do
    it "adds user to the current scope" do
      described_class.set_user(id: 1)

      expect(described_class.get_current_scope.user).to eq(id: 1)
    end
  end

  describe ".set_conversation_id" do
    it "sets the conversation ID on the current scope" do
      described_class.set_conversation_id("conv_123")

      expect(described_class.get_current_scope.conversation_id).to eq("conv_123")
    end
  end

  describe ".set_attributes" do
    it "adds attributes to the current scope" do
      described_class.set_attributes("foo" => "bar", "baz" => 42)

      expect(described_class.get_current_scope.attributes).to eq("foo" => "bar", "baz" => 42)
    end
  end

  describe ".set_attribute" do
    it "adds a single attribute to the current scope" do
      described_class.set_attribute("foo", "bar")

      expect(described_class.get_current_scope.attributes).to eq("foo" => "bar")
    end

    it "wraps the value when given the optional unit: param" do
      described_class.set_attribute("duration", 3600, unit: "second")

      expect(described_class.get_current_scope.attributes).to eq("duration" => { value: 3600, unit: "second" })
    end
  end

  describe ".remove_attribute" do
    it "removes an attribute from the current scope" do
      described_class.set_attribute("foo", "bar")
      described_class.remove_attribute("foo")

      expect(described_class.get_current_scope.attributes).to eq({})
    end
  end

  describe ".add_attachment" do
    it "adds a new attachment to the current scope with provided filename and bytes" do
      described_class.add_attachment(filename: "test.txt", bytes: "test")

      expect(described_class.get_current_scope.attachments.size).to be(1)

      attachment = described_class.get_current_scope.attachments.first
      expect(attachment.filename).to eq("test.txt")
      expect(attachment.bytes).to eq("test")
    end

    it "adds a new attachment to the current scope with provided path to a file" do
      described_class.add_attachment(path: fixture_path("attachment.txt"))

      expect(described_class.get_current_scope.attachments.size).to be(1)

      attachment = described_class.get_current_scope.attachments.first
      expect(attachment.filename).to eq("attachment.txt")
      expect(attachment.payload).to eq("hello world\n")
    end

    it "adds a new attachment to the current scope favoring bytes over path" do
      described_class.add_attachment(path: fixture_path("attachment.txt"), bytes: "test", content_type: "text/plain")

      expect(described_class.get_current_scope.attachments.size).to be(1)

      attachment = described_class.get_current_scope.attachments.first
      expect(attachment.filename).to eq("attachment.txt")
      expect(attachment.content_type).to eq("text/plain")
      expect(attachment.payload).to eq("test")
    end

    it "raises meaningful error when path is invalid" do
      described_class.add_attachment(path: "/not-here/oops")

      expect(described_class.get_current_scope.attachments.size).to be(1)

      attachment = described_class.get_current_scope.attachments.first

      expect { attachment.payload }
        .to raise_error(
          Sentry::Attachment::PathNotFoundError,
            "Failed to read attachment file, file not found: /not-here/oops"
          )
    end

    it "requires either filename or path" do
      expect { described_class.add_attachment(bytes: "test") }.to raise_error(ArgumentError, "filename or path is required")
    end
  end

  describe ".csp_report_uri" do
    it "returns the csp_report_uri generated from the main Configuration" do
      expect(Sentry.configuration).to receive(:csp_report_uri).and_call_original

      expect(described_class.csp_report_uri).to eq("http://sentry.localdomain/api/42/security/?sentry_key=12345&sentry_environment=development")
    end
  end

  describe ".exception_captured?" do
    let(:exception) { Exception.new }

    it "returns true if the exception has been captured by the SDK" do
      expect(described_class.exception_captured?(exception)).to eq(false)

      described_class.capture_exception(exception)

      expect(described_class.exception_captured?(exception)).to eq(true)
    end
  end

  describe ".get_traceparent" do
    it "returns a valid traceparent header from scope propagation context" do
      traceparent = described_class.get_traceparent
      propagation_context = described_class.get_current_scope.propagation_context

      expect(traceparent).to match(Sentry::PropagationContext::SENTRY_TRACE_REGEXP)
      expect(traceparent).to eq("#{propagation_context.trace_id}-#{propagation_context.span_id}")
    end

    context "with tracing" do
      before do
        perform_basic_setup do |config|
          config.traces_sample_rate = 1.0
        end
      end

      it "returns a valid traceparent header from scope current span" do
        transaction = described_class.start_transaction(op: "foo", sampled: true)
        span = transaction.start_child(op: "parent")
        described_class.get_current_scope.set_span(span)

        traceparent = described_class.get_traceparent

        expect(traceparent).to match(Sentry::PropagationContext::SENTRY_TRACE_REGEXP)
        expect(traceparent).to eq("#{span.trace_id}-#{span.span_id}-1")
      end
    end
  end

  describe ".get_baggage" do
    it "returns a valid baggage header from scope propagation context" do
      baggage = described_class.get_baggage
      propagation_context = described_class.get_current_scope.propagation_context

      expect(baggage).to eq("sentry-trace_id=#{propagation_context.trace_id},sentry-sample_rand=#{Sentry::Utils::SampleRand.format(propagation_context.sample_rand)},sentry-environment=development,sentry-public_key=12345")
    end

    context "with tracing" do
      before do
        perform_basic_setup do |config|
          config.traces_sample_rate = 1.0
        end
      end

      it "returns a valid baggage header from scope current span" do
        transaction = described_class.start_transaction(op: "foo", sampled: true)
        span = transaction.start_child(op: "parent")
        described_class.get_current_scope.set_span(span)

        baggage = described_class.get_baggage

        expect(baggage).to eq("sentry-trace_id=#{span.trace_id},sentry-sample_rate=1.0,sentry-sample_rand=#{Sentry::Utils::SampleRand.format(transaction.sample_rand)},sentry-sampled=true,sentry-environment=development,sentry-public_key=12345")
      end
    end
  end

  describe ".get_trace_propagation_headers" do
    it "returns a Hash of sentry-trace and baggage" do
      expect(described_class.get_trace_propagation_headers).to eq({
        "sentry-trace" => described_class.get_traceparent,
        "baggage" => described_class.get_baggage
      })
    end
  end

  describe ".get_trace_propagation_meta" do
    it "returns meta tags for sentry-trace and baggage" do
      meta = <<~META
      <meta name="sentry-trace" content="#{described_class.get_traceparent}">
      <meta name="baggage" content="#{described_class.get_baggage}">
      META

      expect(described_class.get_trace_propagation_meta).to eq(meta.chomp)
    end
  end

  describe ".register_external_propagation_context" do
    after do
      described_class.clear_external_propagation_context
    end

    it "registers a callback function" do
      described_class.register_external_propagation_context do
        ["trace123", "span456"]
      end

      expect(described_class.get_external_propagation_context).to eq(["trace123", "span456"])
    end
  end

  describe ".get_external_propagation_context" do
    after do
      described_class.clear_external_propagation_context
    end

    it "returns nil when no callback is registered" do
      expect(described_class.get_external_propagation_context).to be_nil
    end

    it "returns nil when callback returns nil" do
      described_class.register_external_propagation_context do
        nil
      end

      expect(described_class.get_external_propagation_context).to be_nil
    end

    it "returns the result from the callback" do
      described_class.register_external_propagation_context do
        ["abc123def456789012345678901234", "1234567890abcdef"]
      end

      result = described_class.get_external_propagation_context
      expect(result).to eq(["abc123def456789012345678901234", "1234567890abcdef"])
    end

    it "catches errors from the callback and returns nil" do
      described_class.register_external_propagation_context do
        raise "Something went wrong"
      end

      expect(described_class.get_external_propagation_context).to be_nil
    end
  end

  describe ".continue_trace" do
    context "without incoming sentry trace" do
      let(:env) { { "HTTP_FOO" => "bar" } }

      it "returns nil with tracing disabled" do
        expect(described_class.continue_trace(env)).to eq(nil)
      end

      it "returns nil with tracing enabled" do
        Sentry.configuration.traces_sample_rate = 1.0
        expect(described_class.continue_trace(env)).to eq(nil)
      end

      it "sets new propagation context on scope" do
        expect(Sentry.get_current_scope).to receive(:generate_propagation_context).and_call_original
        described_class.continue_trace(env)

        propagation_context = Sentry.get_current_scope.propagation_context
        expect(propagation_context.incoming_trace).to eq(false)
      end
    end

    context "with incoming sentry trace" do
      let(:incoming_prop_context) { Sentry::PropagationContext.new(Sentry::Scope.new) }
      let(:env) do
        {
          "HTTP_SENTRY_TRACE" => incoming_prop_context.get_traceparent,
          "HTTP_BAGGAGE" => incoming_prop_context.get_baggage.serialize
        }
      end

      it "returns nil with tracing disabled" do
        expect(described_class.continue_trace(env)).to eq(nil)
      end

      it "sets new propagation context from env on scope" do
        expect(Sentry.get_current_scope).to receive(:generate_propagation_context).and_call_original
        described_class.continue_trace(env)

        propagation_context = Sentry.get_current_scope.propagation_context
        expect(propagation_context.incoming_trace).to eq(true)
        expect(propagation_context.trace_id).to eq(incoming_prop_context.trace_id)
        expect(propagation_context.parent_span_id).to eq(incoming_prop_context.span_id)
        expect(propagation_context.parent_sampled).to eq(nil)
        expect(propagation_context.baggage.items).to eq(incoming_prop_context.get_baggage.items)
        expect(propagation_context.baggage.mutable).to eq(false)
      end

      it "returns new Transaction with tracing enabled" do
        Sentry.configuration.traces_sample_rate = 1.0

        transaction = described_class.continue_trace(env, name: "foobar")
        expect(transaction).to be_a(Sentry::Transaction)
        expect(transaction.name).to eq("foobar")
        expect(transaction.trace_id).to eq(incoming_prop_context.trace_id)
        expect(transaction.parent_span_id).to eq(incoming_prop_context.span_id)
        expect(transaction.baggage.items).to eq(incoming_prop_context.get_baggage.items)
        expect(transaction.baggage.mutable).to eq(false)
      end

      describe "sample_rand propagation" do
        before do
          Sentry.configuration.traces_sample_rate = 1.0
        end

        context "with sample_rand in incoming baggage" do
          let(:env) do
            {
              "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-1",
              "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rand=0.123456"
            }
          end

          it "propagates sample_rand from PropagationContext to Transaction" do
            # This is the critical test that would have caught the bug
            transaction = described_class.continue_trace(env, name: "test")

            # Get the PropagationContext that was created
            propagation_context = Sentry.get_current_scope.propagation_context

            # Verify PropagationContext extracted sample_rand from baggage
            expect(propagation_context.sample_rand).to eq(0.123456)

            # Verify Transaction received the same sample_rand (this was the bug)
            expect(transaction.sample_rand).to eq(0.123456)
          end

          it "uses propagated sample_rand for sampling decision" do
            # Test with sample_rand that should result in sampling
            transaction = described_class.continue_trace(env, name: "test")
            described_class.start_transaction(transaction: transaction)

            # With sample_rand=0.123456 and traces_sample_rate=1.0, should be sampled
            expect(transaction.sampled).to be true
          end

          it "maintains sample_rand consistency across the trace" do
            transaction = described_class.continue_trace(env, name: "test")

            # The sample_rand should be included in outgoing baggage
            baggage = transaction.get_baggage
            expect(baggage.items["sample_rand"]).to eq("0.123456")
          end
        end

        context "with different sample_rand values" do
          [0.000001, 0.123456, 0.500000, 0.999999].each do |sample_rand|
            it "correctly propagates sentry-sample_rand=#{sample_rand}" do
              env = {
                "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-1",
                "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rand=#{sample_rand}"
              }

              transaction = described_class.continue_trace(env, name: "test")
              expect(transaction.sample_rand).to eq(sample_rand)
            end
          end
        end

        context "without sample_rand in incoming baggage" do
          let(:env) do
            {
              "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-1",
              "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700"
            }
          end

          it "propagates deterministic sample_rand from PropagationContext to Transaction" do
            transaction = described_class.continue_trace(env, name: "test")

            # Get the PropagationContext that was created
            propagation_context = Sentry.get_current_scope.propagation_context

            # Both should have the same deterministic sample_rand
            expect(transaction.sample_rand).to eq(propagation_context.sample_rand)

            # Should be deterministic based on trace_id
            generator = Sentry::Utils::SampleRand.new(trace_id: "771a43a4192642f0b136d5159a501700")
            expected = generator.generate_from_trace_id
            expect(transaction.sample_rand).to eq(expected)
          end
        end

        context "with invalid sample_rand in baggage" do
          let(:env) do
            {
              "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-1",
              "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rand=1.5"
            }
          end

          it "falls back to deterministic sample_rand generation" do
            transaction = described_class.continue_trace(env, name: "test")

            # Should fall back to deterministic generation
            generator = Sentry::Utils::SampleRand.new(trace_id: "771a43a4192642f0b136d5159a501700")
            expected = generator.generate_from_trace_id
            expect(transaction.sample_rand).to eq(expected)
          end
        end

        context "sampling decision consistency" do
          it "makes consistent sampling decisions based on sample_rand" do
            # Test case where sample_rand < sample_rate (should be sampled)
            env_sampled = {
              "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-",
              "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rand=0.3"
            }

            Sentry.configuration.traces_sample_rate = 0.5
            transaction_sampled = described_class.continue_trace(env_sampled, name: "test")
            described_class.start_transaction(transaction: transaction_sampled)
            expect(transaction_sampled.sampled).to be true

            # Test case where sample_rand >= sample_rate (should not be sampled)
            env_not_sampled = {
              "HTTP_SENTRY_TRACE" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-",
              "HTTP_BAGGAGE" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rand=0.7"
            }

            transaction_not_sampled = described_class.continue_trace(env_not_sampled, name: "test")
            described_class.start_transaction(transaction: transaction_not_sampled)
            expect(transaction_not_sampled.sampled).to be false
          end
        end
      end
    end
  end

  describe 'release detection' do
    let(:fake_root) { "/tmp/sentry/" }

    before do
      allow_any_instance_of(Sentry::Configuration).to receive(:project_root).and_return(fake_root)
      ENV["SENTRY_DSN"] = Sentry::TestHelper::DUMMY_DSN
    end

    it 'defaults to nil' do
      described_class.init
      expect(described_class.configuration.release).to eq(nil)
    end

    it "respects user's config" do
      described_class.init do |config|
        config.release = "foo"
      end

      expect(described_class.configuration.release).to eq("foo")
    end

    it 'uses `SENTRY_RELEASE` env variable' do
      ENV['SENTRY_RELEASE'] = 'v1'

      described_class.init
      expect(described_class.configuration.release).to eq('v1')

      ENV.delete('SENTRY_CURRENT_ENV')
    end

    context "when the DSN is not set" do
      before do
        ENV.delete("SENTRY_DSN")
      end

      it "doesn't detect release" do
        ENV['SENTRY_RELEASE'] = 'v1'

        described_class.init
        expect(described_class.configuration.release).to eq(nil)

        ENV.delete('SENTRY_CURRENT_ENV')
      end
    end

    context "when the SDK is not enabled under the current env" do
      it "doesn't detect release" do
        ENV['SENTRY_RELEASE'] = 'v1'

        described_class.init do |config|
          config.enabled_environments = "production"
        end

        expect(described_class.configuration.release).to eq(nil)

        ENV.delete('SENTRY_CURRENT_ENV')
      end
    end

    it 'uses `KAMAL_VERSION` env variable' do
      ENV['KAMAL_VERSION'] = 'GIT_SHA'

      described_class.init
      expect(described_class.configuration.release).to eq('GIT_SHA')

      ENV.delete('KAMAL_VERSION')
    end

    it 'uses `LARAVEL_CLOUD_COMMIT_SHA` env variable' do
      ENV['LARAVEL_CLOUD_COMMIT_SHA'] = 'CLOUD_SHA'

      described_class.init
      expect(described_class.configuration.release).to eq('CLOUD_SHA')

      ENV.delete('LARAVEL_CLOUD_COMMIT_SHA')
    end

    context "when git is available" do
      before do
        allow(File).to receive(:directory?).and_return(false)
        allow(File).to receive(:directory?).with(".git").and_return(true)
      end
      it 'gets release from git' do
        allow(Sentry).to receive(:`).with("git rev-parse HEAD 2>&1").and_return("COMMIT_SHA")

        described_class.init
        expect(described_class.configuration.release).to eq('COMMIT_SHA')
      end
    end

    context "when Capistrano is available" do
      let(:revision) { "2019010101000" }

      before do
        Dir.mkdir(fake_root) unless Dir.exist?(fake_root)
        File.write(filename, file_content)
      end

      after do
        File.delete(filename)
        Dir.delete(fake_root)
      end

      context "when the REVISION file is present" do
        let(:filename) do
          File.join(fake_root, "REVISION")
        end
        let(:file_content) { revision }

        it "gets release from the REVISION file" do
          described_class.init
          expect(described_class.configuration.release).to eq(revision)
        end
      end

      context "when the revisions.log file is present" do
        let(:filename) do
          File.join(fake_root, "..", "revisions.log")
        end
        let(:file_content) do
          "Branch master (at COMMIT_SHA) deployed as release #{revision} by alice"
        end

        it "gets release from the REVISION file" do
          described_class.init
          expect(described_class.configuration.release).to eq(revision)
        end
      end
    end

    context "when running on heroku" do
      before do
        allow(File).to receive(:directory?).and_return(false)
        allow(File).to receive(:directory?).with("/etc/heroku").and_return(true)
      end

      context "when it's on heroku ci" do
        it "returns nil" do
          begin
            original_ci_val = ENV["CI"]
            ENV["CI"] = "true"

            described_class.init
            expect(described_class.configuration.release).to eq(nil)
          ensure
            ENV["CI"] = original_ci_val
          end
        end
      end

      context "when it's not on heroku ci" do
        around do |example|
          begin
            original_ci_val = ENV["CI"]
            ENV["CI"] = nil

            example.run
          ensure
            ENV["CI"] = original_ci_val
          end
        end

        it "returns nil + logs an warning if HEROKU_BUILD_COMMIT is not set" do
          string_io = StringIO.new
          logger = Logger.new(string_io)

          described_class.init do |config|
            config.sdk_logger = logger
          end

          expect(described_class.configuration.release).to eq(nil)
          expect(string_io.string).to include(Sentry::Configuration::HEROKU_DYNO_METADATA_MESSAGE)
        end

        it "returns HEROKU_BUILD_COMMIT" do
          begin
            ENV["HEROKU_BUILD_COMMIT"] = "REVISION"

            described_class.init
            expect(described_class.configuration.release).to eq("REVISION")
          ensure
            ENV["HEROKU_BUILD_COMMIT"] = nil
          end
        end

        it "falls back to HEROKU_SLUG_COMMIT when HEROKU_BUILD_COMMIT is not set" do
          begin
            ENV["HEROKU_SLUG_COMMIT"] = "SLUG_REVISION"

            described_class.init
            expect(described_class.configuration.release).to eq("SLUG_REVISION")
          ensure
            ENV["HEROKU_SLUG_COMMIT"] = nil
          end
        end

        it "prefers HEROKU_BUILD_COMMIT over HEROKU_SLUG_COMMIT" do
          begin
            ENV["HEROKU_BUILD_COMMIT"] = "BUILD_REVISION"
            ENV["HEROKU_SLUG_COMMIT"] = "SLUG_REVISION"

            described_class.init
            expect(described_class.configuration.release).to eq("BUILD_REVISION")
          ensure
            ENV["HEROKU_BUILD_COMMIT"] = nil
            ENV["HEROKU_SLUG_COMMIT"] = nil
          end
        end
      end

      context "when having an error detecting the release" do
        it "logs the error" do
          string_io = StringIO.new
          logger = Logger.new(string_io)
          allow(Sentry::ReleaseDetector).to receive(:detect_release_from_git).and_raise(TypeError.new)

          described_class.init do |config|
            config.sdk_logger = logger
          end

          expect(string_io.string).to include("ERROR -- sentry: Error detecting release: TypeError")
        end
      end
    end
  end

  describe ".close" do
    context "when closing initialized SDK" do
      it "not initialized?" do
        expect(described_class.initialized?).to eq(true)
        described_class.close
        expect(described_class.initialized?).to eq(false)
      end

      it "removes main hub" do
        expect(described_class.get_main_hub).to be_a(Sentry::Hub)
        described_class.close
        expect(described_class.get_main_hub).to eq(nil)
      end

      it "removes thread local" do
        expect(Thread.current.thread_variable_get(described_class::THREAD_LOCAL)).to be_a(Sentry::Hub)
        described_class.close
        expect(Thread.current.thread_variable_get(described_class::THREAD_LOCAL)).to eq(nil)
      end

      it "calls background worker shutdown" do
        expect(described_class.background_worker).to receive(:shutdown)
        described_class.close
      end

      it "kills session flusher" do
        expect(described_class.session_flusher).to receive(:kill)
        described_class.close
        expect(described_class.session_flusher).to eq(nil)
      end

      it "disables Tracepoint" do
        perform_basic_setup do |config|
          config.data_collection.stack_frame_variables = true
        end

        expect(described_class.exception_locals_tp).to receive(:disable).and_call_original
        described_class.close
      end

      it "kills backpressure monitor" do
        perform_basic_setup { |c| c.enable_backpressure_handling = true }
        expect(described_class.backpressure_monitor).to receive(:kill)
        described_class.close
        expect(described_class.backpressure_monitor).to eq(nil)
      end

      it "flushes transport" do
        expect(described_class.get_current_client).to receive(:flush)
        described_class.close
      end

      it "kills telemetry workers" do
        client = described_class.get_current_client
        client.log_event_buffer.add_item(Sentry::LogEvent.new(level: :info, body: "log"))
        client.metric_event_buffer.add_item(Sentry::MetricEvent.new(name: "metric", type: :counter, value: 1))
        log_thread = client.log_event_buffer.thread
        metric_thread = client.metric_event_buffer.thread

        described_class.close

        expect(log_thread.join(1)).to eq(log_thread)
        expect(metric_thread.join(1)).to eq(metric_thread)
        expect(log_thread).not_to be_alive
        expect(metric_thread).not_to be_alive
      end

      it "flushes session flusher" do
        expect(described_class.session_flusher).to receive(:flush)
        described_class.close
      end

      it "finishes closing when the client report cannot be sent" do
        transport = described_class.get_current_client.transport
        transport.record_lost_event(:network_error, "error")
        allow(transport).to receive(:send_envelope).and_raise(Sentry::ExternalError, "the server responded with status 503")
        expect(described_class.background_worker).to receive(:shutdown).and_call_original

        expect { described_class.close }.not_to raise_error
        expect(described_class.get_main_hub).to eq(nil)
      end
    end

    it "can reinitialize closed SDK" do
      transport = Sentry.get_current_client.transport

      expect do
        described_class.capture_event(event)
      end.to change { transport.events.count }.by(1)

      described_class.close

      expect do
        described_class.capture_event(event)
      end.to change { transport.events.count }.by(0)

      perform_basic_setup

      expect(described_class.initialized?).to eq(true)

      new_transport = described_class.get_current_client.transport

      expect do
        described_class.capture_event(event)
      end.to change { new_transport.events.count }.by(1)
    end
  end

  describe "patching" do
    let(:target_class) { Class.new }

    let(:module_patch) do
      Module.new do
        def foo; end
      end
    end

    context "with target and patch to prepend" do
      before do
        described_class.register_patch(:module_patch, module_patch, target_class)
      end

      it "does not prepend patch if not in enabled_patches" do
        expect(target_class.ancestors).not_to include(module_patch)
        expect(target_class.instance_methods).not_to include(:foo)
      end

      it "prepends patch if in enabled_patches" do
        expect(target_class).to receive(:prepend).with(module_patch).and_call_original
        perform_basic_setup  { |c| c.enabled_patches = %i[module_patch] }

        expect(target_class.ancestors.first).to eq(module_patch)
        expect(target_class.instance_methods).to include(:foo)
      end
    end

    context "with block" do
      before do
        described_class.register_patch(:block_patch) do
          target_class.send(:prepend, module_patch)
        end
      end

      it "does not call block if not in enabled_patches" do
        expect(target_class.ancestors).not_to include(module_patch)
        expect(target_class.instance_methods).not_to include(:foo)
      end

      it "calls block if in enabled_patches" do
        expect(target_class).to receive(:prepend).with(module_patch).and_call_original
        perform_basic_setup  { |c| c.enabled_patches = %i[block_patch] }

        expect(target_class.ancestors.first).to eq(module_patch)
        expect(target_class.instance_methods).to include(:foo)
      end
    end

    context "with patch and block" do
      it "raises error" do
        expect do
          described_class.register_patch(:bad_patch, module_patch, target_class) do
            target_class.send(:prepend, module_patch)
          end
        end.to raise_error(ArgumentError, "Please provide either a patch and its target OR a block, but not both")
      end
    end
  end
end
