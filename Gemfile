source "https://rubygems.org"

ruby "3.2.6"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 7.1.5", ">= 7.1.5.2"

# Postgres for the running Service. SQLite stays the test database.
gem "pg", "~> 1.5"
gem "sqlite3", ">= 1.4"

gem "redis", ">= 6.1.1"

# One Redis configuration for the Engine request budgets. The miss and cron
# caps are two Pause actions, not two configurations.
gem "pause", "0.5.1"

# One shared light for every workload that calls the Engine. 5.x records
# cool-off against Time.now, so the application clock moves it.
gem "stoplight", "5.8.3"

# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"

# Jobs backend in Postgres with Combinations and Calculations. The cron
# process runs bin/jobs; the web process does not.
gem "solid_queue", "~> 1.1"

# Replaces Rails.logger. 5.x needs Rails 7.2; this app is 7.1.
gem "rails_semantic_logger", "~> 4.20"

# Use Redis adapter to run Action Cable in production
# gem "redis", ">= 4.0.1"

# Use Kredis to get higher-level data types in Redis [https://github.com/rails/kredis]
# gem "kredis"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
# gem "bcrypt", "~> 3.1.7"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# HTTP client for external API call
gem 'httparty'

# Use Rack CORS for handling Cross-Origin Resource Sharing (CORS), making cross-origin Ajax possible
# gem "rack-cors"

group :test do
  # Intercepts the HTTP client before the network. The only test-only dependency.
  gem "webmock"
end

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[ mri windows ]
end

group :development do
  # Speed up commands on slow machines / big apps [https://github.com/rails/spring]
  # gem "spring"

  # Live reloading for development
  gem "listen", "~> 3.3"
end
