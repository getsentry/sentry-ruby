# frozen_string_literal: true

require "open3"

RSpec.describe "isolated group fail-fast" do
  it "counts earlier failures toward the limit within an isolated group" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    fixture = File.expand_path("../fixtures/isolation_fail_fast.rb", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-S", "rspec", "--order", "defined", "--fail-fast=2", fixture)

    expect(status.exitstatus).to eq(1), stdout + stderr
    expect(stdout).to include("2 examples, 2 failures")
  end
end
