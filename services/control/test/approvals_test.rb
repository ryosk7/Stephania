# frozen_string_literal: true

require_relative "test_helper"

# Phone approvals (docs/AUTH.md "Approvals"): a computer asks without
# credentials, the owner approves in Connect, and the computer's own token
# then works for that scope only.
class ApprovalsTest < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "a" * 32
  PASSWORD = "correct horse battery"

  def app = Control

  def setup
    Control.configure_storage(":memory:")
    Control.token = TOKEN
    Control.throttle = Accounts::Throttle.new
    Control.login_gate = Accounts::LoginGate.new
    @dir = Dir.mktmpdir("stephania-approvals")
    File.write(File.join(@dir, "version"), "0.2.9\n")
    systemctl = File.join(@dir, "systemctl")
    File.write(systemctl, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, systemctl)
    Control.system_update = SystemUpdate.new(dir: @dir, version_file: File.join(@dir, "version"), systemctl: systemctl)
    @maint = FakeEngine.new do |req|
      p = req["params"] || {}
      case req["method"]
      when "window.open"
        FakeEngine.ok(req, {"window_id" => "0123456789abcdef", "root" => p["root"], "actor" => p["actor"], "user" => p["root"] ? "root" : "maint",
                            "opened_at" => 1, "expires_at" => 600, "sessions_end_at" => 3600, "accepting" => true})
      when "status" then FakeEngine.ok(req, {"open" => false, "window" => nil, "code_locked_until" => nil})
      else FakeEngine.error(req, "invalid_params", "unknown method")
      end
    end
    Control.maint = EngineClient.new(socket_path: @maint.path)
    header "Host", "localhost"
    header "Content-Type", "application/json"
  end

  def teardown
    @maint.close
    FileUtils.remove_entry(@dir)
  end

  def body = JSON.parse(last_response.body)
  def as_owner = header("Authorization", "Bearer #{TOKEN}")
  def as(token) = header("Authorization", "Bearer #{token}")
  def maint_requests = Array.new(@maint.requests.size) { @maint.requests.pop }

  # A computer's request: returns [token, id].
  def ask(scope, client: "MacBook-Pro", **more)
    token = "t3g_#{SecureRandom.hex(32)}"
    header "Authorization", nil
    post "/api/v1/approvals", JSON.generate(client: client, scope: scope, token_sha256: OpenSSL::Digest::SHA256.hexdigest(token), **more)
    [token, last_response.status == 201 ? body["id"] : nil]
  end

  def approve(id, code: nil)
    as_owner
    post "/api/v1/approvals/#{id}/approve", code ? JSON.generate(code: code) : ""
  end

  def test_a_waiting_request_can_read_only_its_own_state
    token, id = ask("update")
    assert_equal 201, last_response.status, last_response.body
    assert_equal({"id" => id, "client" => "MacBook-Pro", "client_addr" => "127.0.0.1", "scope" => "update", "state" => "pending", "first_contact" => false},
      body.slice("id", "client", "client_addr", "scope", "state", "first_contact"))
    as token
    get "/api/v1/approvals/current"
    assert_equal "pending", body["state"]
    get "/api/v1/system/update"
    assert_equal 403, last_response.status
    assert_equal "not approved", body.dig("error", "message")
  end

  def test_connect_sees_the_request_and_an_approval_opens_only_its_scope
    token, id = ask("update")
    as_owner
    get "/api/v1/approvals"
    assert_equal [id], body.map { |r| r["id"] }
    approve(id)
    assert_equal 200, last_response.status, last_response.body
    assert_equal "approved", body["state"]
    as token
    get "/api/v1/system/update"
    assert_equal 200, last_response.status
    post "/api/v1/system/update/check"
    assert_equal 202, last_response.status, last_response.body
    [%w[GET /api/v1/activity], %w[GET /api/v1/users], %w[POST /api/v1/stream/start], %w[GET /api/v1/approvals],
     %w[GET /api/v1/maintenance]].each do |verb, path|
      send(verb.downcase, path)
      assert_equal 403, last_response.status, "#{verb} #{path}"
    end
  end

  def test_an_approval_cannot_approve_others
    token, id = ask("update")
    approve(id)
    as_owner
    delete "/api/v1/approvals/current" # the owner token has no current approval
    assert_equal 404, last_response.status
    _, other = ask("status")
    as token
    post "/api/v1/approvals/#{other}/approve", ""
    assert_equal 403, last_response.status
  end

  def test_two_waiting_requests_refuse_each_other
    first, id = ask("update")
    _, second = ask("status", client: "evil")
    assert_nil second
    assert_equal 409, last_response.status
    assert_equal "approval_conflict", body.dig("error", "code")
    as first
    get "/api/v1/approvals/current"
    assert_equal "conflict", body["state"]
    approve(id)
    assert_equal 409, last_response.status
    as_owner
    get "/api/v1/approvals"
    assert_equal %w[conflict conflict], body.map { |r| r["state"] }
  end

  def test_a_denied_request_stays_denied
    token, id = ask("update")
    as_owner
    post "/api/v1/approvals/#{id}/deny", ""
    assert_equal "denied", body["state"]
    as token
    get "/api/v1/system/update"
    assert_equal 403, last_response.status
    approve(id)
    assert_equal 409, last_response.status
  end

  def test_requests_and_approvals_expire
    token, id = ask("status")
    Control.db[:approvals].where(id: id).update(expires_at_unix: Time.now.to_i)
    approve(id)
    assert_equal 404, last_response.status
    token, id = ask("status")
    approve(id)
    assert_equal 200, last_response.status
    assert_in_delta Time.now.to_i + 3600, body["expires_at_unix"], 5
    Control.db[:approvals].where(id: id).update(expires_at_unix: Time.now.to_i)
    as token
    get "/api/v1/telemetry"
    assert_equal 401, last_response.status
  end

  def test_the_computer_ends_its_approval
    token, id = ask("status")
    approve(id)
    as token
    delete "/api/v1/approvals/current"
    assert_equal 204, last_response.status
    get "/api/v1/approvals/current"
    assert_equal 401, last_response.status
  end

  def test_maintenance_opens_one_window_with_the_code_connect_sent
    token, id = ask("maintenance")
    approve(id)
    assert_equal 422, last_response.status, "a maintenance approval needs the code"
    approve(id, code: "123456")
    assert_equal 200, last_response.status, last_response.body
    as token
    post "/api/v1/maintenance/window", ""
    assert_equal 201, last_response.status, last_response.body
    req = maint_requests.find { |r| r["method"] == "window.open" }
    assert_equal({"actor" => "approval.#{id}", "client_addr" => "127.0.0.1", "code" => "123456", "root" => false}, req["params"])
    post "/api/v1/maintenance/window", ""
    assert_equal 409, last_response.status
    assert_equal "approval_used", body.dig("error", "code")
  end

  def test_root_needs_the_root_scope
    token, id = ask("maintenance_root")
    approve(id, code: "654321")
    as token
    post "/api/v1/maintenance/window", ""
    assert_equal 201, last_response.status, last_response.body
    assert_equal true, maint_requests.find { |r| r["method"] == "window.open" }.dig("params", "root")
  end

  def test_only_maintenance_takes_a_code
    _, id = ask("update")
    approve(id, code: "123456")
    assert_equal 422, last_response.status
  end

  def test_operators_neither_see_nor_approve
    _, id = ask("update")
    as_owner
    post "/api/v1/users", JSON.generate(username: "olga", password: PASSWORD, role: "operator")
    header "Authorization", nil
    post "/api/v1/auth/session", JSON.generate(username: "olga", password: PASSWORD)
    header "X-CSRF-Token", body["csrf_token"]
    get "/api/v1/approvals"
    assert_equal 403, last_response.status
    post "/api/v1/approvals/#{id}/approve", ""
    assert_equal 403, last_response.status
  end

  def test_bad_requests_and_reused_tokens_are_refused
    [{client: "", scope: "update", token_sha256: "a" * 64}, {client: "m", scope: "admin", token_sha256: "a" * 64},
     {client: "m", scope: "update", token_sha256: "xyz"}, {client: "m", scope: "update", token_sha256: "a" * 64, extra: 1}].each do |bad|
      post "/api/v1/approvals", JSON.generate(bad)
      assert_equal 422, last_response.status, bad.inspect
    end
    post "/api/v1/approvals", JSON.generate(client: "m", scope: "update", token_sha256: "b" * 64)
    as_owner
    post "/api/v1/approvals/#{body["id"]}/deny", ""
    header "Authorization", nil
    post "/api/v1/approvals", JSON.generate(client: "m", scope: "update", token_sha256: "b" * 64)
    assert_equal 409, last_response.status
    assert_equal "duplicate_token", body.dig("error", "code")
  end

  def test_a_first_contact_is_shown_to_connect
    _, id = ask("status", first_contact: true)
    as_owner
    get "/api/v1/approvals"
    assert_equal [[id, true]], body.map { |r| [r["id"], r["first_contact"]] }
    post "/api/v1/approvals", JSON.generate(client: "m", scope: "status", token_sha256: "c" * 64, first_contact: "yes")
    assert_equal 422, last_response.status
  end

  def test_approval_names_are_reserved_for_accounts
    as_owner
    post "/api/v1/users", JSON.generate(username: "approval.1a2b3c4d", password: PASSWORD, role: "admin")
    assert_equal 422, last_response.status
  end
end
