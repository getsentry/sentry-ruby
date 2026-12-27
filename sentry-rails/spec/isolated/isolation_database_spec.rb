# frozen_string_literal: true

require "open3"

RSpec.describe "isolated SQLite specs" do
  it "starts the child without an inherited database connection" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    fixture = File.expand_path("../fixtures/isolation_database.rb", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-S", "rspec", fixture)

    expect(status.exitstatus).to eq(0), stdout + stderr
    expect(stdout).to include("1 example, 0 failures")
  end
end
