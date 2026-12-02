# frozen_string_literal: true

require "open3"

RSpec.describe "isolated spec runner" do
  it "fails the run when the child exits unsuccessfully after reporting a result" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    fixture = File.expand_path("../fixtures/isolation_child_exit.rb", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-S", "rspec", fixture)

    expect(status.exitstatus).to eq(1), stdout + stderr
    expect(stdout).to match(/isolated spec child failed.*exit 7/)
  end

  it "reports a child exception without running inherited exit hooks" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    fixture = File.expand_path("../fixtures/isolation_child_error.rb", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-S", "rspec", fixture)

    expect(status.exitstatus).to eq(1), stdout + stderr
    expect(stderr).to include("could not flush child output")
    expect(stderr).not_to include("inherited exit hook ran in isolation child")
  end
end
