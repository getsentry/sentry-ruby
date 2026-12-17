# frozen_string_literal: true

require 'contexts/with_request_mock'

RSpec.describe Sentry::Net::HTTP do
  include_context "with request mock"

  let(:string_io) { StringIO.new }
  let(:logger) do
    ::Logger.new(string_io)
  end

  context "with tracing enabled" do
    before do
      perform_basic_setup do |config|
        config.traces_sample_rate = 1.0
        config.transport.transport_class = Sentry::HTTPTransport
        config.sdk_logger = logger
        # the dsn needs to have a real host so we can make a real connection before sending a failed request
        config.dsn = 'http://foobarbaz@o447951.ingest.sentry.io/5434472'
      end
    end

    context "with IPv6 addresses" do
      it "correctly parses the short-hand IPv6 addresses" do
        stub_normal_response

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        _ = Net::HTTP.get("::1", "/path", 8080)

        expect(transaction.span_recorder.spans.count).to eq(2)

        request_span = transaction.span_recorder.spans.last
        expect(request_span.data).to eq(
          { "url" => "http://[::1]/path", "http.request.method" => "GET", "http.response.status_code" => 200 }
        )
      end
    end

    describe "data collection" do
      describe "query parameters" do
        it "does not collect them when the mode is off" do
          Sentry.configuration.data_collection.url_query_params.mode = :off
          stub_normal_response

          transaction = Sentry.start_transaction
          Sentry.get_current_scope.set_span(transaction)
          Net::HTTP.get_response(URI("http://example.com/path?token=secret&page=5"))

          expect(transaction.span_recorder.spans.last.data).not_to have_key("http.query")
          expect(transaction.span_recorder.spans.last.data["url"]).to eq("http://example.com/path")
        end

        it "filters sensitive values in deny-list mode" do
          Sentry.configuration.data_collection.url_query_params.mode = :deny_list
          stub_normal_response
          transaction = Sentry.start_transaction
          Sentry.get_current_scope.set_span(transaction)

          Net::HTTP.get_response(URI("http://example.com/path?token=secret&page=5"))

          expect(transaction.span_recorder.spans.last.data["http.query"]).to eq(
            "token=[Filtered]&page=5"
          )
          expect(transaction.span_recorder.spans.last.data["url"]).to eq(
            "http://example.com/path?token=[Filtered]&page=5"
          )
        end

        it "collects only allowed values in allow-list mode" do
          Sentry.configuration.data_collection.url_query_params.mode = :allow_list
          Sentry.configuration.data_collection.url_query_params.terms = ["page"]
          stub_normal_response
          transaction = Sentry.start_transaction
          Sentry.get_current_scope.set_span(transaction)

          Net::HTTP.get_response(URI("http://example.com/path?another=value&page=5"))

          expect(transaction.span_recorder.spans.last.data["http.query"]).to eq(
            "another=[Filtered]&page=5"
          )
          expect(transaction.span_recorder.spans.last.data["url"]).to eq(
            "http://example.com/path?another=[Filtered]&page=5"
          )
        end
      end

      describe "request bodies" do
        before do
          Sentry.configuration.breadcrumbs_logger = [:http_logger]
        end

        def perform_post_request
          stub_normal_response
          http = Net::HTTP.new("example.com")
          request = Net::HTTP::Post.new("/path")
          request.body = "secret body"
          http.request(request)
        end

        it "collects them when all body types are enabled" do
          Sentry.configuration.data_collection.http_bodies = nil
          perform_post_request

          expect(Sentry.get_current_scope.breadcrumbs.peek.data[:body]).to eq("secret body")
        end

        it "collects them when outgoing requests are enabled" do
          Sentry.configuration.data_collection.http_bodies = [:outgoing_request]
          perform_post_request

          expect(Sentry.get_current_scope.breadcrumbs.peek.data[:body]).to eq("secret body")
        end

        it "does not collect them when body types are disabled" do
          Sentry.configuration.data_collection.http_bodies = []
          perform_post_request

          expect(Sentry.get_current_scope.breadcrumbs.peek.data).not_to have_key(:body)
        end
      end
    end

    context "with config.send_default_pii = true" do
      before do
        Sentry.configuration.send_default_pii = true
      end

      it "records the request's span with query string in data" do
        stub_normal_response

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        response = Net::HTTP.get_response(URI("http://example.com/path?foo=bar"))

        expect(response.code).to eq("200")
        expect(transaction.span_recorder.spans.count).to eq(2)

        request_span = transaction.span_recorder.spans.last
        expect(request_span.op).to eq("http.client")
        expect(request_span.origin).to eq("auto.http.net_http")
        expect(request_span.start_timestamp).not_to be_nil
        expect(request_span.timestamp).not_to be_nil
        expect(request_span.start_timestamp).not_to eq(request_span.timestamp)
        expect(request_span.description).to eq("GET http://example.com/path")
        expect(request_span.data).to eq({
          "http.response.status_code" => 200,
          "url" => "http://example.com/path?foo=bar",
          "http.request.method" => "GET",
          "http.query" => "foo=bar"
        })
      end
    end

    context "with config.send_default_pii = false" do
      before do
        Sentry.configuration.send_default_pii = false
      end

      it "records the request's span without query string" do
        stub_normal_response

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        response = Net::HTTP.get_response(URI("http://example.com/path?foo=bar"))

        expect(response.code).to eq("200")
        expect(transaction.span_recorder.spans.count).to eq(2)

        request_span = transaction.span_recorder.spans.last
        expect(request_span.op).to eq("http.client")
        expect(request_span.origin).to eq("auto.http.net_http")
        expect(request_span.start_timestamp).not_to be_nil
        expect(request_span.timestamp).not_to be_nil
        expect(request_span.start_timestamp).not_to eq(request_span.timestamp)
        expect(request_span.description).to eq("GET http://example.com/path")
        expect(request_span.data).to eq({
          "http.response.status_code" => 200,
          "url" => "http://example.com/path",
          "http.request.method" => "GET"
        })
      end
    end

    it "supports non-ascii characters in the path" do
      stub_normal_response

      uri = URI('http://example.com')
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new('/path?q=øgreyfoss&å=vær')

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
    end

    it "supports square brackets in the path" do
      stub_normal_response

      uri = URI('http://example.com')
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new('/companies/[id]/show?ids[]=1')

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
      request_span = transaction.span_recorder.spans.last
      expect(request_span.data["url"]).to eq("http://example.com/companies/%5Bid%5D/show")
    end

    it "adds sentry-trace header to the request header" do
      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      stub_normal_response do |request, _|
        request_span = transaction.span_recorder.spans.last
        expect(request["sentry-trace"]).to eq(request_span.to_sentry_trace)
      end

      response = http.request(request)

      expect(response.code).to eq("200")
    end

    it "adds baggage header to the request header as head SDK when no incoming trace" do
      stub_normal_response

      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
      request_span = transaction.span_recorder.spans.last
      expect(request["baggage"]).to eq(request_span.to_baggage)
      expect(request["baggage"]).to eq(
        "sentry-trace_id=#{transaction.trace_id},"\
        "sentry-sample_rate=1.0,"\
        "sentry-sample_rand=#{Sentry::Utils::SampleRand.format(transaction.sample_rand)},"\
        "sentry-sampled=true,"\
        "sentry-environment=development,"\
        "sentry-public_key=foobarbaz,"\
        "sentry-org_id=447951"
      )
    end

    it "adds baggage header to the request header when continuing incoming trace" do
      stub_normal_response

      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)

      sentry_trace = "d298e6b033f84659928a2267c3879aaa-2a35b8e9a1b974f4-1"
      baggage = "other-vendor-value-1=foo;bar;baz, "\
        "sentry-trace_id=d298e6b033f84659928a2267c3879aaa, "\
        "sentry-public_key=49d0f7386ad645858ae85020e393bef3, "\
        "sentry-sample_rate=0.01337, "\
        "sentry-user_id=Am%C3%A9lie,  "\
        "other-vendor-value-2=foo;bar;"

      transaction = Sentry.continue_trace({ "sentry-trace" => sentry_trace, "baggage" => baggage })
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
      request_span = transaction.span_recorder.spans.last
      expect(request["baggage"]).to eq(request_span.to_baggage)
      expect(request["baggage"]).to eq(
        "sentry-trace_id=d298e6b033f84659928a2267c3879aaa,"\
        "sentry-public_key=49d0f7386ad645858ae85020e393bef3,"\
        "sentry-sample_rate=0.01337,"\
        "sentry-user_id=Am%C3%A9lie"
      )
    end

    it "merges baggage header with pre-existing baggage on the request" do
      stub_normal_response

      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)
      request["baggage"] = "routingKey=myvalue,tenantId=123"

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
      request_span = transaction.span_recorder.spans.last
      sentry_baggage = request_span.to_baggage

      expect(request["baggage"]).to include(sentry_baggage)
      expect(request["baggage"]).to include("routingKey=myvalue,tenantId=123")
      expect(request["baggage"]).to eq("#{sentry_baggage},routingKey=myvalue,tenantId=123")
    end

    it "sets baggage header normally when no pre-existing baggage on the request" do
      stub_normal_response

      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      response = http.request(request)

      expect(response.code).to eq("200")
      request_span = transaction.span_recorder.spans.last
      expect(request["baggage"]).to eq(request_span.to_baggage)
    end

    context "when respecting W3C baggage limits" do
      it "respects member count limit when merging with pre-existing baggage" do
        stub_normal_response

        uri = URI("http://example.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        # Create a large pre-existing baggage with 60 items
        large_baggage = (0...60).map { |i| "key#{i}=value#{i}" }.join(",")
        request["baggage"] = large_baggage

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        response = http.request(request)

        expect(response.code).to eq("200")

        # Check that the total member count doesn't exceed 64
        baggage_items = request["baggage"].split(",")
        expect(baggage_items.size).to be <= 64

        # Sentry items should still be present
        expect(request["baggage"]).to include("sentry-trace_id")
      end

      it "respects byte limit when merging with pre-existing baggage" do
        stub_normal_response

        uri = URI("http://example.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        # Create a large pre-existing baggage that would exceed 8192 bytes with sentry items
        large_baggage = (0...30).map { |i| "key#{i}=#{'x' * 250}" }.join(",")
        request["baggage"] = large_baggage

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        response = http.request(request)

        expect(response.code).to eq("200")

        # Check that the total byte size doesn't exceed 8192
        expect(request["baggage"].bytesize).to be <= 8192

        # Sentry items should still be present
        expect(request["baggage"]).to include("sentry-trace_id")
      end
    end

    context "with config.propagate_traces = false" do
      before do
        Sentry.configuration.propagate_traces = false
      end

      it "doesn't add the sentry-trace header to outgoing requests" do
        stub_normal_response

        uri = URI("http://example.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        response = http.request(request)

        expect(response.code).to eq("200")
        expect(request.key?("sentry-trace")).to eq(false)
      end

      it "doesn't add the baggage header to outgoing requests" do
        stub_normal_response

        uri = URI("http://example.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        sentry_trace = "d298e6b033f84659928a2267c3879aaa-2a35b8e9a1b974f4-1"
        baggage = "other-vendor-value-1=foo;bar;baz, "\
          "sentry-trace_id=d298e6b033f84659928a2267c3879aaa, "\
          "sentry-public_key=49d0f7386ad645858ae85020e393bef3, "\
          "sentry-sample_rate=0.01337, "\
          "sentry-user_id=Am%C3%A9lie,  "\
          "other-vendor-value-2=foo;bar;"

        transaction = Sentry.continue_trace({ "sentry-trace" => sentry_trace, "baggage" => baggage })
        Sentry.get_current_scope.set_span(transaction)

        response = http.request(request)

        expect(response.code).to eq("200")
        expect(request.key?("baggage")).to eq(false)
      end
    end

    context "with custom trace_propagation_targets" do
      before do
        Sentry.configuration.trace_propagation_targets = ["example.com", /foobar.org\/api\/v2/]
      end

      it "doesn't add sentry headers to outgoing requests to different target" do
        stub_normal_response

        uri = URI("http://google.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        http.request(request)

        expect(request.key?("sentry-trace")).to eq(false)
        expect(request.key?("baggage")).to eq(false)
      end

      it "doesn't add sentry headers to outgoing requests to different target path" do
        stub_normal_response

        uri = URI("http://foobar.org/api/v1/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        http.request(request)

        expect(request.key?("sentry-trace")).to eq(false)
        expect(request.key?("baggage")).to eq(false)
      end

      it "adds sentry headers to outgoing requests matching string" do
        stub_normal_response

        uri = URI("http://example.com/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        http.request(request)

        expect(request.key?("sentry-trace")).to eq(true)
        expect(request.key?("baggage")).to eq(true)
      end

      it "adds sentry headers to outgoing requests matching regexp" do
        stub_normal_response

        uri = URI("http://foobar.org/api/v2/path")
        http = Net::HTTP.new(uri.host, uri.port)
        request = Net::HTTP::Get.new(uri.request_uri)

        transaction = Sentry.start_transaction
        Sentry.get_current_scope.set_span(transaction)

        http.request(request)

        expect(request.key?("sentry-trace")).to eq(true)
        expect(request.key?("baggage")).to eq(true)
      end
    end

    it "doesn't record span for the SDK's request" do
      stub_sentry_response

      transaction = Sentry.start_transaction
      Sentry.get_current_scope.set_span(transaction)

      Sentry.capture_message("foo")

      # make sure the request was actually made
      expect(string_io.string).to match(/bad sentry DSN public key/)
      expect(transaction.span_recorder.spans.count).to eq(1)
    end

    context "when there're multiple requests" do
      let(:transaction) { Sentry.start_transaction }

      before do
        Sentry.get_current_scope.set_span(transaction)
      end

      def verify_spans(transaction)
        expect(transaction.span_recorder.spans.count).to eq(3)
        expect(transaction.span_recorder.spans[0]).to eq(transaction)

        request_span = transaction.span_recorder.spans[1]
        expect(request_span.op).to eq("http.client")
        expect(request_span.origin).to eq("auto.http.net_http")
        expect(request_span.start_timestamp).not_to be_nil
        expect(request_span.timestamp).not_to be_nil
        expect(request_span.start_timestamp).not_to eq(request_span.timestamp)
        expect(request_span.description).to eq("GET http://example.com/path")
        expect(request_span.data).to eq({
          "http.response.status_code" => 200,
          "url" => "http://example.com/path",
          "http.request.method" => "GET"
        })

        request_span = transaction.span_recorder.spans[2]
        expect(request_span.op).to eq("http.client")
        expect(request_span.origin).to eq("auto.http.net_http")
        expect(request_span.start_timestamp).not_to be_nil
        expect(request_span.timestamp).not_to be_nil
        expect(request_span.start_timestamp).not_to eq(request_span.timestamp)
        expect(request_span.description).to eq("GET http://example.com/path")
        expect(request_span.data).to eq({
          "http.response.status_code" => 404,
          "url" => "http://example.com/path",
          "http.request.method" => "GET"
        })
      end

      it "doesn't mess different requests' data together" do
        stub_normal_response(code: "200")
        response = Net::HTTP.get_response(URI("http://example.com/path?foo=bar"))
        expect(response.code).to eq("200")

        stub_normal_response(code: "404")
        response = Net::HTTP.get_response(URI("http://example.com/path?foo=bar"))
        expect(response.code).to eq("404")

        verify_spans(transaction)
      end

      it "doesn't mess different requests' data together when making multiple requests with Net::HTTP.start" do
        allow_any_instance_of(Net::HTTP).to receive(:connect)

        Net::HTTP.start("example.com") do |http|
          stub_response(http, code: "200")
          request = Net::HTTP::Get.new("/path?foo=bar")
          response = http.request(request)
          expect(response.code).to eq("200")

          stub_response(http, code: "404")
          request = Net::HTTP::Get.new("/path?foo=bar")
          response = http.request(request)
          expect(response.code).to eq("404")
        end

        verify_spans(transaction)
      end

      context "with nested span" do
        let(:span) { transaction.start_child(op: "child span") }

        before do
          Sentry.get_current_scope.set_span(span)
        end

        it "attaches http spans to the span instead of top-level transaction" do
          stub_normal_response(code: "200")
          response = Net::HTTP.get_response(URI("http://example.com/path?foo=bar"))
          expect(response.code).to eq("200")

          expect(transaction.span_recorder.spans.count).to eq(3)
          expect(span.parent_span_id).to eq(transaction.span_id)
          http_span = transaction.span_recorder.spans.last
          expect(http_span.parent_span_id).to eq(span.span_id)
        end
      end
    end
  end

  context "without tracing enabled nor http_logger" do
    before do
      perform_basic_setup
    end

    it "adds sentry-trace and baggage headers for tracing without performance" do
      stub_normal_response

      uri = URI("http://example.com/path")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Get.new(uri.request_uri)
      response = http.request(request)

      expect(request["sentry-trace"]).to eq(Sentry.get_traceparent)
      expect(request["baggage"]).to eq(Sentry.get_baggage)
      expect(response.code).to eq("200")
    end

    it "doesn't create transaction or breadcrumbs" do
      stub_normal_response

      response = Net::HTTP.get_response(URI("http://example.com/path"))
      expect(response.code).to eq("200")

      expect(Sentry.get_current_scope.get_transaction).to eq(nil)
      expect(Sentry.get_current_scope.breadcrumbs.peek).to eq(nil)
    end
  end

  context "without SDK" do
    it "doesn't affect the HTTP lib anything" do
      stub_normal_response

      response = Net::HTTP.get_response(URI("http://example.com/path"))
      expect(response.code).to eq("200")
    end
  end
end
