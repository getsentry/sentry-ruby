# frozen_string_literal: true

RSpec.shared_examples "an ActiveJob backend that emits a producer span on enqueue" do
  context "with traces_sample_rate = 1.0" do
    let(:configure_sentry) { proc { |config| config.traces_sample_rate = 1.0 } }

    it "adds a queue.publish child span to the active parent transaction" do
      within_parent_transaction do
        successful_job.set(queue: "events").perform_later
      end

      parent = transactions.find { |t| t.contexts.dig(:trace, :op) == "test" }
      expect(parent).not_to be_nil

      publish_span = parent.spans.find { |s| s[:op] == "queue.publish" }
      expect(publish_span).not_to be_nil
      expect(publish_span[:description]).to eq(successful_job.name)
      expect(publish_span[:origin]).to eq(job_span_origin)
      expect(publish_span[:data]["messaging.system"]).to be_a(String).and(satisfy { |v| !v.empty? })
      expect(publish_span[:data]["messaging.system"]).to eq(successful_job.queue_adapter_name)
      expect(publish_span[:data]["messaging.message.id"]).to be_a(String).and(satisfy { |v| !v.empty? })
      expect(publish_span[:data]["messaging.destination.name"]).to eq("events")
      expect(publish_span[:data]["messaging.message.retry.count"]).to eq(0)
      expect(publish_span[:timestamp]).not_to be_nil
    end

    it "records the same messaging.system on the producer span and the consumer transaction" do
      within_parent_transaction do
        successful_job.perform_later
      end
      drain

      parent = transactions.find { |t| t.contexts.dig(:trace, :op) == "test" }
      publish_span = parent.spans.find { |s| s[:op] == "queue.publish" }
      consumer = transactions.find { |t| t.contexts.dig(:trace, :op) == "queue.process" }

      producer_system = publish_span[:data]["messaging.system"]
      consumer_system = consumer.contexts.dig(:trace, :data, "messaging.system")

      expect(producer_system).not_to be_empty
      expect(consumer_system).to eq(producer_system)
    end

    it "does not raise or capture an orphan span when no parent transaction is active" do
      expect { successful_job.perform_later }.not_to raise_error

      orphan_publish = transactions.flat_map(&:spans).find { |s| s[:op] == "queue.publish" }
      expect(orphan_publish).to be_nil
    end
  end

  context "with traces_sample_rate = 0" do
    let(:configure_sentry) { proc { |config| config.traces_sample_rate = 0 } }

    it "does not capture a queue.publish span" do
      within_parent_transaction do
        successful_job.perform_later
      end

      publish_spans = transactions.flat_map(&:spans).select { |s| s[:op] == "queue.publish" }
      expect(publish_spans).to be_empty
    end
  end

  context "when tracing is disabled" do
    let(:routed_job) do
      job_fixture do
        attr_accessor :routed_queue

        queue_as { routed_queue || "unrouted" }

        before_enqueue { |job| job.routed_queue = "routed" }

        def perform; end
      end
    end

    it "resolves a queue_as block after the job's own enqueue callbacks" do
      routed_job.perform_later

      expect(last_enqueued_payload["queue_name"]).to eq("routed")
    end
  end

  context "when producer-span instrumentation raises" do
    let(:diagnostic_output) { StringIO.new }
    let(:configure_sentry) do
      proc do |config|
        config.traces_sample_rate = 1.0
        config.sdk_logger = Logger.new(diagnostic_output)
      end
    end

    it "still enqueues the job and logs the error instead of breaking perform_later" do
      allow(Sentry).to receive(:with_child_span).and_call_original
      allow(Sentry).to receive(:with_child_span)
        .with(hash_including(op: "queue.publish"))
        .and_raise(StandardError, "boom from instrumentation")
      within_parent_transaction do
        expect { successful_job.perform_later }.not_to raise_error
      end

      expect(last_enqueued_payload).not_to be_nil
      expect(diagnostic_output.string).to include("producer span")
    end

    it "does not swallow a failure raised by the real enqueue" do
      allow(successful_job.queue_adapter).to receive(:enqueue).and_raise(StandardError, "boom from enqueue")

      within_parent_transaction do
        expect { successful_job.perform_later }.to raise_error(StandardError, /boom from enqueue/)
      end
    end
  end
end
