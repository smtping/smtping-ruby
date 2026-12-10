# frozen_string_literal: true

module Smtping
  # Bulk verification: submit a list, poll the job, fetch the results.
  class Bulk
    def initialize(client)
      @client = client
    end

    # Submit up to 100,000 addresses. Duplicates and malformed addresses are removed first.
    def create(emails)
      list = Smtping.normalize(emails, valid_only: true)
      raise ValidationError, "No valid email address in the list" if list.empty?
      raise ValidationError, "A bulk job accepts up to #{BULK_MAX} addresses" if list.size > BULK_MAX

      job = @client.request(:post, "/verify/bulk", { emails: list }) || {}
      job["totalEmails"] ||= list.size
      job
    end

    # Status of one job. Keys: "jobId", "status" (Preparing, Paused, Processing, Succeeded, Failed), "progress" (0-100),
    # "processedEmails", "totalEmails", "remainingEmails", "queuePosition" (1 = next to start, only while Preparing),
    # "source" (dashboard, api, mcp, n8n, ...), "fileName", "summary", "createdAt", "startedAt", "finishedAt",
    # "errorMessage", "cancelled". While the job runs, "summary" holds the counts so far. "totalEmails",
    # "remainingEmails", "queuePosition", "fileName", "startedAt" and "finishedAt" can be nil. "cancelled" is true
    # once a cancel took effect (false when the API leaves it out).
    def get(job_id)
      job = @client.request(:get, "/verify/bulk/#{escape(job_id)}") || {}
      job["jobId"] ||= job_id
      with_cancelled(job)
    end

    # Cancel a job. What is spent stays spent. A job that never started closes at once with no charge. A running
    # job stops at its next stop point: the addresses already checked are delivered (and charged), the rest come
    # back as unknown (free). Calling it again returns the same answer.
    # Returns { "jobId", "status", "cancelled", "message" }. A finished job raises Smtping::Error with status 409
    # (body has "code": "already_finished"). A team member without the admin role gets Smtping::AuthenticationError
    # (a Smtping::Error) with status 403 (body has "code": "team_role_forbidden").
    def cancel(job_id)
      id = job_id.to_s.strip
      raise ValidationError, "Job id is required" if id.empty?

      r = @client.request(:post, "/verify/bulk/#{escape(id)}/cancel") || {}
      r["jobId"] ||= id
      with_cancelled(r)
    end

    # List the account's jobs, newest first, from every source (dashboard, API, integrations).
    # status: nil, "running", "preparing", "succeeded" or "failed" ("queued" still works, deprecated). page is 1-based, page_size 1-100.
    # Returns { "page", "pageSize", "totalCount", "totalPages", "items" }. Items carry the same keys as #get
    # except "summary" (call #get for it).
    def list(status: nil, page: 1, page_size: 20)
      query = {}
      s = status.to_s.strip
      query["status"] = s unless s.empty?
      query["page"] = page.to_i
      query["pageSize"] = page_size.to_i
      page = @client.request(:get, "/verify/bulk?#{URI.encode_www_form(query)}") || {}
      page["items"].each { |item| with_cancelled(item) } if page.is_a?(Hash) && page["items"].is_a?(Array)
      page
    end

    def results(job_id)
      data = @client.request(:get, "/verify/bulk/#{escape(job_id)}/result")
      data = data["results"] if data.is_a?(Hash) && data.key?("results")
      return [] unless data.is_a?(Array)

      data.map { |r| r.merge("band" => Smtping.band_of(r)) }
    end

    # Poll until the job succeeds, then return its results. The block, if any, receives each job status.
    def wait(job_id, timeout: 1800, interval: 5)
      deadline = now + timeout
      delay = interval.to_f
      loop do
        job = get(job_id)
        yield job if block_given?
        status = job["status"].to_s.downcase
        return results(job_id) if status == "succeeded"

        if %w[failed cancelled].include?(status)
          detail = job["errorMessage"].to_s.empty? ? "" : ": #{job['errorMessage']}"
          raise JobFailedError.new("Job #{job_id} #{status}#{detail}", job)
        end
        raise TimeoutError, "Job #{job_id} still running after #{timeout} s" if now + delay > deadline

        sleep(delay)
        delay = [delay * 1.5, 30.0].min
      end
    end

    # Create a job and wait for its results in one call.
    def run(emails, **options, &block)
      job = create(emails)
      wait(job["jobId"], **options, &block)
    end

    private

    def with_cancelled(job)
      job["cancelled"] = false if job.is_a?(Hash) && !job.key?("cancelled")
      job
    end

    def escape(value)
      URI.encode_www_form_component(value.to_s)
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
