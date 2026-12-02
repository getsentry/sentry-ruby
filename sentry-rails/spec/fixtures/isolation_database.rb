# frozen_string_literal: true

parent_connection = nil
RSpec.configure do |config|
  config.before(:suite) do
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      parent_connection = connection.raw_connection
    end
  end
end

RSpec.describe "isolation database", isolate: true do
  it "opens its own connection to the test database" do
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      expect(connection.raw_connection).not_to equal(parent_connection)
      expect(connection.select_value("SELECT 1")).to eq(1)
    end
  end
end
