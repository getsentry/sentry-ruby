# frozen_string_literal: true

RSpec.describe Sentry::Client do
  let(:configuration) do
    Sentry::Configuration.new.tap do |config|
      config.sdk_logger = Logger.new(nil)
      config.dsn = Sentry::TestHelper::DUMMY_DSN
      config.transport.transport_class = Sentry::DummyTransport
    end
  end

  before do
    stub_request(:post, Sentry::TestHelper::DUMMY_DSN)
    allow(Sentry).to receive(:configuration).and_return configuration
    allow(Sentry).to receive(:initialized?).and_return(true)
  end

  after do
    allow(Sentry).to receive(:initialized?).and_call_original
  end

  subject(:client) { Sentry::Client.new(configuration) }

  let(:hub) do
    Sentry::Hub.new(client, Sentry::Scope.new)
  end

  let(:transaction) do
    configuration.traces_sample_rate = 1.0

    transaction = hub.start_transaction(name: "test transaction", op: "rack.request")
    5.times { |i| transaction.with_child_span(description: "span_#{i}") { } }
    transaction
  end
  let(:transaction_event) { client.event_from_transaction(transaction) }

  describe "#capture_event" do
    let(:message) { "Test message" }
    let(:scope) { Sentry::Scope.new }
    let(:event) { client.event_from_message(message) }

    context "with sample_rate set" do
      before do
        configuration.sample_rate = 0.5
        configuration.background_worker_threads = 0
      end

      context "with Event" do
        it "sends the event when it's sampled" do
          allow(Random).to receive(:rand).and_return(0.49)
          client.capture_event(event, scope)
          expect(client.transport.events.count).to eq(1)
        end

        it "doesn't send the event when it's not sampled" do
          allow(Random).to receive(:rand).and_return(0.51)
          client.capture_event(event, scope)
          expect(client.transport).to have_recorded_lost_event(:sample_rate, 'error')
          expect(client.transport.events.count).to eq(0)
        end
      end

      context "with TransactionEvent" do
        it "ignores the sampling" do
          allow(Random).to receive(:rand).and_return(0.51)
          client.capture_event(transaction_event, scope)
          expect(client.transport.events.count).to eq(1)
        end
      end
    end

    context "with spotlight and a sample rate of 0" do
      let(:spotlight_events) { [] }

      before do
        configuration.spotlight = true
        configuration.sample_rate = 0.0
        configuration.background_worker_threads = 0
        allow(client.spotlight_transport).to receive(:send_event) { |event| spotlight_events << event }
      end

      let(:unsampled_transaction) do
        configuration.traces_sample_rate = 0.0
        hub.start_transaction(name: "test transaction").tap do |transaction|
          transaction.with_child_span(description: "child") { }
        end
      end

      it "sends the event to Spotlight only" do
        expect(client.capture_event(event, scope)).to be_nil

        expect(spotlight_events).to eq([event])
        expect(client.transport.events).to be_empty
        expect(client.transport.discarded_events).to eq({ [:sample_rate, "error"] => 1 })
      end

      it "sends the transaction with its spans to Spotlight only" do
        allow(Sentry).to receive(:get_current_hub).and_return(hub)
        unsampled_transaction.finish

        expect(spotlight_events.map { |event| event.spans.map { |span| span[:description] } }).to eq([["child"]])
        expect(client.transport.events).to be_empty
        expect(client.transport.discarded_events).to eq({
          [:sample_rate, "transaction"] => 1, [:sample_rate, "span"] => 1
        })
      end

      it "doesn't send a transaction with an ignored status code" do
        allow(Sentry).to receive(:get_current_hub).and_return(hub)
        unsampled_transaction.set_http_status(404)
        unsampled_transaction.finish

        expect(spotlight_events).to be_empty
      end

      it "doesn't send or count what before_send drops" do
        configuration.before_send = ->(_event, _hint) { }
        client.capture_event(event, scope)

        expect(spotlight_events).to be_empty
        expect(client.transport.discarded_events).to eq({ [:sample_rate, "error"] => 1 })
      end

      it "sends a new event from before_send to Spotlight only" do
        replacement = client.event_from_message("replacement")
        configuration.before_send = ->(_event, _hint) { replacement }
        client.capture_event(event, scope)

        expect(spotlight_events).to eq([replacement])
        expect(client.transport.events).to be_empty
      end
    end

    context "with spotlight and no traces sample rate" do
      let(:spotlight_events) { [] }

      before do
        configuration.background_worker_threads = 0
        configuration.spotlight = true
        allow(Sentry).to receive(:get_current_hub).and_return(hub)
        allow(client.spotlight_transport).to receive(:send_event) { |event| spotlight_events << event }
      end

      def trace_headers
        sentry_trace, baggage = hub.get_trace_propagation_headers.values_at("sentry-trace", "baggage")
        sampling_values = Sentry::Baggage.from_incoming_header(baggage).items.slice("sampled", "sample_rate")
        [sentry_trace, sampling_values]
      end

      it "sends the transaction to Spotlight only and doesn't count it as lost" do
        transaction = hub.start_transaction(name: "test transaction")
        transaction.with_child_span(description: "child") { }
        transaction.finish

        expect(spotlight_events.map { |event| event.spans.map { |span| span[:description] } }).to eq([["child"]])
        expect(client.transport.events).to be_empty
        expect(client.transport.discarded_events).to be_empty
      end

      it "adds no sampling decision to trace headers" do
        transaction = hub.start_transaction(name: "test transaction")
        hub.current_scope.set_span(transaction)

        expect(trace_headers).to eq(["#{transaction.trace_id}-#{transaction.span_id}", {}])
      end

      it "ignores a decision that is made for the transaction" do
        expect(hub.start_transaction(name: "test transaction", sampled: true).sampled).to be_nil
      end

      it "passes on the incoming decision in baggage, and no flag" do
        transaction = hub.continue_trace({
          "sentry-trace" => "771a43a4192642f0b136d5159a501700-7c51afd529da4a2a-1",
          "baggage" => "sentry-trace_id=771a43a4192642f0b136d5159a501700,sentry-sample_rate=0.5,sentry-sampled=true"
        })
        transaction = hub.start_transaction(transaction: transaction)
        hub.current_scope.set_span(transaction)

        expect(trace_headers).to eq([
          "771a43a4192642f0b136d5159a501700-#{transaction.span_id}", { "sample_rate" => "0.5", "sampled" => "true" }
        ])
      end

      it "starts no transaction without Spotlight" do
        configuration.spotlight = false

        expect(hub.start_transaction(name: "test transaction")).to be_nil
      end
    end

    context "with background_worker enabled (default)" do
      before do
        Sentry.background_worker = Sentry::BackgroundWorker.new(configuration)
        configuration.before_send = lambda do |event, _hint|
          sleep 0.1
          event
        end
      end

      it "sends events asynchronously" do
        client.capture_event(event, scope)

        expect(client.transport.events.count).to eq(0)

        sleep(0.2)

        expect(client.transport.events.count).to eq(1)
      end

      context "with hint: { background: false }" do
        it "sends the event immediately" do
          client.capture_event(event, scope, { background: false })

          expect(client.transport.events.count).to eq(1)
        end
      end

      context "with config.background_worker_threads set to 0 on the fly" do
        it "sends the event immediately" do
          configuration.background_worker_threads = 0

          client.capture_event(event, scope)

          expect(client.transport.events.count).to eq(1)
        end
      end

      it "records queue overflow for error event" do
        allow(Sentry.background_worker).to receive(:perform).and_return(false)

        client.capture_event(event, scope)
        expect(client.transport).to have_recorded_lost_event(:queue_overflow, 'error')

        expect(client.transport.events.count).to eq(0)
        sleep(0.2)
        expect(client.transport.events.count).to eq(0)
      end

      it "records queue overflow for transaction event with span counts" do
        allow(Sentry.background_worker).to receive(:perform).and_return(false)

        client.capture_event(transaction_event, scope)
        expect(client.transport).to have_recorded_lost_event(:queue_overflow, 'transaction')
        expect(client.transport).to have_recorded_lost_event(:queue_overflow, 'span', num: 6)

        expect(client.transport.events.count).to eq(0)
        sleep(0.2)
        expect(client.transport.events.count).to eq(0)
      end
    end
  end

  describe "#send_event" do
    let(:event_object) do
      client.event_from_exception(ZeroDivisionError.new("divided by 0"))
    end

    let(:check_in_event) { client.event_from_check_in("test_slug", :ok)  }

    shared_examples "Event in send_event" do
      context "when there's an exception" do
        before do
          expect(client.transport).to receive(:send_event).and_raise(Sentry::ExternalError.new("networking error"))
        end

        it "raises the error" do
          expect do
            client.send_event(event)
          end.to raise_error(Sentry::ExternalError, "networking error")
        end
      end

      it "sends data through the transport" do
        expect(client.transport).to receive(:send_event).with(event)
        client.send_event(event)
      end

      it "applies before_send callback before sending the event" do
        configuration.before_send = lambda do |event, _hint|
          event.tags[:called] = true
          event
        end

        client.send_event(event)
        expect(event.tags[:called]).to eq(true)
      end

      it "doesn't apply before_send_transaction to Event" do
        dbl = double("before_send_transaction")
        allow(dbl).to receive(:call)
        configuration.before_send_transaction = dbl

        expect(dbl).not_to receive(:call)
        client.send_event(event)
      end

      it "warns if before_send returns nil" do
        string_io = StringIO.new
        logger = Logger.new(string_io, level: :debug)
        configuration.sdk_logger = logger
        configuration.before_send = lambda do |_event, _hint|
          nil
        end

        client.send_event(event)
        expect(string_io.string).to include("Discarded event because before_send didn't return a Sentry::ErrorEvent object but an instance of NilClass")
      end

      it "warns if before_send returns non-Event objects" do
        string_io = StringIO.new
        logger = Logger.new(string_io, level: :debug)
        configuration.sdk_logger = logger
        configuration.before_send = lambda do |_event, _hint|
          123
        end

        return_value = client.send_event(event)
        expect(string_io.string).to include("Discarded event because before_send didn't return a Sentry::ErrorEvent object but an instance of Integer")
        expect(return_value).to eq(nil)
      end
    end

    it_behaves_like "Event in send_event" do
      let(:event) { event_object }
    end

    shared_examples "TransactionEvent in send_event" do
      it "sends data through the transport" do
        client.send_event(event)
      end

      it "doesn't apply before_send to TransactionEvent" do
        configuration.before_send = lambda do |event, _hint|
          raise "shouldn't trigger me"
        end

        client.send_event(event)
      end

      it "applies before_send_transaction callback before sending the event" do
        configuration.before_send_transaction = lambda do |event, _hint|
          event.tags[:called] = true
          event
        end

        client.send_event(event)
        expect(event.tags[:called]).to eq(true)
      end

      it "warns if before_send_transaction returns nil" do
        string_io = StringIO.new
        logger = Logger.new(string_io, level: :debug)
        configuration.sdk_logger = logger
        configuration.before_send_transaction = lambda do |_event, _hint|
          nil
        end

        return_value = client.send_event(event)
        expect(string_io.string).to include("Discarded event because before_send_transaction didn't return a Sentry::TransactionEvent object but an instance of NilClass")
        expect(return_value).to be_nil
      end
    end

    it_behaves_like "TransactionEvent in send_event" do
      let(:event) { transaction_event }
    end

    shared_examples "CheckInEvent in send_event" do
      it "sends data through the transport" do
        client.send_event(event)
      end

      it "doesn't apply before_send to CheckInEvent" do
        configuration.before_send = lambda do |event, _hint|
          raise "shouldn't trigger me"
        end

        client.send_event(event)
      end

      it "doesn't apply before_send_transaction to CheckInEvent" do
        configuration.before_send_transaction = lambda do |event, _hint|
          raise "shouldn't trigger me"
        end

        client.send_event(event)
      end

      it "applies before_send_check_in callback before sending the event" do
        called = false
        configuration.before_send_check_in = lambda do |event, _hint|
          called = true
          event
        end

        client.send_event(event)
        expect(called).to eq(true)
      end

      it "warns if before_send_check_in returns nil" do
        string_io = StringIO.new
        logger = Logger.new(string_io, level: :debug)
        configuration.sdk_logger = logger
        configuration.before_send_check_in = lambda do |_event, _hint|
          nil
        end

        return_value = client.send_event(event)
        expect(string_io.string).to include("Discarded event because before_send_check_in didn't return a Sentry::CheckInEvent object but an instance of NilClass")
        expect(return_value).to be_nil
      end
    end

    it_behaves_like "CheckInEvent in send_event" do
      let(:event) { check_in_event }
    end
  end

  describe "integrated error handling testing with HTTPTransport" do
    let(:string_io) { StringIO.new }
    let(:logger) do
      ::Logger.new(string_io)
    end
    let(:configuration) do
      Sentry::Configuration.new.tap do |config|
        config.dsn = Sentry::TestHelper::DUMMY_DSN
        config.sdk_logger = logger
      end
    end

    let(:message) { "Test message" }
    let(:scope) { Sentry::Scope.new }
    let(:event) { client.event_from_message(message) }

    describe "#capture_event" do
      context "when scope.apply_to_event returns nil" do
        before do
          scope.add_event_processor do |event, hint|
            nil
          end
        end

        it "discards the event and logs a info" do
          expect(client.capture_event(event, scope)).to be_nil

          expect(string_io.string).to match(/Discarded event because one of the event processors returned nil/)
        end

        it "records correct client report for error event" do
          client.capture_event(event, scope)
          expect(client.transport).to have_recorded_lost_event(:event_processor, 'error')
        end

        it "records correct transaction and span client reports for transaction event" do
          client.capture_event(transaction_event, scope)
          expect(client.transport).to have_recorded_lost_event(:event_processor, 'transaction')
          expect(client.transport).to have_recorded_lost_event(:event_processor, 'span', num: 6)
        end
      end

      context "when scope.apply_to_event modifies spans" do
        before do
          scope.add_event_processor do |event, hint|
            2.times { event.spans.pop }
            event
          end
        end

        it "records correct span delta client report for transaction event" do
          client.capture_event(transaction_event, scope)
          expect(client.transport).to have_recorded_lost_event(:event_processor, 'span', num: 2)
        end
      end

      context "when scope contains a malformed query string", when: :rack_available? do
        before do
          configuration.background_worker_threads = 0
          stub_request(:post, "http://sentry.localdomain/sentry/api/42/envelope/").to_return(status: 200)
          env = Rack::MockRequest.env_for("/test")
          env["QUERY_STRING"] = "a=%"
          scope.set_rack_env(env)
        end

        it "still captures the event" do
          expect(client.capture_event(event, scope)).to eq(event)
          expect(event.request.query_string).to be_nil
        end
      end

      context "when scope.apply_to_event fails" do
        before do
          scope.add_event_processor do
            raise TypeError
          end
        end

        it "swallows the event and logs the failure" do
          expect(client.capture_event(event, scope)).to be_nil

          expect(string_io.string).to match(/Error in event_processor callback: TypeError/)
          expect(string_io.string).not_to match(__FILE__)
        end

        context "with config.debug = true" do
          before do
            configuration.debug = true
          end
          it "logs the error with backtrace" do
            expect(client.capture_event(event, scope)).to be_nil

            expect(string_io.string).to match(/Error in event_processor callback: TypeError/)
            expect(string_io.string).to match(__FILE__)
          end
        end
      end

      context "when sending events inline causes error" do
        before do
          configuration.background_worker_threads = 0
          Sentry.background_worker = Sentry::BackgroundWorker.new(configuration)

          stub_request(:post, "http://sentry.localdomain/sentry/api/42/envelope/")
            .to_raise(Timeout::Error)
        end

        it "swallows and logs Sentry::ExternalError (caused by transport's networking error)" do
          expect(client.capture_event(event, scope)).to be_nil

          expect(string_io.string).to match(/Event sending failed: Exception from WebMock/)
          expect(string_io.string).to match(/Event capturing failed: Exception from WebMock/)
        end

        it "swallows and logs errors caused by the user (like in before_send)" do
          configuration.before_send = ->(_, _) { raise TypeError }

          expect(client.capture_event(event, scope)).to be_nil

          expect(string_io.string).to match(/Error in before_send callback: TypeError/)
          expect(client.transport).to have_recorded_lost_event(:before_send, "error")
          expect(client.transport).not_to have_recorded_lost_event(:network_error, "error")
        end

        it "captures client report for error event" do
          client.capture_event(event, scope)
          expect(client.transport).to have_recorded_lost_event(:network_error, 'error')
        end

        it "captures client report for transaction event with span counts" do
          client.capture_event(transaction_event, scope)
          expect(client.transport).to have_recorded_lost_event(:network_error, 'transaction')
          expect(client.transport).to have_recorded_lost_event(:network_error, 'span', num: 6)
        end
      end

      context "when sending events in background causes error", retry: 3 do
        before do
          Sentry.background_worker = Sentry::BackgroundWorker.new(configuration)

          stub_request(:post, "http://sentry.localdomain/sentry/api/42/envelope/")
            .to_raise(Timeout::Error)
        end

        it "swallows and logs Sentry::ExternalError (caused by transport's networking error)" do
          expect(client.capture_event(event, scope)).to be_a(Sentry::ErrorEvent)
          sleep(0.2)

          expect(string_io.string).to match(/Event sending failed: Exception from WebMock/)
        end

        it "swallows and logs errors caused by the user (like in before_send)" do
          configuration.before_send = ->(_, _) { raise TypeError }

          expect(client.capture_event(event, scope)).to be_a(Sentry::ErrorEvent)
          sleep(0.2)

          expect(string_io.string).to match(/Error in before_send callback: TypeError/)
          expect(client.transport).to have_recorded_lost_event(:before_send, "error")
          expect(client.transport).not_to have_recorded_lost_event(:network_error, "error")
        end

        it "captures client report for error event" do
          client.capture_event(event, scope)
          sleep(0.2)
          expect(client.transport).to have_recorded_lost_event(:network_error, 'error')
        end

        it "captures client report for transaction event with span counts" do
          client.capture_event(transaction_event, scope)
          sleep(0.2)
          expect(client.transport).to have_recorded_lost_event(:network_error, 'transaction')
          expect(client.transport).to have_recorded_lost_event(:network_error, 'span', num: 6)
        end
      end
    end

    describe "#send_event" do
      context "error happens when sending the event" do
        it "raises the error" do
          stub_request(:post, "http://sentry.localdomain/sentry/api/42/envelope/")
            .to_raise(Timeout::Error)

          expect do
            client.send_event(event)
          end.to raise_error(Sentry::ExternalError)

          expect(string_io.string).to match(/Event sending failed: Exception from WebMock/)
        end
      end

      context "error happens in the before_send callback" do
        before do
          configuration.before_send = lambda do |event, _hint|
            raise TypeError
          end
        end

        it "swallows and logs the error" do
          expect(client.send_event(event)).to be_nil

          expect(string_io.string).to match(/Error in before_send callback: TypeError/)
          expect(client.transport).to have_recorded_lost_event(:before_send, "error")
          expect(client.transport).not_to have_recorded_lost_event(:network_error, "error")
        end

        context "with config.debug = true" do
          before do
            configuration.debug = true
          end

          it "logs the error with backtrace" do
            expect(client.send_event(event)).to be_nil

            expect(string_io.string).to match(/Error in before_send callback: TypeError/)
            expect(string_io.string).to match(__FILE__)
          end
        end
      end

      context "before_send returns nil" do
        before do
          configuration.before_send = lambda do |_event, _hint|
            nil
          end
        end

        it "records lost error event" do
          client.send_event(event)
          expect(client.transport).to have_recorded_lost_event(:before_send, 'error')
        end
      end

      context "before_send_transaction returns nil" do
        before do
          configuration.before_send_transaction = lambda do |_event, _hint|
            nil
          end
        end

        it "records lost transaction with span counts client reports" do
          client.send_event(transaction_event)
          expect(client.transport).to have_recorded_lost_event(:before_send, 'transaction')
          expect(client.transport).to have_recorded_lost_event(:before_send, 'span', num: 6)
        end
      end

      context "before_send_transaction modifies spans" do
        before do
          configuration.before_send_transaction = lambda do |event, _hint|
            2.times { event.spans.pop }
            event
          end
        end

        it "records lost span delta client reports" do
          stub_request(:post, "http://sentry.localdomain/sentry/api/42/envelope/")
            .to_raise(Timeout::Error)

          expect { client.send_event(transaction_event) }.to raise_error(Sentry::ExternalError)
          expect(client.transport).to have_recorded_lost_event(:before_send, 'span', num: 2)
        end
      end
    end
  end
end
