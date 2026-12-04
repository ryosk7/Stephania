# frozen_string_literal: true

require_relative "test_helper"

# /api/v1/system/update (docs/UPDATE.md "Updating from the network"): control
# starts stephania-update-fetch@{check,install}.service and reports state.json.
class SystemUpdateTest < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "u" * 32
  PASSWORD = "correct horse battery"

  def app = Control

  def setup
    Control.configure_storage(":memory:")
    Control.token = TOKEN
    Control.throttle = Accounts::Throttle.new
    Control.login_gate = Accounts::LoginGate.new
    @dir = Dir.mktmpdir("stephania-update")
    File.write(File.join(@dir, "version"), "0.2.6\n")
    @log = File.join(@dir, "systemctl.log")
    @systemctl = File.join(@dir, "systemctl")
    File.write(@systemctl, "#!/bin/sh\necho \"$*\" >>#{@log}\n[ ! -e #{@dir}/refuse ]\n")
    File.chmod(0o755, @systemctl)
    @reports = File.join(@dir, "update-report")
    Dir.mkdir(@reports)
    Control.system_update = SystemUpdate.new(dir: @dir, version_file: File.join(@dir, "version"), systemctl: @systemctl, report_dir: @reports)
    header "Host", "localhost"
    header "Content-Type", "application/json"
    header "Authorization", "Bearer #{TOKEN}"
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def body = JSON.parse(last_response.body)
  def started = File.exist?(@log) ? File.readlines(@log, chomp: true) : []
  def write_state(**fields) = File.write(File.join(@dir, "state.json"), JSON.generate({at: Time.now.to_i}.merge(fields)))

  def test_idle_before_any_check
    get "/api/v1/system/update"
    assert_equal 200, last_response.status
    assert_equal({"state" => "idle", "current" => "0.2.6", "latest" => nil, "size" => nil, "downloaded" => nil, "message" => nil, "log" => nil, "at" => nil}, body)
  end

  def test_check_and_install_start_their_units_without_waiting
    post "/api/v1/system/update/check"
    assert_equal 202, last_response.status, last_response.body
    write_state(state: "available", current: "0.2.6", latest: "0.2.7")
    post "/api/v1/system/update"
    assert_equal 202, last_response.status, last_response.body
    assert_equal ["start --no-block stephania-update-fetch@check.service", "start --no-block stephania-update-fetch@install.service"], started
  end

  def write_report(**fields) = File.write(File.join(@reports, "last-trial.json"), JSON.generate(fields))

  def test_a_rejected_trial_is_reported_with_its_reason_and_log
    @now = Time.now.to_i
    write_state(state: "rebooting", current: "0.2.6", latest: "0.2.7", at: @now - 300)
    write_report(slot: "B", version: nil, reason: "the new version did not finish starting", at: @now - 10,
      log: ["--- kernel log before the reset (pstore)", "Kernel panic - not syncing: VFS: Unable to mount root fs"])
    get "/api/v1/system/update"
    assert_equal "failed", body["state"]
    assert_equal "Version 0.2.7: the new version did not finish starting", body["message"]
    assert_equal ["--- kernel log before the reset (pstore)", "Kernel panic - not syncing: VFS: Unable to mount root fs"], body["log"]
  end

  def test_a_report_from_before_this_install_is_ignored
    @now = Time.now.to_i
    write_report(slot: "B", version: "0.2.7", reason: "old failure", at: @now - 600, log: ["old"])
    write_state(state: "rebooting", current: "0.2.6", latest: "0.2.8", at: @now - 300)
    get "/api/v1/system/update"
    assert_equal ["rebooting", nil, nil], body.values_at("state", "message", "log")
  end

  def test_a_report_does_not_hide_a_finished_update
    @now = Time.now.to_i
    File.write(File.join(@dir, "version"), "0.2.7\n")
    write_state(state: "rebooting", current: "0.2.6", latest: "0.2.7", at: @now - 300)
    write_report(slot: "B", version: "0.2.7", reason: "x", at: @now - 10, log: [])
    get "/api/v1/system/update"
    assert_equal "up_to_date", body["state"]
  end

  def test_a_malformed_report_is_ignored
    @now = Time.now.to_i
    write_state(state: "rebooting", current: "0.2.6", latest: "0.2.7", at: @now - 300)
    File.write(File.join(@reports, "last-trial.json"), "{not json")
    get "/api/v1/system/update"
    assert_equal "rebooting", body["state"]
    write_report(at: "soon", reason: "x")
    get "/api/v1/system/update"
    assert_equal "rebooting", body["state"]
  end

  def test_download_progress_comes_from_the_partial_file
    write_state(state: "downloading", current: "0.2.6", latest: "0.2.7", size: 1000)
    File.write(File.join(@dir, "bundle.raucb.part"), "x" * 250)
    get "/api/v1/system/update"
    assert_equal ["downloading", "0.2.7", 1000, 250], body.values_at("state", "latest", "size", "downloaded")
  end

  def test_one_run_at_a_time
    write_state(state: "downloading", latest: "0.2.7")
    post "/api/v1/system/update"
    assert_equal 409, last_response.status
    assert_equal "update_in_progress", body.dig("error", "code")
    assert_empty started
  end

  def test_a_run_that_never_finished_is_reported_failed_and_can_be_retried
    File.write(File.join(@dir, "state.json"), JSON.generate(state: "installing", latest: "0.2.7", at: Time.now.to_i - 4000))
    get "/api/v1/system/update"
    assert_equal "failed", body["state"]
    post "/api/v1/system/update"
    assert_equal 202, last_response.status
  end

  def test_after_rebooting_into_the_new_version_it_is_up_to_date
    write_state(state: "rebooting", latest: "0.2.7")
    File.write(File.join(@dir, "version"), "0.2.7\n")
    get "/api/v1/system/update"
    assert_equal ["up_to_date", "0.2.7"], body.values_at("state", "current")
  end

  def test_systemd_refusing_is_a_503
    File.write(File.join(@dir, "refuse"), "")
    post "/api/v1/system/update/check"
    assert_equal 503, last_response.status
    assert_equal "update_unavailable", body.dig("error", "code")
  end

  def test_garbage_state_reads_as_idle
    File.write(File.join(@dir, "state.json"), "{not json")
    get "/api/v1/system/update"
    assert_equal "idle", body["state"]
  end

  def test_operators_may_look_but_not_start
    post "/api/v1/users", JSON.generate(username: "olive", password: PASSWORD, role: "operator")
    assert_equal 201, last_response.status, last_response.body
    header "Authorization", nil
    post "/api/v1/auth/session", JSON.generate(username: "olive", password: PASSWORD)
    header "X-CSRF-Token", body["csrf_token"]
    get "/api/v1/system/update"
    assert_equal 200, last_response.status
    post "/api/v1/system/update"
    assert_equal 403, last_response.status
    post "/api/v1/system/update/check"
    assert_equal 403, last_response.status
    assert_empty started
  end

  def test_unknown_mode_is_a_programming_error
    assert_raises(ArgumentError) { Control.system_update.start("rm -rf") }
  end
end
