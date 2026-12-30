# frozen_string_literal: true

RSpec.describe Sentry::Event do
  let(:configuration) do
    Sentry::Configuration.new.tap do |config|
      config.dsn = Sentry::TestHelper::DUMMY_DSN
    end
  end

  describe "#initialize" do
    it "initializes a Event when all required keys are provided" do
      expect(described_class.new(configuration: configuration)).to be_a(described_class)
    end

    it "initializes a Event with correct default values" do
      configuration.server_name = "foo.local"
      configuration.environment = "test"
      configuration.release = "721e41770371db95eee98ca2707686226b993eda"

      event = described_class.new(configuration: configuration)

      expect(event.timestamp).to be_a(String)
      expect(event.user).to eq({})
      expect(event.extra).to eq({})
      expect(event.contexts).to eq({})
      expect(event.tags).to eq({})
      expect(event.fingerprint).to eq([])
      expect(event.platform).to eq(:ruby)
      expect(event.server_name).to eq("foo.local")
      expect(event.environment).to eq("test")
      expect(event.release).to eq("721e41770371db95eee98ca2707686226b993eda")
      expect(event.sdk).to eq("name" => "sentry.ruby", "version" => Sentry::VERSION)
      expect(event.dynamic_sampling_context).to eq(nil)
    end
  end

  describe "#inspect" do
    let(:client) do
      Sentry::Client.new(configuration)
    end

    subject do
      e = begin
            1/0
          rescue => e
            e
          end

      client.event_from_exception(e)
    end

    it "still contains relevant info" do
      expect(subject.inspect).to match(/@event_id="#{subject.event_id}"/)
    end

    it "ignores @configuration" do
      expect(subject.inspect).not_to match(/@configuration/)
    end

    it "ignores @modules" do
      expect(subject.inspect).not_to match(/@modules/)
    end

    it "ignores @backtrace" do
      expect(subject.inspect).not_to match(/@backtrace/)
    end
  end

  context 'rack context specified', when: :rack_available? do
    require 'stringio'

    before do
      perform_basic_setup

      Sentry.get_current_scope.set_rack_env(
        'REQUEST_METHOD' => 'POST',
        'QUERY_STRING' => 'biz=baz',
        'HTTP_HOST' => 'localhost',
        'SERVER_NAME' => 'localhost',
        'SERVER_PORT' => '80',
        'HTTP_X_FORWARDED_FOR' => '1.1.1.1, 2.2.2.2',
        'HTTP_X_REQUEST_ID' => 'abcd-1234-abcd-1234',
        'REMOTE_ADDR' => '192.168.1.1',
        'PATH_INFO' => '/lol',
        'rack.url_scheme' => 'http',
        'rack.input' => StringIO.new('foo=bar')
      )
    end

    let(:event) do
      Sentry::Event.new(configuration: Sentry.configuration)
    end

    let(:scope) { Sentry.get_current_scope }

    context "without config.send_default_pii = true" do
      it "filters out pii data" do
        scope.apply_to_event(event)

        expect(event.to_h[:request]).to eq(
          env: { 'REMOTE_ADDR' => '[Filtered]', 'SERVER_NAME' => 'localhost', 'SERVER_PORT' => '80' },
          headers: { 'Host' => 'localhost', 'X-Forwarded-For' => '[Filtered]', 'X-Request-Id' => 'abcd-1234-abcd-1234' },
          method: 'POST',
          url: 'http://localhost/lol',
          cookies: {}
        )
        expect(event.to_h[:tags][:request_id]).to eq("abcd-1234-abcd-1234")
        expect(event.to_h[:user][:ip_address]).to eq(nil)
      end

      it "filters ip address headers from headers and env" do
        scope.apply_to_event(event)

        expect(event.request.env).to include("REMOTE_ADDR" => "[Filtered]")
        expect(event.request.headers).to include("X-Forwarded-For" => "[Filtered]")
      end
    end

    context "with config.send_default_pii = true" do
      before do
        Sentry.configuration.send_default_pii = true
      end

      it "adds correct data" do
        Sentry.get_current_scope.apply_to_event(event)

        expect(event.to_h[:request]).to eq(
          data: { 'foo' => 'bar' },
          env: { 'SERVER_NAME' => 'localhost', 'SERVER_PORT' => '80', "REMOTE_ADDR" => "192.168.1.1" },
          headers: { 'Host' => 'localhost', "X-Forwarded-For" => "1.1.1.1, 2.2.2.2", "X-Request-Id" => "abcd-1234-abcd-1234" },
          method: 'POST',
          query_string: { 'biz' => 'baz' },
          url: 'http://localhost/lol',
          cookies: {}
        )

        expect(event.to_h[:tags][:request_id]).to eq("abcd-1234-abcd-1234")
        expect(event.to_h[:user][:ip_address]).to eq("2.2.2.2")
      end

      it "doesn't overwrite already set ip address" do
        Sentry.set_user({ ip_address: "3.3.3.3" })
        Sentry.get_current_scope.apply_to_event(event)
        expect(event.to_h[:user][:ip_address]).to eq("3.3.3.3")
      end

      context "with config.real_ip callback" do
        before do
          Sentry.configuration.real_ip = ->(env) { "203.0.113.9" }
        end

        it "uses the address supplied by the callback" do
          Sentry.get_current_scope.apply_to_event(event)

          expect(event.to_h[:user][:ip_address]).to eq("203.0.113.9")
        end
      end

      context "with config.trusted_proxies = [\"2.2.2.2\"]" do
        before do
          Sentry.configuration.trusted_proxies = ["2.2.2.2"]
        end

        it "calculates the correct ip address" do
          Sentry.get_current_scope.apply_to_event(event)

          expect(event.to_h[:request]).to eq(
            data: { "foo"=>"bar" },
            env: { 'SERVER_NAME' => 'localhost', 'SERVER_PORT' => '80', "REMOTE_ADDR" => "192.168.1.1" },
            headers: { 'Host' => 'localhost', "X-Forwarded-For" => "1.1.1.1, 2.2.2.2", "X-Request-Id" => "abcd-1234-abcd-1234" },
            method: 'POST',
            query_string: { 'biz' => 'baz' },
            url: 'http://localhost/lol',
            cookies: {}
          )

          expect(event.to_h[:tags][:request_id]).to eq("abcd-1234-abcd-1234")
          expect(event.to_h[:user][:ip_address]).to eq("1.1.1.1")
        end
      end
    end

    context "data collection" do
      it "does not auto-populate user information when user_info is disabled" do
        Sentry.configuration.data_collection.user_info = false
        Sentry.get_current_scope.apply_to_event(event)

        expect(event.to_h[:user][:ip_address]).to be_nil
      end

      it "auto-populates user information when user_info is enabled" do
        Sentry.configuration.data_collection.user_info = true
        Sentry.get_current_scope.apply_to_event(event)

        expect(event.to_h[:user][:ip_address]).to eq("2.2.2.2")
      end

      it "preserves explicitly set user data set on the scope even when user_info is disabled" do
        Sentry.configuration.data_collection.user_info = false
        Sentry.set_user(id: "user-1", username: "alice")
        Sentry.get_current_scope.apply_to_event(event)

        expect(event.to_h[:user]).to include(id: "user-1", username: "alice")
      end
    end
  end

  describe '#to_json_compatible' do
    subject do
      Sentry::Event.new(configuration: configuration).tap do |event|
        event.extra = {
          'my_custom_variable' => 'value',
          'date' => Time.utc(0),
          'anonymous_module' => Class.new
        }
      end
    end

    it "should coerce non-JSON-compatible types" do
      json = subject.to_json_compatible

      expect(json["extra"]['my_custom_variable']).to eq('value')
      expect(json["extra"]['date']).to be_a(String)
      expect(json["extra"]['anonymous_module']).not_to be_a(Class)
    end
  end
end
