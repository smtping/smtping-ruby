# SMTPing Email Verifier for Ruby

Official Ruby SDK for the [SMTPing](https://smtping.com) email verification API.

- Ruby 2.7 or later, no runtime dependencies
- Automatic retries that never create the same list, or charge the same check, twice
- Bulk jobs up to 100,000 addresses, with polling built in

## Install

```bash
gem install smtping-email-verifier
```

or in your Gemfile:

```ruby
gem "smtping-email-verifier"
```

Create an API key in the [SMTPing dashboard](https://app.smtping.com). Pass it to the client or set `SMTPING_API_KEY`.

## Verify one address

```ruby
require "smtping"

smtping = Smtping::Client.new # reads SMTPING_API_KEY, or Smtping::Client.new("sk_live_...")

r = smtping.verify("jane@example.com")
puts r["status"], r["band"] # valid, safe
```

Every result carries a `band` for simple routing:

| band | statuses | action |
| --- | --- | --- |
| `safe` | valid, alias | send |
| `avoid` | invalid, spamtrap, disposable, blacklisted, complainer, spambot, inbox_full | remove |
| `judgement` | catchall, risky, risky_legacy, unknown, role and others | your call |

The band comes from the API. If a response has none, it is derived from the status.

Three statuses that are easy to mix up:

- `catchall`: The domain accepts every address and this one could not be confirmed. Send carefully, in small batches.
- `risky`: We checked this address, but nothing proves that the mailbox exists or not. Send only to people who opened or clicked recently, in small batches. Charged like every verdict. Only unknown is free.
- `unknown`: We could not check this address this time, for example because its DNS did not answer. Unknown is free: check it again later.

New statuses can be added later. One your version does not know is passed through as is, with the band of the API.

In the `summary` of a bulk job, `risky` is the total of every address that is not valid, invalid or unknown. The `risky` status alone is counted in `riskyBreakdown.riskyVerdict`, and is already part of that total: do not add the two.

### Catch-all domains

A catch-all domain accepts every address, so most checkers stop there. SMTPing still gives many of these addresses a clear answer, valid or invalid: we call them catch-all resolved. The ones that stay `catchall` could not be confirmed.

```ruby
r = smtping.verify("jane@example.com")
puts r["catchAllDomain"], r["catchAllResolved"] if r["catchAllDomain"] # yes, true
```

- `catchAllDomain`: `yes`, `no` or `unknown`. The domain's mail server accepts every address.
- `catchAllResolved`: true when the domain is catch-all and the address still got a clear verdict, valid or invalid. Otherwise false.
- `summary.catchAllResolvedValid` and `summary.catchAllResolvedInvalid`: how many addresses of a bulk job are catch-all resolved. They are already part of the valid and invalid counts: do not add them to a total.

All of them are missing or `nil` for old results, and the two counts also while a list runs. That means "not known", not "no" and not 0.

## Verify a list

Small lists with parallel single calls:

```ruby
rows = smtping.verify_many(["a@example.com", "b@example.com"], concurrency: 5)
```

Large lists as one bulk job:

```ruby
job = smtping.bulk.create(emails)
rows = smtping.bulk.wait(job["jobId"]) { |s| puts s["processedEmails"] }

# or in one call
rows = smtping.bulk.run(emails)
sendable = rows.select { |x| x["band"] == "safe" }
```

Check a job later with `bulk.get(job_id)` and `bulk.results(job_id)`.

## Bulk progress / list jobs

Find a running list without its job id, then see how far along it is:

```ruby
page = smtping.list_bulk_jobs(status: "running") # or smtping.bulk.list(status: "running", page: 1, page_size: 20)
page["items"].each do |job|
  puts job["jobId"], job["source"], job["fileName"].inspect
  puts "#{job['processedEmails']} of #{job['totalEmails']} done, #{job['remainingEmails']} left"
end

s = smtping.bulk.get(page["items"].first["jobId"])
puts s["progress"], s["summary"]["valid"] # counts so far while the job runs
```

`status` is `running`, `preparing`, `succeeded` or `failed`; leave it out to list every job. `queued` is still accepted as an old name for `preparing`, but it is deprecated. Jobs come newest first, from every source (dashboard, API, integrations). The page holds `page`, `pageSize`, `totalCount`, `totalPages` and `items`. A job's `status` is `Preparing` (waiting to start), `Paused`, `Processing`, `Succeeded` or `Failed`. `queuePosition` is set only while the job is Preparing (1 = next to start). For a failed job, `errorMessage` is a plain sentence you can show to your customer. Items have no `summary`: call `bulk.get` for it.

## Cancel a bulk job

```ruby
r = smtping.cancel_bulk_job(job_id) # or smtping.bulk.cancel(job_id)
puts r["status"], r["cancelled"], r["message"]
```

What is spent stays spent. A job that never started closes at once with no charge. A running job delivers the addresses already checked (charged) and returns the rest as unknown (free). Calling it again gives the same answer. A job that has already finished raises `Smtping::Error` with `status` 409 (`"code":"already_finished"` in `body`). A team member without the admin role raises `Smtping::AuthenticationError` (a `Smtping::Error`) with `status` 403 (`"code":"team_role_forbidden"` in `body`). `bulk.get` and each item of `list_bulk_jobs` carry `cancelled` (false for a job that finished in full).

## Threat list checks

```ruby
trap = smtping.check("spamtrap", "jane@example.com")
puts trap["matched"], trap["source"]
# also: "disposable", "spambot", "complainer"

# up to 1,000 addresses in one call
batch = smtping.check_batch("disposable", emails)
```

## Offline check

Threat lists and earlier verdicts only, no SMTP call:

```ruby
r = smtping.verify_offline("jane@example.com")
puts r["status"], r["reasons"].inspect, r["source"] # reject, ["spamtrap"], lists
```

`status` is `reject`, a verdict from an earlier full verification, or `unknown`. Credits: 1 for a reject or a history verdict, 0 for unknown (1 available credit is needed).

## Catch-all check

Pass a domain, or an email address (only its domain is checked):

```ruby
r = smtping.check_catchall("example.com") # or check_catchall("jane@example.com")
puts r["result"], r["matched"], r["source"] # catchall, true, smtp-probe
```

`result` is `catchall`, `not_catchall` or `unknown`. Credits: 1 for a new answer, 0 when cached or unknown.

## Credits

```ruby
puts smtping.credits["remaining"]
```

## Errors

```ruby
begin
  smtping.verify("jane@example.com")
rescue Smtping::InsufficientCreditsError
  # top up
rescue Smtping::Error => e
  puts e.status, e.message
end
```

Classes: `Smtping::Error` (base, with `status` and `body`), `AuthenticationError`, `InsufficientCreditsError`, `RateLimitError`, `ValidationError`, `JobFailedError`, `TimeoutError`.

## Options

| option | default | |
| --- | --- | --- |
| api key (first argument) | `SMTPING_API_KEY` | required |
| `base_url:` | `https://api.smtping.com/api/v1` | |
| `timeout:` | `60` | seconds, per request |
| `max_retries:` | `3` | 429 and 503; for reads also network errors and every 5xx |

## Links

- [API documentation](https://smtping.com/docs)
- [Pricing](https://smtping.com/pricing)
- Support: support@smtping.com

MIT License
