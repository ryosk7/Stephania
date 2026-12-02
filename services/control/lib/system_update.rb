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

  def initialize(dir:, version_file:, systemctl:)
    @dir = dir
    @version_file = version_file
    @systemctl = systemctl
  end

  def self.from_env(env = ENV)
    new(dir: env.fetch("STEPHANIA_UPDATE_FETCH_DIR", "/var/lib/stephania/update-fetch"),
      version_file: env.fetch("STEPHANIA_VERSION_FILE", "/etc/stephania-version"),
      systemctl: env.fetch("STEPHANIA_SYSTEMCTL", "systemctl"))
  end

  def current_version
    File.read(@version_file).strip
  rescue SystemCallError
    nil
  end

  # {state, current, latest, size, downloaded, message, at}. state is one of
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
    {
      state: state,
      current: current,
      latest: latest,
      size: raw["size"].is_a?(Integer) ? raw["size"] : nil,
      downloaded: state == "downloading" ? part_size : nil,
      message: message,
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

  def part_size
    File.size(File.join(@dir, "bundle.raucb.part"))
  rescue SystemCallError
    nil
  end
end
