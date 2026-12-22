# frozen_string_literal: true

RSpec.describe Sentry::Baggage do
  let(:malformed_baggage) { "," }
  let(:third_party_baggage) { "other-vendor-value-1=foo;bar;baz, other-vendor-value-2=foo;bar;" }

  let(:mixed_baggage) do
    "other-vendor-value-1=foo;bar;baz, "\
    "sentry-trace_id=771a43a4192642f0b136d5159a501700, "\
    "sentry-public_key=49d0f7386ad645858ae85020e393bef3, "\
    "sentry-sample_rate=0.01337, "\
    "sentry-user_id=Am%C3%A9lie, "\
    "sentry-foo=bar, "\
    "other-vendor-value-2=foo;bar;"
  end

  describe "#dynamic_sampling_context" do
    context "when malformed baggage" do
      it "is empty" do
        baggage = described_class.from_incoming_header(malformed_baggage)
        expect(baggage.dynamic_sampling_context).to eq({})
      end
    end

    context "when only third party baggage" do
      it "is empty" do
        baggage = described_class.from_incoming_header(third_party_baggage)
        expect(baggage.dynamic_sampling_context).to eq({})
      end
    end

    context "when mixed baggage" do
      it "populates DSC" do
        baggage = described_class.from_incoming_header(mixed_baggage)

        expect(baggage.dynamic_sampling_context).to eq({
          "sample_rate" => "0.01337",
          "public_key" => "49d0f7386ad645858ae85020e393bef3",
          "trace_id" => "771a43a4192642f0b136d5159a501700",
          "user_id" => "Amélie",
          "foo" => "bar"
        })
      end
    end
  end

  describe ".from_incoming_header" do
    it "keeps values that contain an unescaped '='" do
      baggage = described_class.from_incoming_header("sentry-release=app=1.0")

      expect(baggage.items).to eq("release" => "app=1.0")
    end

    it "drops W3C list-member properties from values" do
      baggage = described_class.from_incoming_header("sentry-trace_id=771a43a4192642f0b136d5159a501700;prop=1")

      expect(baggage.items).to eq("trace_id" => "771a43a4192642f0b136d5159a501700")
    end

    it "ignores whitespace around the '='" do
      baggage = described_class.from_incoming_header("sentry-environment = production")

      expect(baggage.items).to eq("environment" => "production")
    end
  end

  describe "#serialize" do
    it "percent-encodes spaces as %20 so other SDKs decode them as spaces" do
      baggage = described_class.new({ "transaction" => "Process Order", "release" => "my app@1.0+build" })

      expect(baggage.serialize).to eq("sentry-transaction=Process%20Order,sentry-release=my%20app%401.0%2Bbuild")
    end

    it "round-trips values with spaces" do
      baggage = described_class.new({ "transaction" => "Process Order" }, mutable: false)

      expect(described_class.from_incoming_header(baggage.serialize).items).to eq(baggage.items)
    end

    context "default args (without third party)" do
      context "when malformed baggage" do
        it "is empty string" do
          baggage = described_class.from_incoming_header(malformed_baggage)
          expect(baggage.serialize).to eq("")
        end
      end

      context "when only third party baggage" do
        it "is empty" do
          baggage = described_class.from_incoming_header(third_party_baggage)
          expect(baggage.serialize).to eq("")
        end
      end

      context "when mixed baggage" do
        it "populates DSC" do
          baggage = described_class.from_incoming_header(mixed_baggage)

          expect(baggage.serialize).to eq(
            "sentry-trace_id=771a43a4192642f0b136d5159a501700,"\
            "sentry-public_key=49d0f7386ad645858ae85020e393bef3,"\
            "sentry-sample_rate=0.01337,"\
            "sentry-user_id=Am%C3%A9lie,"\
            "sentry-foo=bar"
          )
        end
      end
    end
  end

  describe "#mutable" do
    context "when only third party baggage" do
      it "is mutable" do
        baggage = described_class.from_incoming_header(third_party_baggage)
        expect(baggage.mutable).to eq(true)
      end
    end

    context "when has sentry baggage" do
      it "is immutable" do
        baggage = described_class.from_incoming_header(mixed_baggage)
        expect(baggage.mutable).to eq(false)
      end
    end
  end

  describe "#freeze!" do
    it "makes it immutable" do
      baggage = described_class.from_incoming_header(third_party_baggage)
      expect(baggage.mutable).to eq(true)
      baggage.freeze!
      expect(baggage.mutable).to eq(false)
    end
  end
end
