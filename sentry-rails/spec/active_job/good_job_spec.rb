# frozen_string_literal: true

require "spec_helper"

return if RAILS_VERSION < 7.1

begin
  require "good_job"
rescue LoadError
  return
end

GOOD_JOB_ADAPTER_FOR_TEST = ::ActiveJob::QueueAdapters::GoodJobAdapter.new(execution_mode: :external)

RSpec.describe "Sentry + ActiveJob on GoodJob", type: :job, isolate: :group do
  include ActiveSupport::Testing::TimeHelpers
  include_context "active_job backend harness", adapter: :good_job
  include_context "good_job database"

  def queue_adapter_for_test
    GOOD_JOB_ADAPTER_FOR_TEST
  end

  def boot_adapter(_adapter)
    Sentry::Rails::Test::GoodJobDatabase.connect
  end

  def reset_adapter(_adapter)
    GoodJob::Execution.delete_all
    GoodJob::Job.delete_all
  end

  def drain(at: nil)
    run = lambda do
      lock_id = SecureRandom.uuid

      loop do
        result = GoodJob::Job.perform_with_advisory_lock(lock_id: lock_id)
        break if result.nil?
        raise result.unhandled_error if result.unhandled_error
      end
    end

    at ? travel_to(at, &run) : run.call
  end

  def last_enqueued_payload
    GoodJob::Job.order(:created_at).last&.serialized_params
  end

  it_behaves_like "a Sentry-instrumented ActiveJob backend"
  it_behaves_like "an ActiveJob backend that supports distributed tracing"

  def perform_failing_job
    failing_job.queue_adapter = GOOD_JOB_ADAPTER_FOR_TEST
    failing_job.perform_later
    yield if block_given?
    expect { drain }.to raise_error(RuntimeError, /boom from failing_job spec/)

    sentry_events.find { |event| event.is_a?(Sentry::ErrorEvent) }
  end

  describe "Good Job labels" do
    let(:configure_sentry) do
      proc do |config|
        config.traces_sample_rate = 1.0
        config.data_collection.queues = true
      end
    end

    let(:labels) { ["billing", "urgent"] }

    let(:failing_job) do
      job_labels = labels
      job_fixture do
        include GoodJob::ActiveJobExtensions::Labels

        self.good_job_labels = job_labels

        def perform
          raise "boom from failing_job spec"
        end
      end
    end

    it "adds labels to the captured error alongside the job context" do
      event = perform_failing_job

      expect(event.contexts[:active_job]).to include(
        job_class: failing_job.name,
        job_id: event.extra[:job_id],
        provider_job_id: event.extra[:provider_job_id],
        queue: "default",
        labels: ["billing", "urgent"]
      )
      expect(event.contexts[:active_job]).not_to have_key(:concurrency_key)
      expect(consumer_transaction.contexts[:active_job].keys).not_to include(:labels, :concurrency_key)
    end

    it "omits Good Job fields from successful consumer transactions" do
      job = job_fixture do
        include GoodJob::ActiveJobExtensions::Labels

        self.queue_adapter = GOOD_JOB_ADAPTER_FOR_TEST
        self.good_job_labels = ["billing"]

        def perform; end
      end

      job.perform_later
      drain

      expect(consumer_transaction.contexts[:active_job].keys).not_to include(:labels, :concurrency_key)
    end

    context "when the job configures a single label" do
      let(:labels) { "billing" }

      it "reports a one-element array" do
        expect(perform_failing_job.contexts[:active_job][:labels]).to eq(["billing"])
      end
    end

    context "when the job configures no labels" do
      let(:labels) { nil }

      it "reports an empty array" do
        expect(perform_failing_job.contexts[:active_job][:labels]).to eq([])
      end
    end
  end

  describe "Good Job concurrency keys" do
    let(:configure_sentry) do
      proc do |config|
        config.traces_sample_rate = 1.0
        config.data_collection.queues = true
      end
    end

    let(:concurrency_key) { "billing:daily" }

    let(:failing_job) do
      key = concurrency_key
      super().tap do |job|
        job.include(GoodJob::ActiveJobExtensions::Concurrency)
        job.good_job_control_concurrency_with(key: key, perform_limit: 1)
      end
    end

    it "reports a legacy key alongside labels only on the captured error" do
      failing_job.good_job_labels = ["billing"]

      event = perform_failing_job

      expect(event.contexts[:active_job]).to include(labels: ["billing"], concurrency_key: "billing:daily")
      expect(event.tags.keys).not_to include(:labels, :concurrency_key)
      expect(event.extra.keys).not_to include(:labels, :concurrency_key)
      expect(consumer_transaction.contexts[:active_job].keys).not_to include(:labels, :concurrency_key)
    end

    it "reports a key for a job without configured labels" do
      context = perform_failing_job.contexts[:active_job]

      expect(context).to include(concurrency_key: "billing:daily", labels: [])
    end

    context "when the key is blank" do
      let(:concurrency_key) { " " }

      it "omits the key from the error context" do
        expect(perform_failing_job.contexts[:active_job]).not_to have_key(:concurrency_key)
      end
    end
  end

  describe "Good Job metadata collection failures" do
    let(:queues) { true }
    let(:sdk_log) { StringIO.new }
    let(:configure_sentry) do
      proc do |config|
        config.data_collection.queues = queues
        config.sdk_logger = Logger.new(sdk_log)
      end
    end

    it "captures the original error and keeps the key when labels raise" do
      event = perform_failing_job do
        failing_job.define_method(:good_job_labels) { raise "private label" }
        failing_job.define_singleton_method(:good_job_concurrency_config) { { key: "billing:daily" } }
        failing_job.define_method(:good_job_concurrency_key) { "billing:daily" }
      end

      expect(event.exception.values.map(&:value)).to contain_exactly(a_string_starting_with("boom from failing_job spec"))
      expect(event.contexts[:active_job]).to include(concurrency_key: "billing:daily")
      expect(event.contexts[:active_job]).not_to have_key(:labels)
      expect(sdk_log.string).to include("collect Good Job labels")
      expect(sdk_log.string).not_to include("private label")
    end

    it "captures the original error and keeps labels when the key raises" do
      event = perform_failing_job do
        failing_job.define_method(:good_job_labels) { ["billing"] }
        failing_job.define_singleton_method(:good_job_concurrency_config) { { key: "billing:daily" } }
        failing_job.define_method(:good_job_concurrency_key) { raise "private key" }
      end

      expect(event.exception.values.map(&:value)).to contain_exactly(a_string_starting_with("boom from failing_job spec"))
      expect(event.contexts[:active_job]).to include(labels: ["billing"])
      expect(event.contexts[:active_job]).not_to have_key(:concurrency_key)
      expect(sdk_log.string).to include("collect Good Job concurrency key")
      expect(sdk_log.string).not_to include("private key")
    end

    it "captures the original error when the metadata diagnostic raises" do
      allow(Sentry.sdk_logger).to receive(:error).with("sentry-rails: failed to collect Good Job labels").and_raise(IOError, "diagnostic sink failed")

      event = perform_failing_job do
        failing_job.define_method(:good_job_labels) { raise "private label" }
      end

      expect(event.exception.values.map(&:value)).to contain_exactly(a_string_starting_with("boom from failing_job spec"))
    end

    context "when queue data collection is disabled" do
      let(:queues) { false }

      it "captures the original error without reading either accessor" do
        reads = []
        event = perform_failing_job do
          failing_job.define_singleton_method(:good_job_concurrency_config) { reads << :concurrency_config }
          [:good_job_labels, :good_job_concurrency_key].each do |accessor|
            failing_job.define_method(accessor) do
              reads << accessor
              raise "unexpected metadata read"
            end
          end
        end

        expect(reads).to be_empty
        expect(event.exception.values.map(&:value)).to contain_exactly(a_string_starting_with("boom from failing_job spec"))
        expect(event.contexts[:active_job].keys).not_to include(:labels, :concurrency_key)
      end
    end
  end

  it "omits the legacy concurrency key for a job with only a concurrency rule" do
    Sentry.configuration.data_collection.queues = true
    job = job_fixture do
      include GoodJob::ActiveJobExtensions::Concurrency

      self.queue_adapter = GOOD_JOB_ADAPTER_FOR_TEST
      self.good_job_labels = ["billing"]
      good_job_concurrency_rule(label: "billing", perform_limit: 1)

      def perform
        raise "billing failed"
      end
    end

    job.perform_later
    expect { drain }.to raise_error(RuntimeError, "billing failed")

    event = sentry_events.find { |entry| entry.is_a?(Sentry::ErrorEvent) }
    expect(event.contexts[:active_job]).to include(labels: ["billing"], job_class: job.name)
    expect(event.contexts[:active_job]).not_to have_key(:concurrency_key)
  end

  context "with tracing enabled" do
    let(:configure_sentry) { proc { |config| config.traces_sample_rate = 1.0 } }

    let(:good_job_job) do
      job_fixture do
        self.queue_adapter = GOOD_JOB_ADAPTER_FOR_TEST

        def perform; end
      end
    end

    it "records GoodJob messaging data on both ends of a job and continues the enqueuing trace" do
      parent_trace_id = nil

      within_parent_transaction do |parent|
        parent_trace_id = parent.trace_id
        good_job_job.set(queue: "mailers").perform_later
      end
      drain

      publish_span = transactions.flat_map(&:spans).find { |s| s[:op] == "queue.publish" }
      consumer_data = consumer_transaction.contexts.dig(:trace, :data)
      job_id = GoodJob::Job.first.active_job_id

      expect(publish_span[:data]).to include(
        "messaging.system" => "good_job",
        "messaging.message.id" => job_id,
        "messaging.destination.name" => "mailers"
      )
      expect(consumer_data).to include(
        "messaging.system" => "good_job",
        "messaging.message.id" => job_id,
        "messaging.destination.name" => "mailers"
      )
      expect(consumer_transaction.contexts.dig(:trace, :trace_id)).to eq(parent_trace_id)
      expect(consumer_transaction.contexts.dig(:trace, :parent_span_id)).to eq(publish_span[:span_id])
    end
  end
end
