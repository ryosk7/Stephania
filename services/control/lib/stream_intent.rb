# frozen_string_literal: true

require "json"
require "securerandom"

# The operator's desired streaming state (docs/IPC.md, "Restart
# reconciliation"). The engine keeps no state across restarts, so an engine
# that was killed while live (an OOM kill, a crash, `steph restart engine
# --while-live`) comes back idle. Control records here that the operator
# started a stream, and with which engine instance, and re-issues
# `stream.start` with the stored destination when a new engine instance
# appears while the operator still wants to be live.
#
# Rules (#resume_for):
# - only within the same boot (`boot_id`): after a reboot or power cut the
#   first start stays manual (MASTER-ARCHITECTURE §27);
# - only for an engine instance other than the one the stream ran on, and
#   only when that engine is not already streaming;
# - at most MAX_RESUMES within RESUME_WINDOW seconds, so an engine that is
#   killed again by every start is not restarted forever; then the intent
#   is dropped and the operator starts again by hand.
# The intent ends with POST /stream/stop, and when the engine instance it
# was started on reports that it is not streaming (it stopped on its own
# after a final error such as a rejected stream key, or was stopped over
# its socket by something other than control).
#
# Stored beside control.db (0600, no secrets: the destination stays in
# OutputStore); `path` nil keeps it in memory (tests).
class StreamIntent
  MAX_RESUMES = 3
  RESUME_WINDOW = 600
  BOOT_ID_FILE = "/proc/sys/kernel/random/boot_id"

  def self.current_boot_id
    File.read(BOOT_ID_FILE).strip
  rescue SystemCallError
    nil
  end

  def initialize(path, boot_id: self.class.current_boot_id)
    @path = path
    @boot_id = boot_id
    @lock = Mutex.new
    @memory = nil
  end

  attr_reader :path

  # The operator started a stream on engine `instance_id` (nil if unknown).
  def live!(instance_id, now: Time.now.to_f)
    @lock.synchronize { store({"live" => true, "boot_id" => @boot_id, "instance_id" => instance_id, "since" => now, "resumes" => []}) }
  end

  # The operator stopped, or the engine gave up on its own.
  def stopped!
    @lock.synchronize do
      @memory = nil
      File.delete(@path) if @path && File.exist?(@path)
    end
  rescue SystemCallError
    nil
  end

  def live? = !load.nil?

  def load
    @lock.synchronize { read }
  end

  # Decides what to do for an engine status seen when an engine (re)appears:
  # :resume (call stream.start, then #resumed!), :give_up (intent dropped:
  # too many resumes or another boot) or nil (nothing to do).
  def resume_for(status, now: Time.now.to_i)
    @lock.synchronize do
      record = read
      next nil unless record && status.is_a?(Hash)
      next nil if status["streaming_requested"] == true
      next nil if record["instance_id"] && record["instance_id"] == status["instance_id"]

      if record["boot_id"] != @boot_id
        drop
        next :give_up
      end
      recent = record["resumes"].select { |t| t > now - RESUME_WINDOW }
      if recent.size >= MAX_RESUMES
        drop
        next :give_up
      end
      :resume
    end
  end

  # stream.start was accepted by engine `instance_id`.
  def resumed!(instance_id, now: Time.now.to_f)
    @lock.synchronize do
      record = read
      next unless record

      record["resumes"] = record["resumes"].select { |t| t > now.to_i - RESUME_WINDOW } << now.to_i
      record["instance_id"] = instance_id
      record["since"] = now
      store(record)
    end
  end

  # Drops the intent when the engine it runs on is not streaming any more,
  # for a status requested at `polled_at` (Time#to_f), after the stream was
  # started: a status read before that start may predate it. Returns true
  # when it dropped the intent.
  def ended_by?(status, polled_at)
    @lock.synchronize do
      record = read
      next false unless record && status.is_a?(Hash) && status["streaming_requested"] == false
      next false unless record["instance_id"] && record["instance_id"] == status["instance_id"]
      next false unless record["since"].is_a?(Numeric) && record["since"] < polled_at

      drop
      true
    end
  end

  private

  def read
    return @memory unless @path
    return nil unless File.file?(@path)

    record = JSON.parse(File.read(@path))
    valid = record.is_a?(Hash) && record["live"] == true && record["resumes"].is_a?(Array) && record["resumes"].all?(Integer)
    valid ? record : nil
  rescue JSON::ParserError, SystemCallError
    nil
  end

  def drop
    @memory = nil
    File.delete(@path) if @path && File.exist?(@path)
  rescue SystemCallError
    nil
  end

  # Atomic replace: a new 0600 file beside the old one, fsync, rename.
  def store(record)
    return @memory = record unless @path

    dir = File.dirname(@path)
    tmp = File.join(dir, ".#{File.basename(@path)}.#{SecureRandom.hex(6)}.tmp")
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |f|
      f.write(JSON.generate(record))
      f.flush
      f.fsync
    end
    File.rename(tmp, @path)
  ensure
    File.delete(tmp) if tmp && File.exist?(tmp)
  end
end
