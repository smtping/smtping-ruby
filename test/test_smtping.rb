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

  # The band of the API wins; the status is only the fallback.
  def test_single
    assert_equal "judgement", band({ "status" => "valid", "band" => "judgement" })
    assert_equal "safe", band({ "status" => "valid" })
    assert_equal "safe", band({ "status" => "valid", "band" => "other" })
    assert_equal "avoid", band({ "status" => "no_reply" })
    assert_equal "judgement", band({ "status" => "risky_legacy" })
    assert_equal "safe", band({ "status" => "valid_catchall" })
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
    assert_equal [[:get, "/verify/bulk?status=running&page=2&pageSize=50", nil],
                  [:get, "/verify/bulk?status=queued&page=1&pageSize=20", nil]], calls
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
            "summary" => { "valid" => 300, "invalid" => 50 }, "startedAt" => "2026-12-10T09:00:05Z" }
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
  end

  def test_errors
    assert_raises(Smtping::ValidationError) { client({}).verify(" ") }
    assert_raises(Smtping::ValidationError) { client({}).check("nope", "a@example.com") }
  end
end
