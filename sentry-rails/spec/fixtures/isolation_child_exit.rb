# frozen_string_literal: true

RSpec.describe "isolation child exit", isolate: true do
  it "finishes the example before the child fails" do
    def $stdout.flush
      exit!(7)
    end
  end
end
