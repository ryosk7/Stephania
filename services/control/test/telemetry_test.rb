# frozen_string_literal: true

require_relative "test_helper"

# docs/OBSERVABILITY.md: metrics from /proc, /sys and cgroups, the RAM ring
# and the on-disk tiers, the activity log and their API.
class TelemetryTest < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "t" * 32
  PASSWORD = "correct horse battery"

  def app = Control

  def setup
    Control.configure_storage(":memory:")
    Control.token = TOKEN
    Control.throttle = Accounts::Throttle.new
    Control.login_gate = Accounts::LoginGate.new
    Control.configure_events(interval: 3600)
    Control.configure_telemetry(nil)
    @root = Dir.mktmpdir("stephania-proc")
    header "Host", "localhost"
    header "Content-Type", "application/json"
    header "Authorization", "Bearer #{TOKEN}"
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def body = JSON.parse(last_response.body)

  def put(rel, text)
    path = File.join(@root, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  # Two snapshots of a Pi 5, one second apart.
  def fake_pi(cpu:, rx:, svc_usec:)
    put("proc/stat", "cpu  #{cpu.join(" ")} 0 0 0\ncpu0 1 2 3 4\n")
    put("proc/meminfo", "MemTotal:        8000000 kB\nMemFree:  100 kB\nMemAvailable:    6000000 kB\n")
    put("proc/loadavg", "0.42 0.30 0.20 1/200 1234\n")
    put("proc/net/dev", "Inter-| Receive\n face |bytes\n    lo: 999 1 0 0 0 0 0 0 999 1 0 0 0 0 0 0\n wlan0: #{rx} 10 0 0 0 0 0 0 #{rx / 2} 5 0 0 0 0 0 0\n")
    put("proc/net/wireless", "Inter-| sta-|\n face | tus |\n wlan0: 0000   52.  -58.  -256        0      0      0      0      0        0\n")
    put("sys/class/thermal/thermal_zone0/temp", "61250\n")
    put("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "2400000\n")
    put("sys/devices/platform/soc@107c000000/soc@107c000000:firmware/get_throttled", "50005\n")
    put("sys/fs/cgroup/system.slice/stephania.service/memory.current", "73400320\n")
    put("sys/fs/cgroup/system.slice/stephania.service/cpu.stat", "usage_usec #{svc_usec}\nuser_usec 1\n")
  end

  def test_probe_reads_a_pi_and_turns_counters_into_rates
    t = [100.0]
    fake_pi(cpu: [100, 0, 100, 800, 0], rx: 1_000, svc_usec: 1_000_000)
    probe = Telemetry::Probe.new(root: @root, data_path: @root, now: -> { t[0] })
    first = probe.sample
    assert_equal 61.25, first["cpu.temperature_c"]
    assert_equal 2400.0, first["cpu.freq_mhz"]
    assert_equal 0x50005, first["cpu.throttled"]
    assert_equal 0.42, first["load.1m"]
    assert_equal 6_000_000 * 1024, first["mem.available_bytes"]
    assert_equal 25.0, first["mem.used_percent"]
    assert_equal(-58.0, first["wifi.signal_dbm"])
    assert_equal 73_400_320, first["service.stephania.memory_bytes"]
    refute first.key?("cpu.percent"), "no rate before a second sample"
    refute first.key?("net.lo.rx_bps"), "loopback is not a network interface"

    t[0] = 101.0
    fake_pi(cpu: [150, 0, 150, 900, 0], rx: 5_000, svc_usec: 1_250_000)
    second = probe.sample
    assert_equal 50.0, second["cpu.percent"] # 100 busy of 200 jiffies
    assert_equal 4000, second["net.wlan0.rx_bps"]
    assert_equal 2000, second["net.wlan0.tx_bps"]
    assert_equal 25.0, second["service.stephania.cpu_percent"]
  end

  def test_missing_sources_are_left_out_not_invented
    sample = Telemetry::Probe.new(root: @root, data_path: File.join(@root, "nope")).sample
    assert_empty sample.keys - ["disk.data_free_bytes"]
    assert_nil sample["disk.data_free_bytes"]
  end

  def test_last_hour_comes_from_ram_older_from_the_tiers
    store = Telemetry::Store.new(nil)
    now = 1_000_000
    (0...120).each { |i| store.add(now - 120 + i, {"cpu.percent" => i.to_f}) }
    fifteen = store.series(["cpu.percent"], "15m", now)
    assert_equal 2, fifteen[:step] # 900 s / 720 points
    assert_equal [now - 120, 0.5, 1.0], fifteen[:series]["cpu.percent"].first
    # 10 s buckets were written for completed periods; the 24 h view reads them.
    day = store.series(["cpu.percent"], "24h", now)
    assert_operator day[:series]["cpu.percent"].size, :>=, 1
    ts, avg, max = day[:series]["cpu.percent"].last
    assert_operator ts, :<, now
    assert_operator max, :>=, avg
  end

  def test_the_ring_forgets_after_an_hour_and_old_tiers_are_pruned
    store = Telemetry::Store.new(nil)
    store.add(0, {"load.1m" => 1.0})
    store.add(3700, {"load.1m" => 2.0})
    assert_equal [[3700, 2.0, 2.0]], store.series(["load.1m"], "1h", 3700)[:series]["load.1m"]
    store.add(40 * 24 * 3600, {"load.1m" => 3.0})
    assert_equal 0, store.db[:points].where { ts < 30 * 24 * 3600 }.count
  end

  def test_api_current_values_carry_units
    Control.telemetry.add(Time.now.to_i, {"cpu.temperature_c" => 55.5, "service.stephania.memory_bytes" => 10.0})
    get "/api/v1/telemetry"
    assert_equal 200, last_response.status
    assert_equal({"value" => 55.5, "unit" => "°C", "description" => "SoC temperature"}, body.dig("metrics", "cpu.temperature_c"))
    assert_equal "B", body.dig("metrics", "service.stephania.memory_bytes", "unit")
  end

  def test_api_series_validates_its_query
    get "/api/v1/telemetry/series?metrics=cpu.percent&range=1h"
    assert_equal 200, last_response.status
    assert_equal({"cpu.percent" => []}, body["series"])
    ["metrics=&range=1h", "metrics=cpu.percent&range=2y", "metrics=a;drop&range=1h", "metrics=#{(["a"] * 17).join(",")}"].each do |q|
      get "/api/v1/telemetry/series?#{q}"
      assert_equal 422, last_response.status, q
    end
  end

  def test_activity_log_follows_the_event_hub_without_meters
    Control.events.publish("maintenance.window_opened", {actor: "owner", expires_at: 1, root: false})
    Control.events.publish("audio.levels", {inputs: []})
    Control.events.publish("stream.state_changed", {state: "streaming"})
    get "/api/v1/activity"
    assert_equal 200, last_response.status
    assert_equal %w[stream.state_changed maintenance.window_opened], body["entries"].map { |e| e["kind"] }
    get "/api/v1/activity?kind=maintenance.&limit=5"
    assert_equal({"actor" => "owner", "expires_at" => 1, "root" => false}, body["entries"].first["data"])
    older = body["entries"].first["id"]
    get "/api/v1/activity?before=#{older}"
    assert_empty body["entries"]
    get "/api/v1/activity?limit=0"
    assert_equal 422, last_response.status
    get "/api/v1/activity?kind=%25"
    assert_equal 422, last_response.status
  end

  def test_operators_see_metrics_but_not_who_did_what
    post "/api/v1/users", JSON.generate(username: "olive", password: PASSWORD, role: "operator")
    assert_equal 201, last_response.status, last_response.body
    header "Authorization", nil
    post "/api/v1/auth/session", JSON.generate(username: "olive", password: PASSWORD)
    header "X-CSRF-Token", body["csrf_token"]
    get "/api/v1/telemetry"
    assert_equal 200, last_response.status
    get "/api/v1/activity"
    assert_equal 403, last_response.status
  end
end
