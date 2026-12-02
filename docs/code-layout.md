# Code layout

How this Rails 7.1 API-only app is arranged today, and the shape it grows into. File paths are constant names. `app/` is autoloaded and reloaded in development. `config.autoload_lib` also autoloads `lib/`, which is why `lib/rate_api_client.rb` is `RateApiClient` with no `require`.

Behavior, storage, budgets, and refresh policy are specified in [pricing-service-design-doc.md](pricing-service-design-doc.md). That document wins where this one disagrees. The cron is not the only caller of the Engine. Prices are rows in Postgres. Gem notes that this layout still assumes are in [library-findings.md](library-findings.md), under the same rule.

## What is here now

```
.
├── app/
│   ├── channels/application_cable/      # Action Cable boilerplate, no callers
│   ├── controllers/
│   │   ├── application_controller.rb    # empty ActionController::API subclass
│   │   └── api/v1/pricing_controller.rb # validation allowlists + JSON render
│   ├── jobs/application_job.rb          # Active Job boilerplate, no jobs
│   ├── models/application_record.rb     # Active Record boilerplate, no tables
│   └── services/
│       ├── base_service.rb              # result + mutable errors list
│       └── api/v1/pricing_service.rb    # one upstream call per request
├── bin/                                 # rails, rake, bundle, setup, docker-entrypoint
├── config/
│   ├── application.rb                   # api_only, load_defaults 7.1, autoload_lib
│   ├── routes.rb                        # GET /api/v1/pricing
│   ├── database.yml                     # SQLite for development, test, production
│   ├── puma.rb                          # 5 threads
│   ├── cable.yml
│   ├── environments/                    # dev and test use :null_store
│   ├── initializers/                    # CORS stub, filter params, inflections
│   └── locales/en.yml
├── db/seeds.rb                          # no db/migrate, no schema.rb
├── lib/rate_api_client.rb               # HTTParty client, class-level ENV.fetch
├── public/robots.txt
├── test/
│   ├── test_helper.rb                   # fixtures :all, no test/fixtures directory
│   └── controllers/pricing_controller_test.rb
├── Dockerfile                           # ruby:3.2.6-alpine, db:prepare then server
├── docker-compose.yml                   # this app + tripladev/rate-api
└── Gemfile
```

There is no `app/views`. `config.api_only = true` skips views, helpers, and the asset pipeline. There is no `spec/` directory. Tests are Minitest, which is what `rails new` generated. There is no mailer directory and no `db/migrate`.

`app/services/api/v1/pricing_service.rb` defines `Api::V1::PricingService`. That mirrors the URL version. The version belongs on the controller. Pricing behavior is domain code, so a later `Api::V2` controller should call the same service.

`lib/` is the usual home for generic code that is not this product's domain. The rate client is domain code. `app/clients/` is where it lives so it reloads with the rest of `app/`.

## Where a request goes today

```
config/routes.rb
  GET /api/v1/pricing
    → Api::V1::PricingController#index
        before_action :validate_params     # period, hotel, room allowlists
        → Api::V1::PricingService#run
            → RateApiClient.get_rate       # POST { attributes: [ one triple ] }
        → { "rate": ... } or { "error": ... } with 400
```

The controller owns the allowlists (`VALID_PERIODS`, `VALID_HOTELS`, `VALID_ROOMS`) and the HTTP status. The service owns the upstream call and a `valid?` / `errors` flag inherited from `BaseService`. Nothing between them stores a rate or its age.