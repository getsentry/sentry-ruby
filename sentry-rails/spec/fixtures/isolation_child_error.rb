# frozen_string_literal: true

parent_pid = Process.pid
at_exit { warn "inherited exit hook ran in isolation child" if Process.pid != parent_pid }

RSpec.describe "isolation child error", isolate: true do
  it "finishes the example before output flushing raises" do
    def $stdout.flush
      raise IOError, "could not flush child output"
    end
  end
end
