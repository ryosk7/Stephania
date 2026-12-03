# frozen_string_literal: true

require "openssl"
require "securerandom"

# Phone approvals (docs/AUTH.md "Approvals"). A computer (stephctl) keeps no
# credential: for each operation it makes a random token, sends only its
# SHA-256 with the scope it needs, and waits. The owner sees the request in
# Connect and approves it with Face ID; from then on the computer's token
# works for that scope only, until it expires or the computer ends it.
#
# - One request may wait at a time. A second one while another waits marks
#   both "conflict" and neither can be approved, so a request slipped in by
#   another machine on the LAN cannot ride on the owner's approval.
# - A request waits PENDING_S; an approval lasts its scope's ttl.
# - Maintenance scopes carry the maintenance code Connect computed when it
#   approved; it opens one window, then it is gone. stephania-maint still
#   checks the code, so control alone can never open a shell.
module Approvals
  TOKEN = /\At3g_[0-9a-f]{64}\z/
  PENDING_S = 120
  CLIENT = /\A[[:print:]]{1,64}\z/
  # The routes each scope may call; every scope may also read and end its
  # own approval (CURRENT).
  CURRENT = [%w[GET /api/v1/approvals/current], %w[DELETE /api/v1/approvals/current]].freeze
  MAINTENANCE = [%w[GET /api/v1/maintenance], %w[POST /api/v1/maintenance/window], %w[POST /api/v1/maintenance/certificate],
    %w[DELETE /api/v1/maintenance/window], %w[DELETE /api/v1/maintenance/certificates/:serial]].freeze
  SCOPES = {
    "status" => {ttl: 3600, routes: [%w[GET /api/v1/system/update], %w[GET /api/v1/telemetry], %w[GET /api/v1/telemetry/series],
      %w[GET /api/v1/activity]]},
    "update" => {ttl: 3600, routes: [%w[GET /api/v1/system/update], %w[POST /api/v1/system/update/check], %w[POST /api/v1/system/update]]},
    "maintenance" => {ttl: 3600, routes: MAINTENANCE},
    "maintenance_root" => {ttl: 3600, routes: MAINTENANCE}
  }.freeze
  MAINTENANCE_SCOPES = %w[maintenance maintenance_root].freeze
  STATES = %w[pending approved denied conflict].freeze

  module_function

  def actor(row) = "approval.#{row[:id]}"

  def root?(row) = row[:scope] == "maintenance_root"

  def allowed?(row, verb, route)
    return true if CURRENT.include?([verb, route])

    row[:state] == "approved" && SCOPES.fetch(row[:scope])[:routes].include?([verb, route])
  end

  # The approval a token belongs to, in any state, until it expires.
  def lookup(db, token, now)
    return nil unless token.is_a?(String) && token.match?(TOKEN)

    row = db[:approvals].where(token_sha256: OpenSSL::Digest::SHA256.hexdigest(token)).first
    row if row && row[:expires_at_unix] > now
  end

  # [:created | :conflict | :duplicate, row]
  def request(db, client:, client_addr:, scope:, token_sha256:, first_contact:, now:)
    db.transaction do
      db[:approvals].where(Sequel[:expires_at_unix] <= now).delete
      return [:duplicate, nil] if db[:approvals].where(token_sha256: token_sha256).count.positive?

      waiting = db[:approvals].where(state: "pending")
      conflict = waiting.count.positive?
      waiting.update(state: "conflict") if conflict
      row = {id: SecureRandom.hex(4), token_sha256: token_sha256, client: client, client_addr: client_addr, scope: scope, first_contact: first_contact,
             state: conflict ? "conflict" : "pending", code: nil, created_at_unix: now, expires_at_unix: now + PENDING_S}
      db[:approvals].insert(row)
      [conflict ? :conflict : :created, row]
    end
  end

  # What Connect shows: requests waiting, and conflicts it should warn about.
  def open(db, now)
    db[:approvals].where(state: %w[pending conflict]).where(Sequel[:expires_at_unix] > now).order(:created_at_unix).all
  end

  # [:ok | :not_found | :not_pending, row]
  def decide(db, id, approve:, code:, now:)
    db.transaction do
      row = db[:approvals].where(id: id).where(Sequel[:expires_at_unix] > now).first
      return [:not_found, nil] unless row
      return [:not_pending, row] unless row[:state] == "pending"

      change = approve ? {state: "approved", code: code, expires_at_unix: now + SCOPES.fetch(row[:scope])[:ttl]} : {state: "denied"}
      db[:approvals].where(id: id).update(change)
      [:ok, row.merge(change)]
    end
  end

  # The maintenance code of an approval, once.
  def take_code(db, id)
    db.transaction do
      code = db[:approvals].where(id: id).get(:code)
      db[:approvals].where(id: id).update(code: nil) if code
      code
    end
  end

  def finish(db, id) = db[:approvals].where(id: id).delete

  def public_json(row)
    {id: row[:id], client: row[:client], client_addr: row[:client_addr], scope: row[:scope], state: row[:state],
     first_contact: row[:first_contact] == true, created_at_unix: row[:created_at_unix], expires_at_unix: row[:expires_at_unix]}
  end
end
