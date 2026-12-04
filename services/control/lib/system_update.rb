# frozen_string_literal: true

require "json"

# Updating from the network (docs/UPDATE.md "Updating from the network").
# stephania-update-fetch@{check,install}.service (os/rauc/stephania-update-fetch)
# does the work as stephania-maint and reports progress in state.json; the
# control plane only starts those units (polkit allows it exactly that,
# systemd/stephania-control.polkit.rules) and reads the state.
class SystemUpdate
  MODES = %w[check install].freeze
  ACTIVE = %w[checking downloading installing rebooting].freeze
  # A run is a oneshot unit with TimeoutStartSec=1h: an active state older
  # than that was left by a run that did not finish (power loss, crash).
  STALE_AFTER = 3900

  # report_dir: where stephania-bootctl keeps why the last update trial
  # failed (last-trial.json, docs/UPDATE.md "When a trial fails").
  def initialize(dir:, version_file:, systemctl:, report_dir: nil)
    @dir = dir
    @version_file = version_file
    @systemctl = systemctl
    @report_dir = report_dir
  end

  def self.from_env(env = ENV)
    new(dir: env.fetch("STEPHANIA_UPDATE_FETCH_DIR", "/var/lib/stephania/update-fetch"),
      version_file: env.fetch("STEPHANIA_VERSION_FILE", "/etc/stephania-version"),
      systemctl: env.fetch("STEPHANIA_SYSTEMCTL", "systemctl"),
      report_dir: env.fetch("STEPHANIA_TRIAL_REPORT_DIR", "/var/lib/stephania/update-report"))
  end

  def current_version
    File.read(@version_file).strip
  rescue SystemCallError
    nil
  end

  # {state, current, latest, size, downloaded, message, log, at}. state is one of
  # idle, checking, up_to_date, available, downloading, installing,
  # rebooting, failed.
  def status(now: Time.now.to_i)
    raw = read_state
    state = raw["state"].is_a?(String) ? raw["state"] : "idle"
    at = raw["at"].is_a?(Integer) ? raw["at"] : nil
    message = raw["message"].is_a?(String) && !raw["message"].empty? ? raw["message"] : nil
    if ACTIVE.include?(state) && (at.nil? || now - at > STALE_AFTER)
      state = "failed"
      message = "the last update did not finish; try again"
    end
    current = current_version
    latest = raw["latest"].is_a?(String) && !raw["latest"].empty? ? raw["latest"] : nil
    # Installed since the last check (the device rebooted into it).
    state = "up_to_date" if latest && latest == current && %w[available rebooting failed].include?(state)
    # The trial of the update this state is about was rejected: say why,
    # instead of "rebooting" until the state goes stale.
    log = nil
    trial = read_trial_report
    if trial && state != "up_to_date" && at && trial[:at] >= at
      state = "failed"
      version = trial[:version] || latest
      message = "#{version ? "Version #{version}" : "The new version"}: #{trial[:reason]}"
      log = trial[:log]
    end
    {
      state: state,
      current: current,
      latest: latest,
      size: raw["size"].is_a?(Integer) ? raw["size"] : nil,
      downloaded: state == "downloading" ? part_size : nil,
      message: message,
      log: log,
      at: at
    }
  end

  def active? = ACTIVE.include?(status[:state])

  # Starts the unit without waiting for it; false when systemd refused.
  def start(mode)
    raise ArgumentError, "unknown mode #{mode}" unless MODES.include?(mode)

    system(@systemctl, "start", "--no-block", "stephania-update-fetch@#{mode}.service", out: File::NULL, err: File::NULL) == true
  end

  private

  def read_state
    value = JSON.parse(File.read(File.join(@dir, "state.json"), 4096))
    value.is_a?(Hash) ? value : {}
  rescue SystemCallError, JSON::ParserError
    {}
  end

  # {at, reason, version, log} from last-trial.json, or nil. Written by
  # root; only its shape is trusted here, and the strings are cut short.
  def read_trial_report
    return nil unless @report_dir

    raw = JSON.parse(File.read(File.join(@report_dir, "last-trial.json"), 65_536))
    return nil unless raw.is_a?(Hash) && raw["at"].is_a?(Integer) && raw["reason"].is_a?(String) && !raw["reason"].empty?

    version = raw["version"].is_a?(String) && !raw["version"].empty? ? raw["version"][0, 64] : nil
    log = raw["log"].is_a?(Array) ? raw["log"].grep(String).first(100).map { |l| l[0, 300] } : []
    {at: raw["at"], reason: raw["reason"][0, 300], version: version, log: log}
  rescue SystemCallError, JSON::ParserError
    nil
  end

  def part_size
    File.size(File.join(@dir, "bundle.raucb.part"))
  rescue SystemCallError
    nil
  end
end
