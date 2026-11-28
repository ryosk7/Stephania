# frozen_string_literal: true

require "json"

# Revocation journal (docs/UPDATE.md, "Persistent data"): every change that
# takes access away is also appended to a JSON-lines file next to the
# control database. The file is not part of the pre-update snapshot, so
# when a rejected update trial puts the old database back, replaying the
# journal at startup takes the same access away again: a revoked camera
# credential, an ended session, a disabled or deleted user, a changed role
# or password does not come back with the snapshot.
#
# Entries (all idempotent; replay runs at every start):
#   {"t":"camera","sha256":H}             camera credential revoked
#   {"t":"session","sha256":H}            session ended (sign-out)
#   {"t":"user","id","username","created_at_unix","role","disabled",
#    "password_hash","sessions":[H...]}  user changed; those sessions ended
#   {"t":"user_deleted","id","username","created_at_unix"}
# A user is matched by id, username and creation time, so an entry never
# applies to a different account that reused an id.
#
# stephania-bootctl empties the journal when it takes a snapshot: from
# then on the snapshot already contains every earlier change. A missing path (in-memory database) disables the journal.
module Revocations
  MAX_LINE_BYTES = 4096

  class << self
    attr_reader :path

    def configure(path)
      @path = path
      @mutex = Mutex.new
    end

    def camera(row) = record({t: "camera", sha256: row[:token_sha256]})
    def session(token_sha256) = record({t: "session", sha256: token_sha256})

    # `user` is the row after the change; `sessions` the hashes it ended.
    def user(user, sessions: [])
      record({t: "user", id: user[:id], username: user[:username], created_at_unix: user[:created_at_unix],
              role: user[:role], disabled: user[:disabled], password_hash: user[:password_hash], sessions: sessions})
    end

    def user_deleted(user) = record({t: "user_deleted", id: user[:id], username: user[:username], created_at_unix: user[:created_at_unix]})

    # Appends one entry and flushes it to disk before the caller answers.
    def record(entry)
      return unless @path

      @mutex.synchronize do
        File.open(@path, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |f|
          f.write(JSON.generate(entry) + "\n")
          f.fsync
        end
      end
    end

    # Applies every entry to `db`. Returns the number of entries applied.
    def replay(db)
      return 0 unless @path && File.file?(@path)

      applied = 0
      db.transaction do
        File.foreach(@path) do |line|
          next if line.bytesize > MAX_LINE_BYTES

          entry = begin
            JSON.parse(line)
          rescue JSON::ParserError
            next # a torn last line after a power loss
          end
          applied += 1 if entry.is_a?(Hash) && apply(db, entry)
        end
      end
      applied
    end

    private

    def apply(db, e)
      case e["t"]
      when "camera" then db[:camera_credentials].where(token_sha256: e["sha256"].to_s).delete
      when "session" then db[:sessions].where(token_sha256: e["sha256"].to_s).delete
      when "user"
        users = account(db, e)
        return false unless users.count == 1 && %w[admin operator].include?(e["role"]) && e["password_hash"].is_a?(String)

        users.update(role: e["role"], disabled: e["disabled"] == true, password_hash: e["password_hash"])
        db[:sessions].where(token_sha256: Array(e["sessions"]).grep(String)).delete
      when "user_deleted" then account(db, e).delete
      else return false
      end
      true
    end

    def account(db, e) = db[:users].where(id: e["id"].to_i, username: e["username"].to_s, created_at_unix: e["created_at_unix"].to_i)
  end
end
