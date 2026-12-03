# The image exports RAILS_ENV=development. The test command still has to
# boot the test environment, where the database is SQLite.
if ARGV.first == "test" || ARGV.first.to_s.start_with?("test:")
  ENV["RAILS_ENV"] = "test"
end

ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../Gemfile", __dir__)

require "bundler/setup" # Set up gems listed in the Gemfile.
require "bootsnap/setup" # Speed up boot time by caching expensive operations.
