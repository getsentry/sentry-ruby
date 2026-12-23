# frozen_string_literal: true

require "spec_helper"

RSpec.describe Sentry::Rails::Tracing, type: :request, isolate: true do
  let(:transport) do
    Sentry.get_current_client.transport
  end

  let(:event) do
    transport.events.last.to_json_compatible
  end

  context "with traces_sample_rate set" do
    before do
      expect(described_class).to receive(:subscribe_tracing_events).and_call_original

      make_basic_app do |config, app|
        config.traces_sample_rate = 1.0
        app.routes.append do
          post "/malformed", to: "posts#webhook"
        end
      end
    end

    it "does not replace a response when request parameters cannot be parsed" do
      skip "Rails parses request parameters before controller callbacks" if Rails::VERSION::MAJOR < 6

      response = Rack::MockRequest.new(Rails.application).post(
        "/malformed",
        input: "not json",
        "CONTENT_TYPE" => "application/json"
      )

      expect(response.status).to eq(200)
    end

    it "records transaction with exception" do
      get "/posts"

      expect(response).to have_http_status(:internal_server_error)
      expect(transport.events.count).to eq(2)

      event = transport.events.first.to_h
      transaction = transport.events.last.to_h

      expect(event.dig(:contexts, :trace, :trace_id).length).to eq(32)
      expect(event.dig(:contexts, :trace, :trace_id)).to eq(transaction.dig(:contexts, :trace, :trace_id))

      expect(transaction[:type]).to eq("transaction")
      expect(transaction.dig(:contexts, :trace, :op)).to eq("http.server")
      expect(transaction.dig(:contexts, :trace, :origin)).to eq("auto.http.rails")
      parent_span_id = transaction.dig(:contexts, :trace, :span_id)
      expect(transaction[:spans].count).to eq(2)

      first_span = transaction[:spans][0]
      expect(first_span[:op]).to eq("view.process_action.action_controller")
      expect(first_span[:origin]).to eq("auto.view.rails")
      expect(first_span[:description]).to eq("PostsController#index")
      expect(first_span[:parent_span_id]).to eq(parent_span_id)
      expect(first_span[:status]).to eq("internal_error")
      expect(first_span[:data].keys).to match_array(["http.response.status_code", :format, :method, :path, :params])

      second_span = transaction[:spans][1]
      expect(second_span[:op]).to eq("db.sql.active_record")
      expect(second_span[:origin]).to eq("auto.db.rails")
      expect(second_span[:description]).to eq("SELECT \"posts\".* FROM \"posts\"")
      expect(second_span[:parent_span_id]).to eq(first_span[:span_id])

      expect(second_span[:timestamp] - second_span[:start_timestamp]).to be > 0
      expect(second_span[:start_timestamp]).to be >= transaction[:start_timestamp]
      expect(second_span[:timestamp]).to be <= transaction[:timestamp]
    end

    it "records transaction alone" do
      p = Post.create!

      get "/posts/#{p.id}"

      expect(response).to have_http_status(:ok)
      expect(transport.events.count).to eq(1)

      transaction = transport.events.last.to_h

      expect(transaction[:type]).to eq("transaction")
      expect(transaction.dig(:contexts, :trace, :op)).to eq("http.server")
      expect(transaction.dig(:contexts, :trace, :origin)).to eq("auto.http.rails")
      parent_span_id = transaction.dig(:contexts, :trace, :span_id)
      expect(transaction[:spans].count).to eq(3)

      first_span = transaction[:spans][0]
      expect(first_span[:data].keys).to match_array(["http.response.status_code", :format, :method, :path, :params])
      expect(first_span[:op]).to eq("view.process_action.action_controller")
      expect(first_span[:origin]).to eq("auto.view.rails")
      expect(first_span[:description]).to eq("PostsController#show")
      expect(first_span[:parent_span_id]).to eq(parent_span_id)
      expect(first_span[:status]).to eq("ok")

      second_span = transaction[:spans][1]
      expect(second_span[:op]).to eq("db.sql.active_record")
      expect(second_span[:origin]).to eq("auto.db.rails")
      expect(second_span[:description].squeeze("\s")).to eq(
        'SELECT "posts".* FROM "posts" WHERE "posts"."id" = ? LIMIT ?'
      )
      expect(second_span[:parent_span_id]).to eq(first_span[:span_id])

      expect(second_span[:timestamp] - second_span[:start_timestamp]).to be > 0
      expect(second_span[:start_timestamp]).to be >= transaction[:start_timestamp]
      expect(second_span[:timestamp]).to be <= transaction[:timestamp]

      third_span = transaction[:spans][2]
      expect(third_span[:op]).to eq("template.render_template.action_view")
      expect(third_span[:origin]).to eq("auto.template.rails")
      expect(third_span[:description].squeeze("\s")).to eq("text template")
      expect(third_span[:parent_span_id]).to eq(first_span[:span_id])
    end

    it "doesn't mess with custom instrumentations" do
      get "/with_custom_instrumentation"
      expect(response).to have_http_status(:ok)

      expect(transport.events.count).to eq(1)
    end

    context "with X-Request-Start header" do
      it "attaches queue time to the Rails transaction" do
        p = Post.create!
        timestamp = Time.now.to_f - 0.05  # 50ms ago

        get "/posts/#{p.id}", headers: { "X-Request-Start" => "t=#{timestamp}" }

        expect(response).to have_http_status(:ok)
        transaction = transport.events.last
        queue_time = transaction.contexts.dig(:trace, :data, "http.server.request.time_in_queue")
        expect(queue_time).not_to be_nil
        expect(queue_time).to be >= 0
      end

      it "does not attach queue time when capture_queue_time is disabled" do
        p = Post.create!
        timestamp = Time.now.to_f - 0.05

        Sentry.configuration.capture_queue_time = false
        get "/posts/#{p.id}", headers: { "X-Request-Start" => "t=#{timestamp}" }

        transaction = transport.events.last
        queue_time = transaction.contexts.dig(:trace, :data, "http.server.request.time_in_queue")
        expect(queue_time).to be_nil
      end
    end
  end

  context "with report_rescued_exceptions and public error pages" do
    before do
      make_basic_app do |config, app|
        config.traces_sample_rate = 1.0
        config.rails.report_rescued_exceptions = true
        config.excluded_exceptions -= ['ActionController::RoutingError']
        app.config.consider_all_requests_local = false
      end
    end

    it "records correct status code for 404 errors served by public error pages" do
      get "/nonexistent_route"

      expect(response).to have_http_status(:not_found)
      expect(transport.events.count).to be >= 1

      event = transport.events.first.to_h
      expect(event.dig(:contexts, :trace, :data, "http.response.status_code")).to eq(404)
    end
  end

  context "with public error pages for controller exceptions" do
    before do
      make_basic_app do |config, app|
        config.traces_sample_rate = 1.0
        app.config.consider_all_requests_local = false
        config.trace_ignore_status_codes = [(301..303), (305..399)]

        # In Rails < 6.0, ActiveRecord::RecordNotFound is not automatically mapped to :not_found
        # https://github.com/rails/rails/blob/main/guides/source/configuring.md?configaction_dispatchrescue_responses
        # We need to add it to the rescue_responses hash
        if Rails.gem_version < Gem::Version.new("6.0.0")
          ActionDispatch::ExceptionWrapper.rescue_responses['ActiveRecord::RecordNotFound'] = :not_found
        end
      end
    end

    it "records correct status when Rails rescues exception to non-500 status" do
      get "/posts/999999"

      expect(response).to have_http_status(:not_found)
      expect(transport.events.count).to eq(1)

      transaction = transport.events.last.to_h

      expect(transaction[:type]).to eq("transaction")
      expect(transaction.dig(:contexts, :trace, :status)).to eq("not_found")
      expect(transaction.dig(:contexts, :trace, :data, "http.response.status_code")).to eq(404)

      first_span = transaction[:spans][0]
      expect(first_span[:op]).to eq("view.process_action.action_controller")
      expect(first_span[:description]).to eq("PostsController#show")
      expect(first_span[:status]).to eq("internal_error")
      expect(first_span[:data]["http.response.status_code"]).to eq(500)
    end
  end

  describe "filtering pii data" do
    context "with send_default_pii = false" do
      before do
        make_basic_app do |config|
          config.traces_sample_rate = 1.0
          config.send_default_pii = false
        end
      end

      it "does not record any params" do
        get "/posts?foo=bar&password=42&secret=baz"
        transaction = transport.events.last.to_h

        params = transaction[:spans][0][:data][:params]
        expect(params).to be_empty

        path = transaction[:spans][0][:data][:path]
        expect(path).to eq("/posts")
      end
    end

    context "with send_default_pii = true" do
      before do
        make_basic_app do |config|
          config.traces_sample_rate = 1.0
          config.send_default_pii = true
        end
      end

      it "records all params except sensitive params" do
        get "/posts?foo=bar&password=42&secret=baz"
        transaction = transport.events.last.to_h

        params = transaction[:spans][0][:data][:params]
        expect(params["foo"]).to eq("bar")
        expect(params["password"]).to eq("[Filtered]")
        expect(params["secret"]).to eq("[Filtered]")

        path = transaction[:spans][0][:data][:path]
        expect(path).to eq("/posts?foo=bar&password=[Filtered]&secret=[Filtered]")
      end
    end
  end

  context "data collection" do
    context "with url query params enabled" do
      before do
        make_basic_app do |config|
          config.traces_sample_rate = 1.0
          config.data_collection.url_query_params.mode = :deny_list
        end
      end

      it "records query params except sensitive params" do
        get "/posts?foo=bar&password=42&secret=baz"
        transaction = transport.events.last.to_h

        params = transaction[:spans][0][:data][:params]
        expect(params["foo"]).to eq("bar")
        expect(params["password"]).to eq("[Filtered]")
        expect(params["secret"]).to eq("[Filtered]")

        path = transaction[:spans][0][:data][:path]
        expect(path).to eq("/posts?foo=bar&password=[Filtered]&secret=[Filtered]")
      end
    end

    context "with url query params disabled" do
      before do
        make_basic_app do |config|
          config.traces_sample_rate = 1.0
          config.data_collection.url_query_params.mode = :off
        end
      end

      it "does not record query params" do
        get "/posts?foo=bar&password=42&secret=baz"
        transaction = transport.events.last.to_h

        params = transaction[:spans][0][:data][:params]
        expect(params).to be_empty

        path = transaction[:spans][0][:data][:path]
        expect(path).to eq("/posts")
      end
    end
  end

  context "with instrumenter :otel" do
    before do
      make_basic_app do |config|
        config.traces_sample_rate = 1.0
        config.instrumenter = :otel
      end
    end

    it "doesn't do any tracing" do
      p = Post.create!
      get "/posts/#{p.id}"

      expect(response).to have_http_status(:ok)
      expect(transport.events.count).to eq(0)
    end
  end

  context "with sprockets-rails" do
    let(:string_io) { StringIO.new }
    let(:logger) do
      ::Logger.new(string_io)
    end

    context "with default setup" do
      before do
        require "sprockets/railtie"

        make_basic_app do |config, app|
          app.config.public_file_server.enabled = true
          config.traces_sample_rate = 1.0
          config.sdk_logger = logger
        end
      end

      it "doesn't record requests for asset files" do
        get "/assets/application-ad022df6f1289ec07a560bb6c9a227ecf7bdd5a5cace5e9a8cdbd50b454931fb.css"

        expect(response).to have_http_status(:not_found)
        expect(transport.events).to be_empty
        expect(string_io.string).not_to match(/\[Tracing\] Starting <rails\.request>/)
      end
    end

    context "with custom assets_regexp config" do
      before do
        require "sprockets/railtie"

        make_basic_app do |config, app|
          app.config.public_file_server.enabled = true
          config.traces_sample_rate = 1.0
          config.sdk_logger = logger
          config.rails.assets_regexp = %r{/foo/}
          # Allow 404 status codes to be traced (default ignores 401-404)
          config.trace_ignore_status_codes = [(301..303), (305..399)]
        end
      end

      it "accepts customized asset path patterns" do
        get "/foo/application-ad022df6f1289ec07a560bb6c9a227ecf7bdd5a5cace5e9a8cdbd50b454931fb.css"

        expect(response).to have_http_status(:not_found)
        expect(transport.events).to be_empty
        expect(string_io.string).not_to match(/\[Tracing\] Starting <rails\.request>/)

        get "/assets/application-ad022df6f1289ec07a560bb6c9a227ecf7bdd5a5cace5e9a8cdbd50b454931fb.css"

        expect(response).to have_http_status(:not_found)
        expect(transport.events.count).to eq(1)
      end
    end
  end

  context "with config.public_file_server.enabled = true" do
    let(:string_io) { StringIO.new }
    let(:logger) do
      ::Logger.new(string_io)
    end

    before do
      make_basic_app do |config, app|
        app.config.public_file_server.enabled = true
        config.traces_sample_rate = 1.0
        config.sdk_logger = logger
      end
    end

    it "doesn't record requests for static files" do
      get "/static.html"

      expect(response).to have_http_status(:ok)
      expect(transport.events).to be_empty
      expect(string_io.string).not_to match(/\[Tracing\] Starting <rails\.request>/)
    end

    it "doesn't get messed up by previous exception" do
      get "/exception"

      expect(transport.events.count).to eq(2)

      p = Post.create!
      get "/posts/#{p.id}"

      expect(transport.events.count).to eq(3)

      transaction = transport.events.last.to_h

      expect(transaction[:type]).to eq("transaction")
      expect(transaction[:transaction]).to eq("PostsController#show")
      first_span = transaction[:spans][0]
      expect(first_span[:description]).to eq("PostsController#show")
    end

    context "with sentry-trace and baggage headers" do
      let(:external_transaction) do
        Sentry::Transaction.new(
          op: "pageload",
          status: "ok",
          sampled: true,
          name: "a/path",
        )
      end

      let(:baggage) do
        "other-vendor-value-1=foo;bar;baz, "\
          "sentry-trace_id=771a43a4192642f0b136d5159a501700, "\
          "sentry-public_key=49d0f7386ad645858ae85020e393bef3, "\
          "sentry-sample_rate=0.01337, "\
          "sentry-user_id=Am%C3%A9lie,  "\
          "other-vendor-value-2=foo;bar;"
      end

      it "inherits trace info from the transaction" do
        p = Post.create!

        headers = { "sentry-trace" => external_transaction.to_sentry_trace, baggage: baggage }
        get "/posts/#{p.id}", headers: headers

        transaction = transport.events.last
        expect(transaction.type).to eq("transaction")
        expect(transaction.timestamp).not_to be_nil
        expect(transaction.contexts.dig(:trace, :status)).to eq("ok")
        expect(transaction.contexts.dig(:trace, :op)).to eq("http.server")
        expect(transaction.contexts.dig(:trace, :origin)).to eq("auto.http.rails")
        expect(transaction.spans.count).to eq(3)

        # should inherit information from the external_transaction
        expect(transaction.contexts.dig(:trace, :trace_id)).to eq(external_transaction.trace_id)
        expect(transaction.contexts.dig(:trace, :parent_span_id)).to eq(external_transaction.span_id)
        expect(transaction.contexts.dig(:trace, :span_id)).not_to eq(external_transaction.span_id)

        # should have baggage converted to DSC
        expect(transaction.dynamic_sampling_context).to eq({
          "sample_rate" => "0.01337",
          "public_key" => "49d0f7386ad645858ae85020e393bef3",
          "trace_id" => "771a43a4192642f0b136d5159a501700",
          "user_id" => "Amélie"
        })
      end
    end
  end

  context "without traces_sample_rate set" do
    before do
      expect(described_class).not_to receive(:subscribe_tracing_events)

      make_basic_app
    end

    it "doesn't record any transaction" do
      get "/posts"

      expect(transport.events.count).to eq(1)
    end
  end

  context "without traces_sample_rate set, but with Spotlight" do
    it "sends the transaction with its spans to Spotlight only" do
      make_basic_app { |config| config.spotlight = true }
      sent = []
      allow(Sentry.get_current_client.spotlight_transport).to receive(:send_event) { |event| sent << event }

      get "/posts"

      transaction = sent.grep(Sentry::TransactionEvent).first
      expect(transaction.spans.map { |span| span[:op] }).to include("db.sql.active_record")
      expect(transport.events.map(&:type)).to eq(["event"])
    end
  end

  context "with traces_sampler set" do
    before do
      expect(described_class).to receive(:subscribe_tracing_events).and_call_original

      make_basic_app do |config|
        config.traces_sampler = lambda do |sampling_context|
          request_env = sampling_context[:env]
          case request_env&.dig('HTTP_USER_AGENT')
          when /node-fetch/
            0.0
          else
            1.0
          end
        end
      end
    end

    context "with sampling condition matches" do
      it "records all transactions" do
        get "/posts"

        expect(transport.events.count).to eq(2)
      end
    end

    context "with sampling condition doesn't matched" do
      it "doesn't records any transactions" do
        get "/posts", headers: { "user-agent" => "node-fetch/1.0" }

        expect(transport.events.count).to eq(1)
      end
    end
  end
end
