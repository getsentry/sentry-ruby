# frozen_string_literal: true

require "spec_helper"
require "sentry/sidekiq/cron/helpers"

RSpec.describe Sentry::Sidekiq::Cron::Helpers do
  describe ".monitor_config" do
    {
      "30 8 * * *" => ["30 8 * * *", nil],
      "30 8 * * * America/New_York" => ["30 8 * * *", "America/New_York"],
      "30 8 * * * -0500" => ["30 8 * * *", "-0500"],
      "30 8 * * mon-fri UTC" => ["30 8 * * mon-fri", "UTC"],
      "0 30 8 * * *" => ["30 8 * * *", nil],
      "15 */5 * * * 1-5" => ["*/5 * * * 1-5", nil],
      "0 30 8 * * MON,FRI" => ["30 8 * * MON,FRI", nil],
      "0 30 8 * * * Europe/Vienna" => ["30 8 * * *", "Europe/Vienna"],
      "0 30 8 * * mon-fri UTC" => ["30 8 * * mon-fri", "UTC"]
    }.each do |cron, (crontab, timezone)|
      it "parses #{cron.inspect}" do
        config = described_class.monitor_config(cron)

        expect(config.schedule.value).to eq(crontab)
        expect(config.timezone).to eq(timezone)
      end
    end

    ["*/10 * * * * *", "0,30 * * * * *", "* * * * * * Europe/Vienna"].each do |cron|
      it "returns nil for the sub-minute schedule #{cron.inspect}" do
        expect(described_class.monitor_config(cron)).to be_nil
      end
    end
  end
end
