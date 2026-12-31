# frozen_string_literal: true

require "minitest/autorun"
require "smtping-email-verifier"

class SmtpingTest < Minitest::Test
  # A client whose HTTP calls answer from a table, or with one body.
  def client(body)
    c = Smtping::Client.new("sk_test")
    c.define_singleton_method(:request) { |_method, path, *_rest| body.is_a?(Proc) ? body.call(path) : body }
    c
  end

  def band(row)
    client(row).verify("a@example.com")["band"]
  end

  # How many times the API receives a request when it answers like this (an HTTP code, or an error).
  def sent(how)
    calls = 0
    c = Smtping::Client.new("sk_test", max_retries: 1)
    c.define_singleton_method(:sleep) { |_s| nil }
    c.define_singleton_method(:perform) do |*_args|
      calls += 1
      raise how if how.is_a?(Class)

      Net::HTTPResponse::CODE_TO_OBJ[how.to_s].new("1.1", how.to_s, "x").tap { |r| r.define_singleton_method(:body) { '{"error":"x"}' } }
    end
    assert_raises(Smtping::Error) { yield c }
    calls
  end

  def test_nothing_is_sent_twice_after_a_lost_answer
    [Net::ReadTimeout, Errno::ECONNRESET, EOFError, 500, 502, 504].each do |how|
      assert_equal 1, sent(how) { |c| c.bulk.create(["ann@example.com"]) }, how.to_s
      assert_equal 1, sent(how) { |c| c.verify("ann@example.com") }, how.to_s
      assert_equal 2, sent(how) { |c| c.bulk.get("j") }, how.to_s
    end
    [Net::OpenTimeout, Errno::ECONNREFUSED, 429, 503].each do |how|
      assert_equal 2, sent(how) { |c| c.bulk.create(["ann@example.com"]) }, how.to_s
    end
  end

  # The band of the API wins; the status is only the fallback.
  def test_single
    assert_equal "judgement", band({ "status" => "valid", "band" => "judgement" })
    assert_equal "safe", band({ "status" => "valid" })
    assert_equal "safe", band({ "status" => "valid", "band" => "other" })
    assert_equal "avoid", band({ "status" => "no_reply" })
    assert_equal "judgement", band({ "status" => "risky_legacy" })
    assert_equal "judgement", band({ "status" => "risky" })
    assert_equal "judgement", band({ "status" => "a_future_status" })
  end

  def test_retired_status_of_an_old_list
    assert_equal "safe", band({ "status" => "valid_catchall", "band" => "safe" })
    assert_equal "safe", band({ "status" => "valid_catchall" })
    assert_equal "judgement", band({ "status" => "valid_catchall", "band" => "judgement" })
    refute_includes Smtping::SAFE, "valid_catchall"
  end

  def test_catch_all_facts
    facts = { "email" => "a@example.com", "status" => "valid", "band" => "safe", "catchAllDomain" => "yes", "catchAllResolved" => true }
    assert_equal facts, client(facts).verify("a@example.com")
    old = client({ "email" => "a@example.com", "status" => "valid" }).verify("a@example.com")
    refute old.key?("catchAllDomain")
    refute old.key?("catchAllResolved")
  end

  def test_bulk
    rows = [{ "status" => "valid", "band" => "judgement" }, { "status" => "no_reply" }]
    c = client(->(path) { path.end_with?("/result") ? rows : { "jobId" => "j1", "status" => "Succeeded" } })
    assert_equal %w[judgement avoid], c.bulk.run(["a@example.com", "b@example.com"]).map { |r| r["band"] }
  end

  def test_many
    assert_equal %w[judgement judgement], client({ "status" => "valid", "band" => "judgement" }).verify_many(%w[a@example.com b@example.com]).map { |r| r["band"] }
  end

  def test_fallback
    expected = { "valid" => "safe", "alias" => "safe", "invalid" => "avoid", "spamtrap" => "avoid", "catchall" => "judgement", "unknown" => "judgement", nil => "judgement" }
    expected.each { |status, want| assert_equal want, Smtping.band(status) }
  end

  # A client that records each call and answers with one body.
  def recorder(body)
    calls = []
    c = Smtping::Client.new("sk_test")
    c.define_singleton_method(:request) do |method, path, payload = nil|
      calls << [method, path, payload]
      body
    end
    [c, calls]
  end

  def test_verify_offline
    row = { "email" => "jane@example.com", "domain" => "example.com", "status" => "reject",
            "reasons" => %w[spamtrap disposable], "source" => "lists", "verifiedAt" => nil,
            "creditsCharged" => 1, "remainingCredits" => 99 }
    c, calls = recorder(row)
    assert_equal row, c.verify_offline("  jane@example.com ")
    assert_equal [[:post, "/verify/offline", { email: "jane@example.com" }]], calls
    refute c.verify_offline("jane@example.com").key?("band")
  end

  def test_verify_offline_history
    row = { "email" => "a@example.com", "domain" => "example.com", "status" => "valid", "reasons" => [],
            "source" => "history", "verifiedAt" => "2026-11-30T10:00:00Z", "creditsCharged" => 1, "remainingCredits" => 5 }
    assert_equal row, recorder(row)[0].verify_offline("a@example.com")
  end

  def test_check_catchall
    row = { "domain" => "example.com", "check" => "catchall", "result" => "catchall", "matched" => true,
            "source" => "smtp-probe", "checkedAt" => "2026-12-09T08:00:00Z", "creditsCharged" => 1, "remainingCredits" => 9 }
    c, calls = recorder(row)
    assert_equal row, c.check_catchall(" example.com ")
    c.check_catchall("x@example.com")
    assert_equal [[:post, "/checks/catchall", { domain: "example.com" }],
                  [:post, "/checks/catchall", { email: "x@example.com" }]], calls
    refute c.check_catchall("example.com").key?("band")
  end

  def test_new_methods_reject_empty_input
    c, calls = recorder({})
    assert_raises(Smtping::ValidationError) { c.verify_offline("  ") }
    assert_raises(Smtping::ValidationError) { c.verify_offline(nil) }
    assert_raises(Smtping::ValidationError) { c.check_catchall("") }
    assert_raises(Smtping::ValidationError) { c.check_catchall(" ") }
    assert_empty calls
  end

  def test_list_bulk_jobs
    item = { "jobId" => "j1", "status" => "Processing", "progress" => 40, "processedEmails" => 400, "totalEmails" => 1000,
             "remainingEmails" => 600, "queuePosition" => nil, "source" => "mcp", "fileName" => nil,
             "createdAt" => "2026-12-10T09:00:00Z", "startedAt" => "2026-12-10T09:00:05Z", "finishedAt" => nil,
             "errorMessage" => nil }
    page = { "page" => 2, "pageSize" => 50, "totalCount" => 51, "totalPages" => 2, "items" => [item] }
    c, calls = recorder(page)
    assert_equal page, c.list_bulk_jobs(status: "running", page: 2, page_size: 50)
    assert_equal page, c.bulk.list(status: "queued")
    assert_equal page, c.bulk.list(status: "preparing")
    assert_equal [[:get, "/verify/bulk?status=running&page=2&pageSize=50", nil],
                  [:get, "/verify/bulk?status=queued&page=1&pageSize=20", nil],
                  [:get, "/verify/bulk?status=preparing&page=1&pageSize=20", nil]], calls
    got = c.list_bulk_jobs["items"].first
    assert_equal 600, got["remainingEmails"]
    assert_equal "mcp", got["source"]
    assert_equal "2026-12-10T09:00:05Z", got["startedAt"]
  end

  def test_list_bulk_jobs_without_status
    c, calls = recorder({ "page" => 1, "pageSize" => 20, "totalCount" => 0, "totalPages" => 0, "items" => [] })
    c.list_bulk_jobs
    c.list_bulk_jobs(status: " ")
    assert_equal [[:get, "/verify/bulk?page=1&pageSize=20", nil]] * 2, calls
    refute_includes calls.first[1], "status"
  end

  def test_bulk_status_new_fields
    job = { "jobId" => "j1", "status" => "Processing", "progress" => 40, "processedEmails" => 400, "totalEmails" => 1000,
            "remainingEmails" => 600, "queuePosition" => nil, "source" => "dashboard", "fileName" => "leads.csv",
            "summary" => { "valid" => 300, "invalid" => 50, "risky" => 50,
                           "riskyBreakdown" => { "catchall" => 40, "riskyVerdict" => 10 },
                           "catchAllResolvedValid" => 168, "catchAllResolvedInvalid" => 0 }, "startedAt" => "2026-12-10T09:00:05Z" }
    c, calls = recorder(job)
    got = c.bulk.get("j1")
    assert_equal [[:get, "/verify/bulk/j1", nil]], calls
    assert_equal 1000, got["totalEmails"]
    assert_equal 600, got["remainingEmails"]
    assert_nil got["queuePosition"]
    assert_equal "dashboard", got["source"]
    assert_equal "leads.csv", got["fileName"]
    assert_equal "2026-12-10T09:00:05Z", got["startedAt"]
    assert_equal 300, got["summary"]["valid"]
    assert_equal 50, got["summary"]["risky"]
    assert_equal 168, got["summary"]["catchAllResolvedValid"]
    assert_equal 0, got["summary"]["catchAllResolvedInvalid"]
    assert_equal 10, got["summary"]["riskyBreakdown"]["riskyVerdict"]
  end

  def test_cancel_bulk_job
    body = { "jobId" => "j1", "status" => "Processing", "cancelled" => true, "message" => "Stopping." }
    c, calls = recorder(body)
    assert_equal body, c.cancel_bulk_job("j1")
    assert_equal body, c.bulk.cancel("j1")
    assert_equal [[:post, "/verify/bulk/j1/cancel", nil]] * 2, calls
    assert_raises(Smtping::ValidationError) { c.cancel_bulk_job(" ") }
    assert_equal 2, calls.size
  end

  def test_cancel_bulk_job_already_finished
    c = Smtping::Client.new("sk_test", base_url: "https://api.test/api/v1", max_retries: 0)
    seen = []
    res = Struct.new(:code, :body) do
      def [](_name)
        nil
      end
    end
    c.define_singleton_method(:perform) do |method, uri, payload|
      seen << [method, uri.path, payload]
      res.new("409", '{"code":"already_finished","error":"This job has already finished.","status":"Succeeded"}')
    end
    err = assert_raises(Smtping::Error) { c.cancel_bulk_job("j1") }
    assert_equal [[:post, "/api/v1/verify/bulk/j1/cancel", nil]], seen
    assert_equal 409, err.status
    assert_equal "This job has already finished.", err.message
    assert_equal "already_finished", JSON.parse(err.body)["code"]
  end

  def test_cancelled_field_defaults_to_false
    c, = recorder({ "jobId" => "j1", "status" => "Succeeded" })
    assert_equal false, c.bulk.get("j1")["cancelled"]
    c, = recorder({ "jobId" => "j1", "status" => "Succeeded", "cancelled" => true })
    assert_equal true, c.bulk.get("j1")["cancelled"]
    c, = recorder({ "items" => [{ "jobId" => "a", "cancelled" => true }, { "jobId" => "b" }] })
    assert_equal [true, false], c.list_bulk_jobs["items"].map { |x| x["cancelled"] }
  end

  def test_errors
    assert_raises(Smtping::ValidationError) { client({}).verify(" ") }
    assert_raises(Smtping::ValidationError) { client({}).check("nope", "a@example.com") }
  end
end
