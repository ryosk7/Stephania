# frozen_string_literal: true

require "json"
require "sequel"

# On-device observability (docs/OBSERVABILITY.md): hardware and system
# metrics sampled every second, and the activity log (what happened, from
# the event hub). Nothing leaves the device; Studio (Diagnostics) and
# `stephctl metrics` / `stephctl activity` read it through the API.
#
# Storage, sized for an SD card and the control plane's 128 MB:
# - the last hour at 1 s lives in RAM only (high-frequency metrics are
#   never written per second, MASTER-ARCHITECTURE §28);
# - 10 s averages and maxima for 24 hours and 60 s ones for 30 days go to
#   telemetry.db next to control.db. It is a separate file on purpose:
#   update snapshots copy control.db, and history must neither bloat them
#   nor be rolled back with them.
module Telemetry
  # name => [unit, description]; dynamic names (per interface, per
  # service) match a pattern below.
  CATALOG = {
    "cpu.percent" => ["%", "CPU busy, all cores"],
    "cpu.temperature_c" => ["°C", "SoC temperature"],
    "cpu.freq_mhz" => ["MHz", "CPU clock (core 0)"],
    "cpu.throttled" => ["bits", "Firmware throttling flags now (0 = none; 0x4 throttled, 0x2 capped, 0x1 under-voltage, 0x8 soft temp limit)"],
    "load.1m" => ["", "Load average, 1 minute"],
    "mem.available_bytes" => ["B", "Memory available"],
    "mem.used_percent" => ["%", "Memory in use"],
    "disk.data_free_bytes" => ["B", "Free space on the data partition"],
    "wifi.signal_dbm" => ["dBm", "Wi-Fi signal"]
  }.freeze
  PATTERNS = {
    /\Anet\.[a-z0-9]+\.(rx|tx)_bps\z/ => ["B/s", "Network traffic"],
    /\Aservice\.[a-z-]+\.memory_bytes\z/ => ["B", "Service memory (cgroup)"],
    /\Aservice\.[a-z-]+\.cpu_percent\z/ => ["%", "Service CPU (of one core)"]
  }.freeze
  NAME = /\A[a-z0-9_.-]{1,64}\z/

  def self.describe(name)
    CATALOG[name] || PATTERNS.find { |re, _| re.match?(name) }&.last
  end

  # Reads /proc, /sys and the cgroup tree. `root` lets tests point it at a
  # fake tree. Counters (CPU, network, cgroup CPU) become rates between
  # two samples, so the first sample has none of them.
  class Probe
    SERVICES = %w[stephania stephania-control stephania-phone stephania-provision stephania-ble stephania-maint].freeze
    INTERFACES = /\A(eth|wlan|end|enx)[a-z0-9]*\z/
    DISK_EVERY = 60

    def initialize(root: "/", data_path: "/data", now: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @root = root
      @data_path = data_path
      @now = now
      @prev = {}
      @disk_at = nil
      @disk = nil
      @throttled_path = Dir.glob(path("sys/devices/platform/**/get_throttled")).first
    end

    def sample
      t = @now.call
      out = {}
      cpu(out, t)
      out["cpu.temperature_c"] = read_i("sys/class/thermal/thermal_zone0/temp")&./(1000.0)
      out["cpu.freq_mhz"] = read_i("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq")&./(1000.0)
      out["cpu.throttled"] = throttled
      out["load.1m"] = read("proc/loadavg")&.split&.first&.to_f
      memory(out)
      network(out, t)
      services(out, t)
      out["disk.data_free_bytes"] = disk_free(t)
      out.compact
    end

    private

    def path(rel) = File.join(@root, rel)

    def read(rel)
      File.read(path(rel))
    rescue SystemCallError
      nil
    end

    def read_i(rel)
      v = read(rel)&.strip
      v && v.match?(/\A-?\d+\z/) ? v.to_i : nil
    end

    def throttled
      return nil unless @throttled_path
      v = File.read(@throttled_path).strip
      v.match?(/\A(0x)?\h+\z/) ? Integer(v.start_with?("0x") ? v : "0x#{v}") : nil
    rescue SystemCallError, ArgumentError
      nil
    end

    def rate(key, value, t)
      prev = @prev[key]
      @prev[key] = [value, t]
      return nil unless prev && t > prev[1] && value >= prev[0]
      (value - prev[0]) / (t - prev[1])
    end

    def cpu(out, _t)
      fields = read("proc/stat")&.lines&.first&.split
      return unless fields && fields[0] == "cpu"
      n = fields[1..].map(&:to_i)
      idle = n[3] + (n[4] || 0)
      total = n.sum
      prev = @prev[:cpu]
      @prev[:cpu] = [total, idle]
      return unless prev && total > prev[0]
      out["cpu.percent"] = (100.0 * (1 - (idle - prev[1]).to_f / (total - prev[0]))).round(1)
    end

    def memory(out)
      info = read("proc/meminfo")
      return unless info
      kb = info.lines.to_h { |l| k, v = l.split(":"); [k, v.to_i] }
      return unless kb["MemTotal"].to_i.positive? && kb["MemAvailable"]
      out["mem.available_bytes"] = kb["MemAvailable"] * 1024
      out["mem.used_percent"] = (100.0 * (1 - kb["MemAvailable"].to_f / kb["MemTotal"])).round(1)
    end

    def network(out, t)
      read("proc/net/dev")&.lines&.drop(2)&.each do |l|
        name, rest = l.split(":", 2)
        name = name.strip
        next unless rest && INTERFACES.match?(name)
        f = rest.split.map(&:to_i)
        rx = rate([:rx, name], f[0], t)
        tx = rate([:tx, name], f[8], t)
        out["net.#{name}.rx_bps"] = rx.round if rx
        out["net.#{name}.tx_bps"] = tx.round if tx
      end
      wl = read("proc/net/wireless")&.lines&.drop(2)&.first&.split
      out["wifi.signal_dbm"] = wl[3].to_f if wl && wl[3]
    end

    def services(out, t)
      SERVICES.each do |s|
        dir = "sys/fs/cgroup/system.slice/#{s}.service"
        mem = read_i("#{dir}/memory.current")
        out["service.#{s}.memory_bytes"] = mem if mem
        usec = read("#{dir}/cpu.stat")&.[](/^usage_usec (\d+)/, 1)&.to_i
        next unless usec
        r = rate([:svc, s], usec / 1e6, t)
        out["service.#{s}.cpu_percent"] = (100.0 * r).round(1) if r
      end
    end

    # statvfs is not in Ruby's core: df, once a minute.
    def disk_free(t)
      return @disk if @disk_at && t - @disk_at < DISK_EVERY
      @disk_at = t
      line = IO.popen(["df", "-Pk", @data_path], err: File::NULL, &:read).lines[1]
      @disk = line && line.split[3].to_i * 1024
    rescue SystemCallError, IOError
      @disk = nil
    end
  end

  # The RAM ring and the on-disk tiers.
  class Store
    RAW_SECONDS = 3600
    TIERS = {10 => 24 * 3600, 60 => 30 * 24 * 3600}.freeze # step => kept for
    RANGES = {"15m" => 900, "1h" => 3600, "6h" => 6 * 3600, "24h" => 24 * 3600, "7d" => 7 * 24 * 3600, "30d" => 30 * 24 * 3600}.freeze
    MAX_POINTS = 720

    attr_reader :db

    def initialize(path)
      @db = Sequel.sqlite(path || ":memory:", max_connections: 1, timeout: 1000)
      @db.run("PRAGMA journal_mode = WAL") if path
      @db.create_table?(:points) do
        Integer :step, null: false
        Integer :ts, null: false
        String :metric, null: false
        Float :avg, null: false
        Float :max, null: false
        primary_key %i[step metric ts]
      end
      @db.create_table?(:activity) do
        primary_key :id
        Integer :ts, null: false, index: true
        String :kind, null: false
        String :data, text: true, null: false
      end
      @mutex = Mutex.new
      @raw = [] # [[ts, {metric => value}], ...] oldest first
      @pending = Hash.new { |h, k| h[k] = {} } # step => {bucket_ts => {metric => [sum, n, max]}}
    end

    def add(ts, values)
      @mutex.synchronize do
        @raw << [ts, values]
        @raw.shift while @raw.first && @raw.first[0] <= ts - RAW_SECONDS
        TIERS.each_key do |step|
          bucket = ts - (ts % step)
          acc = @pending[step][bucket] ||= {}
          values.each do |m, v|
            a = acc[m] ||= [0.0, 0, -Float::INFINITY]
            a[0] += v
            a[1] += 1
            a[2] = v if v > a[2]
          end
        end
      end
      flush(ts)
    end

    def latest = @mutex.synchronize { @raw.last }

    # {step:, from:, to:, series: {metric => [[ts, avg, max], ...]}}
    def series(metrics, range, now)
      seconds = RANGES.fetch(range)
      from = now - seconds
      if seconds <= RAW_SECONDS
        step = [1, (seconds.to_f / MAX_POINTS).ceil].max
        rows = @mutex.synchronize { @raw.select { |ts, _| ts > from } }
        series = metrics.to_h { |m| [m, bucketize(rows.filter_map { |ts, v| [ts, v[m]] if v.key?(m) }, step)] }
      else
        step = seconds <= TIERS.keys.min * MAX_POINTS * 2 ? 10 : 60
        rows = @db[:points].where(step: step, metric: metrics).where { ts > from }.order(:ts).select_map(%i[metric ts avg max])
        series = metrics.to_h { |m| [m, []] }
        rows.each { |m, ts, avg, max| series[m] << [ts, avg.round(2), max.round(2)] }
        target = [step, (seconds.to_f / MAX_POINTS).ceil].max
        series.transform_values! { |pts| merge(pts, target) } if target > step
        step = target
      end
      {step: step, from: from, to: now, series: series}
    end

    def known_metrics
      names = @mutex.synchronize { @raw.flat_map { |_, v| v.keys } }
      (names + @db[:points].distinct.select_map(:metric)).uniq.sort
    end

    # Activity log: what happened (event hub events, minus meters).
    ACTIVITY_KEPT = 30 * 24 * 3600
    ACTIVITY_MAX = 20_000

    def record(ts, kind, data)
      @db[:activity].insert(ts: ts, kind: kind, data: JSON.generate(data))
      return unless rand < 0.01
      @db[:activity].where { self.ts < ts - ACTIVITY_KEPT }.delete
      over = @db[:activity].count - ACTIVITY_MAX
      @db[:activity].where(id: @db[:activity].order(:id).limit(over).select(:id)).delete if over.positive?
    end

    def activity(limit:, before: nil, kind: nil)
      q = @db[:activity].reverse_order(:id).limit(limit)
      q = q.where { id < before } if before
      q = q.where(Sequel.like(:kind, "#{kind.gsub(/[%_\\]/) { |c| "\\#{c}" }}%", escape: "\\")) if kind
      q.all.map { |r| {id: r[:id], ts: r[:ts], kind: r[:kind], data: JSON.parse(r[:data])} }
    end

    private

    # Writes buckets that are complete; prunes old rows once a minute.
    def flush(now)
      done = @mutex.synchronize do
        TIERS.keys.flat_map do |step|
          ready = @pending[step].keys.select { |b| b + step <= now }
          ready.map { |b| [step, b, @pending[step].delete(b)] }
        end
      end
      return if done.empty?
      @db.transaction do
        done.each do |step, bucket, acc|
          acc.each do |m, (sum, n, max)|
            @db[:points].insert_conflict(:replace).insert(step: step, ts: bucket, metric: m, avg: sum / n, max: max)
          end
        end
        if done.any? { |step, _, _| step == 60 }
          TIERS.each { |step, kept| @db[:points].where(step: step).where { ts < now - kept }.delete }
        end
      end
    end

    def bucketize(points, step)
      return points.map { |ts, v| [ts, v.round(2), v.round(2)] } if step == 1
      points.group_by { |ts, _| ts - (ts % step) }.sort.map do |b, pts|
        vs = pts.map(&:last)
        [b, (vs.sum / vs.size).round(2), vs.max.round(2)]
      end
    end

    def merge(points, step)
      points.group_by { |ts, _, _| ts - (ts % step) }.sort.map do |b, pts|
        [b, (pts.sum { |p| p[1] } / pts.size).round(2), pts.map { |p| p[2] }.max]
      end
    end
  end

  # One sample per second on its own thread; a failing probe never stops it.
  class Sampler
    def initialize(probe, store, interval: 1.0, clock: -> { Time.now.to_i })
      @probe = probe
      @store = store
      @interval = interval
      @clock = clock
    end

    def start
      @thread ||= Thread.new do
        loop do
          begin
            @store.add(@clock.call, @probe.sample)
          rescue StandardError => e
            warn "telemetry: #{e.class}: #{e.message}"
          end
          sleep @interval
        end
      end
      self
    end

    def stop
      @thread&.kill
      @thread = nil
    end
  end

  # Events that are not activity: meters and the per-stream snapshot.
  NOT_ACTIVITY = %w[audio.levels snapshot].freeze
end
