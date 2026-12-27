# frozen_string_literal: true

RSpec.describe "earlier group" do
  it "uses one failure from the budget" do
    raise "failure from the earlier group"
  end
end

RSpec.describe "isolated group", isolate: :group do
  it "uses the remaining failure from the budget" do
    raise "failure from the isolated group"
  end

  it "would exceed the failure budget" do
    raise "example ran after the failure limit"
  end
end
