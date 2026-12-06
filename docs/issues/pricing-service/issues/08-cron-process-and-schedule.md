# 08: Cron process and schedule

**What to build:** A cron process runs the same image as the Service, under the jobs command, at one replica. The Service keeps serving under the web server command and does not run the schedule. Postgres holds the jobs backend (Solid Queue) together with Combinations and Calculations. Every refresh interval (default 4 minutes, from configuration) the cron process invokes the sweep job. The job completes safely when no Combination is due. Which Combinations get sent is the next ticket.

One process prepares the database, so the web process and the cron process do not both migrate. Tests invoke the job in-process against the test database. The suite does not start the web server or the jobs process.

This ticket waits on the shared breaker so the cron starts after the pricing path is complete. The process itself needs the booted configuration and Postgres.

Log each scheduled run with `Rails.logger` as a message plus fields, including the refresh interval. This ticket does not call the Engine and does not build a pricing `Failure`. The sweep in the next ticket is what branches on `Result`.

**Blocked by:** 07

**Status:** ready-for-agent

- [ ] One cron process runs the jobs command from the same image as the Service. The web process runs the server command and does not run the schedule.
- [ ] The sweep job is invoked every refresh interval from configuration. With the default, that is every 4 minutes.
- [ ] An in-process invocation of the job completes when no Combination is due.
- [ ] The suite calls the job in-process and does not start the web server or the jobs process.
- [ ] Preparing the database is done by one process, so bringing both processes up does not race migrations.
