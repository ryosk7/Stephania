# frozen_string_literal: true

require "sinatra/base"
require "json"
require "sequel"
require "openssl"
require "securerandom"
require "tmpdir"
require "time"
require "ipaddr"
require "socket"
require_relative "lib/engine_client"
require_relative "lib/scene_validator"
require_relative "lib/event_hub"
require_relative "lib/lan_access"
require_relative "lib/audio_settings"
require_relative "lib/accounts"
require_relative "lib/asset_store"
require_relative "lib/template_validator"
require_relative "lib/output_store"
require_relative "lib/stream_intent"
require_relative "lib/body_limit"
require_relative "lib/system_update"
require_relative "lib/telemetry"
require_relative "lib/revocations"
require_relative "lib/approvals"

# Stephania management plane. Contract: contracts/openapi.yaml.
#
# Never carries media. Talks to the engine only through EngineClient
# (Unix socket IPC). Plain HTTP is loopback-only (STEPHANIA_CONTROL_TOKEN).
# The LAN is served only over TLS with the device-CA certificate
# (crate::pki) and accepts only owner-issued tokens enrolled over
# authenticated BLE (crate::management_tokens); see LanAccess.
class Control < Sinatra::Base
  MAX_BODY_BYTES = 65_536
  MAX_REVISIONS_KEPT = 50
  MIGRATIONS = File.expand_path("db/migrations", __dir__)
  ID = /\A[a-zA-Z0-9_-]{1,64}\z/
  ALLOWED_HOSTS = %w[localhost 127.0.0.1].freeze
  CAMERA_ROUTES = [%w[POST /api/v1/cameras/session/offer], %w[GET /api/v1/cameras/session], %w[DELETE /api/v1/cameras/session]].freeze
  MAX_CAMERA_TTL = 86_400
  MAX_CAMERA_CREDENTIALS = 8
  LOGIN_ROUTE = %w[POST /api/v1/auth/session].freeze
  # A computer asks for an approval without credentials (docs/AUTH.md "Approvals").
  APPROVAL_REQUEST_ROUTE = %w[POST /api/v1/approvals].freeze
  # Operator role (docs/AUTH.md): run the show, change nothing structural.
  # Reads are allowed except accounts and credentials.
  OPERATOR_WRITES = [%w[POST /api/v1/stream/start], %w[POST /api/v1/stream/stop], %w[POST /api/v1/program/transition],
    %w[PUT /api/v1/audio], %w[DELETE /api/v1/auth/session], %w[PUT /api/v1/auth/password]].freeze
  ADMIN_ONLY_READS = %r{\A/api/v1/(users|credentials|maintenance|activity|approvals)(/|\z)}
  MAX_SCENES = 128
  # Puma sets HTTPS for requests that arrived on its ssl_bind listener (a
  # header cannot set it: headers arrive as HTTP_*).
  TLS_LISTENER = %w[on https].freeze

  # Engine IPC error code -> HTTP status. Unknown codes are a contract
  # violation by the engine and surface as 502.
  ENGINE_STATUS = {
    "engine_start_failed" => 503,
    "busy" => 503,
    "invalid_scene" => 422,
    "not_implemented" => 501,
    "program_inactive" => 409,
    "program_timeout" => 503,
    "request_too_large" => 413
  }.freeze

  set :bind, "127.0.0.1"
  set :public_folder, ENV.fetch("STEPHANIA_STUDIO_DIST", File.expand_path("../../apps/studio/dist", __dir__))
  set :show_exceptions, false
  set :raise_errors, false
  set :dump_errors, false
  set :logging, false
  set :host_authorization, {permitted_hosts: []} if Sinatra::VERSION.to_i >= 4

  # There is no reverse proxy in front of control. Forwarded and
  # X-Forwarded-* headers are client-controlled, so they never change the
  # host, scheme or client address Rack reports.
  Rack::Request.forwarded_priority = []
  Rack::Request.x_forwarded_proto_priority = []
  Rack::Request.ip_filter = ->(_ip) { false }

  # Per-route body limits and multipart refusal before Sinatra parses
  # anything (dispatch! parses form bodies before any filter runs).
  use BodyLimit, default: MAX_BODY_BYTES, routes: {%w[POST /api/v1/assets] => AssetStore::MAX_BYTES}

  # Dependencies are plain class attributes, not Sinatra settings: `set`
  # treats any Proc value as a lazily evaluated getter and calls it with no
  # arguments, which is what turned the injected engine adapter into an
  # HTTP 500 in the first foundation CI run.
  class << self
    attr_accessor :db, :token, :engine, :events, :poller, :levels, :lan, :phone, :maint, :assets_dir
    attr_accessor :system_update, :telemetry, :sampler
    attr_writer :throttle, :login_gate
    # Stream destination (OutputStore); see the /api/v1/output routes.
    attr_accessor :stream_output
    # Whether the operator wants to be live (StreamIntent), for resuming
    # after an engine restart.
    attr_accessor :stream_intent

    def throttle = (@throttle ||= Accounts::Throttle.new)
    def login_gate = (@login_gate ||= Accounts::LoginGate.new)

    # Files kept next to the database but outside it, so that restoring a
    # pre-update snapshot of the database leaves them alone (docs/UPDATE.md).
    def beside_db(path, name) = (path == ":memory:" ? nil : File.join(File.dirname(path), name))

    def configure_storage(path)
      database = Sequel.sqlite(path, max_connections: 1, timeout: 1000)
      database.run("PRAGMA foreign_keys = ON")
      database.run("PRAGMA journal_mode = WAL") unless path == ":memory:"
      Sequel.extension :migration
      Sequel::Migrator.run(database, MIGRATIONS)
      Revocations.configure(beside_db(path, "revocations.jsonl"))
      Revocations.replay(database)
      self.stream_intent = StreamIntent.new(beside_db(path, "stream-intent.json"))
      self.db = database
      @engine_instance = nil
    end

    # Restart reconciliation: remember the last engine instance seen and
    # report whether it changed. Thread-safe under multi-threaded Puma.
    def observe_engine_instance(instance_id)
      @engine_mutex ||= Mutex.new
      @engine_mutex.synchronize do
        previous = @engine_instance
        @engine_instance = instance_id
        !previous.nil? && previous != instance_id
      end
    end

    def configure_from_env(env = ENV)
      self.token = env["STEPHANIA_CONTROL_TOKEN"]
      self.lan = LanAccess.new(pki_dir: env["STEPHANIA_PKI_DIR"], tokens_file: env["STEPHANIA_CONTROL_TOKENS_FILE"],
        revoked_file: beside_db(env.fetch("STEPHANIA_CONTROL_DB", ":memory:"), "lan-token-revocations.json"))
      self.engine = EngineClient.new(socket_path: env.fetch("STEPHANIA_ENGINE_SOCKET", EngineClient::DEFAULT_SOCKET))
      # stephania-phone speaks the same framing (docs/PHONE.md); answers wait for
      # ICE gathering, hence the longer timeout.
      self.phone = EngineClient.new(socket_path: env.fetch("STEPHANIA_PHONE_SOCKET", "/run/stephania-phone/phone.sock"), timeout: 8.0)
      # stephania-maint (docs/MAINTENANCE.md), same framing. Starting sshd
      # happens inside window.open, hence the longer timeout.
      self.maint = EngineClient.new(socket_path: env.fetch("STEPHANIA_MAINT_SOCKET", "/run/stephania-maint/maint.sock"), timeout: 15.0, max_connections: 2)
      self.system_update = SystemUpdate.from_env(env)
      self.assets_dir = env.fetch("STEPHANIA_ASSETS_DIR") { File.join(Dir.tmpdir, "stephania-assets-#{Process.pid}") }
      configure_storage(env.fetch("STEPHANIA_CONTROL_DB", ":memory:"))
      self.stream_output = OutputStore.new(OutputStore.path_from_env(env))
      configure_events(interval: Float(env.fetch("STEPHANIA_CONTROL_POLL_SECONDS", "1.0")))
      configure_telemetry(beside_db(env.fetch("STEPHANIA_CONTROL_DB", ":memory:"), "telemetry.db"))
      self.sampler = Telemetry::Sampler.new(Telemetry::Probe.new(data_path: env.fetch("STEPHANIA_DATA_PATH", "/data")), telemetry).start unless env["STEPHANIA_TELEMETRY"] == "off"
    end

    # Metrics and the activity log (lib/telemetry.rb). The activity log
    # follows the event hub, so call this after configure_events.
    def configure_telemetry(path)
      self.telemetry = Telemetry::Store.new(path)
      store = telemetry
      events.on_publish do |event, data|
        store.record(Time.now.to_i, event, data) unless Telemetry::NOT_ACTIVITY.include?(event)
      end
    end

    # The poller reads `Control.engine` on every tick, so tests that swap
    # the engine adapter are observed without restarting it.
    def configure_events(interval: 1.0)
      poller&.stop
      events&.close_all
      self.events = EventHub.new
      self.poller = EventHub::EnginePoller.new(events, -> { Control.engine }, interval: interval,
        on_connected: ->(status) { Control.engine_appeared(status) },
        on_status: ->(status, polled_at) { Control.stream_intent&.ended_by?(status, polled_at) })
      levels&.stop
      self.levels = EventHub::LevelPoller.new(events, -> { Control.engine })
    end

    # An engine appeared or restarted: re-apply what it does not persist.
    # Audio first, so a resumed stream starts with the stored mix.
    def engine_appeared(status)
      begin
        apply_audio
      rescue EngineClient::Unavailable, EngineClient::RemoteError => e
        warn "control: audio not re-applied: #{e.class}: #{e.message}"
      end
      resume_stream(status)
    end

    # Restart reconciliation (docs/IPC.md): re-issues stream.start with the
    # stored destination when the operator still wants to be live and a new
    # engine instance came up idle (StreamIntent decides). Returns :resumed,
    # :give_up or nil.
    def resume_stream(status)
      intent = stream_intent
      return nil unless intent

      case intent.resume_for(status)
      when :give_up
        warn "control: not resuming the stream (too many engine restarts, or the device rebooted)"
        events&.publish("stream.resume_abandoned", {})
        :give_up
      when :resume
        output = stream_output&.output_url
        engine.call("stream.start", output && {output: output})
        intent.resumed!(status["instance_id"])
        warn "control: resumed the stream after an engine restart"
        events&.publish("stream.resumed", {})
        :resumed
      end
    rescue EngineClient::RemoteError => e
      # The engine refused (e.g. no destination): the operator starts again.
      intent.stopped!
      warn "control: could not resume the stream: #{e.code}"
      events&.publish("stream.resume_abandoned", {})
      :give_up
    rescue EngineClient::Unavailable
      nil # retried when the engine appears again
    end

    # Pushes the stored audio configuration to the engine (which does not
    # persist it). Returns the engine's audio.status, or nil if nothing is
    # stored. Raises EngineClient errors to the caller.
    def apply_audio
      params = AudioSettings.params(AudioSettings.load(db))
      params && engine.call("audio.configure", params)
    end
  end

  configure { configure_from_env }

  helpers do
    def request_id
      @request_id ||= SecureRandom.hex(8)
    end

    def json_reply(value, code = 200)
      status code
      JSON.generate(value)
    end

    # Consistent error envelope: {"error":{"code","message","request_id"}}.
    def fail_with(code, error, message)
      halt code, {"Content-Type" => "application/json"},
        JSON.generate(error: {code: error, message: message, request_id: request_id})
    end

    def read_json
      fail_with 413, "body_too_large", "request body exceeds #{MAX_BODY_BYTES} bytes" if request.content_length.to_i > MAX_BODY_BYTES
      raw = request.body.read(MAX_BODY_BYTES + 1).to_s
      fail_with 413, "body_too_large", "request body exceeds #{MAX_BODY_BYTES} bytes" if raw.bytesize > MAX_BODY_BYTES
      JSON.parse(raw)
    rescue JSON::ParserError
      fail_with 400, "invalid_json", "request body is not valid JSON"
    end

    def engine_call(method, params = nil)
      settings.engine.call(method, params, request_id: request_id)
    rescue EngineClient::RemoteError => e
      fail_with ENGINE_STATUS.fetch(e.code, 502), e.code, e.message
    rescue EngineClient::Unavailable => e
      fail_with 503, "engine_unavailable", "media engine is not reachable (#{e.message})"
    end

    CAMERA_TOKEN = /\At3c_[0-9a-f]{64}\z/

    # Valid, unexpired camera credential row for a presented token, or nil.
    def camera_credential(supplied)
      return nil unless supplied.match?(CAMERA_TOKEN)

      row = settings.db[:camera_credentials].where(token_sha256: OpenSSL::Digest::SHA256.hexdigest(supplied)).first
      row if row && row[:expires_at_unix] > Time.now.to_i
    end

    def camera_credential_live?(id)
      settings.db[:camera_credentials].where(id: id).where(Sequel[:expires_at_unix] > Time.now.to_i).count.positive?
    end

    def credential_json(row)
      {id: row[:id], label: row[:label], created_at_unix: row[:created_at_unix], expires_at_unix: row[:expires_at_unix]}
    end

    # stephania-phone answers "forbidden" when a camera credential tries to
    # take over or end a session another principal opened.
    PHONE_STATUS = {"busy" => 409, "invalid_offer" => 422, "invalid_params" => 422, "forbidden" => 403}.freeze

    def phone_call(method, params = nil)
      settings.phone.call(method, params, request_id: request_id)
    rescue EngineClient::RemoteError => e
      fail_with PHONE_STATUS.fetch(e.code, 502), e.code == "forbidden" ? "forbidden_role" : e.code, e.message
    rescue EngineClient::Unavailable
      fail_with 503, "phone_unavailable", "phone media service is not reachable"
    end

    # Ends the phone session if (and only if) camera credential `id` opened
    # it. stephania-phone keeps the opener, so this works after a control
    # restart too; a session of anyone else is left alone.
    def close_camera_session(id)
      settings.phone.call("session.close", {owner: id}, request_id: request_id)
    rescue EngineClient::Unavailable, EngineClient::RemoteError
      nil # forbidden: not that credential's session; unavailable: no session
    end

    # Enrolled owner tokens for the admin API; 503 when tokens.json is not
    # configured or not readable.
    def lan_tokens!
      settings.lan&.tokens || fail_with(503, "lan_tokens_unavailable", "enrolled tokens are not readable on this device")
    end

    def lan_token_json(entry)
      {id: entry["id"], created_unix: entry["created_unix"], current: !@lan_token.nil? && entry["sha256"] == @lan_token["sha256"]}
    end

    def revoke_lan_tokens(entries)
      return if entries.empty?

      settings.lan.revoke(entries.map { |t| t["sha256"] })
      # Streams opened with them end now, not at the next heartbeat check.
      principals = entries.map { |t| "token:#{t["sha256"]}" }
      settings.events.close_where { |sub| principals.include?(sub.principal) }
    rescue ArgumentError, IOError, SystemCallError => e
      fail_with 503, "lan_tokens_unavailable", "could not revoke: #{e.message}"
    end

    # stephania-maint error code -> HTTP status. "internal" (e.g. sshd did
    # not start) is the device's fault, not the request's.
    MAINT_STATUS = {"invalid_code" => 401, "code_throttled" => 429, "window_open" => 409, "window_closed" => 409,
                    "not_window_opener" => 403, "certificate_not_found" => 404, "invalid_params" => 422, "internal" => 503}.freeze

    def start_system_update(mode)
      updates = settings.system_update
      if updates.active?
        fail_with 409, "update_in_progress", "an update check or install is already running"
      end
      unless updates.start(mode)
        fail_with 503, "update_unavailable", "the device could not start the update service"
      end
      settings.events.publish(mode == "install" ? "system.update_started" : "system.update_check_started", {actor: maint_actor_or_owner})
      json_reply(updates.status, 202)
    end

    def decide_approval(id, approve:, code:)
      result, row = Approvals.decide(settings.db, id, approve: approve, code: code, now: Time.now.to_i)
      fail_with 404, "not_found", "no such request, or it expired" if result == :not_found
      fail_with 409, "not_pending", "this request is #{row[:state]}" if result == :not_pending
      settings.events.publish(approve ? "approval.approved" : "approval.denied",
        {id: row[:id], client: row[:client], scope: row[:scope], actor: maint_actor_or_owner})
      json_reply(Approvals.public_json(row))
    end

    def maint_call(method, params)
      settings.maint.call(method, params, request_id: request_id)
    rescue EngineClient::RemoteError => e
      retry_after = e.error["retry_after"]
      headers "Retry-After" => retry_after.to_s if e.code == "code_throttled" && retry_after.is_a?(Integer)
      code = e.code == "internal" ? "maintenance_failed" : e.code
      fail_with MAINT_STATUS.fetch(e.code, 502), code, e.message
    rescue EngineClient::Unavailable
      fail_with 503, "maintenance_unavailable", "maintenance service is not reachable"
    end

    # Who asked, for the device's audit log: the account name, or "owner"
    # for an enrolled owner token (and the loopback bootstrap token). An
    # account with a reserved name (created before names were reserved)
    # would be indistinguishable from those, so it gets no maintenance.
    def maint_actor
      return Approvals.actor(@approval) if @approval

      name = @principal[:username]
      return "owner" unless name
      if Accounts.reserved_username?(name)
        fail_with 409, "reserved_username", "account name #{name} is reserved; use another account for maintenance"
      end
      name
    end

    # An account was disabled, deleted or changed: end the maintenance
    # window it opened (stopping sshd ends its sessions). Best effort, so
    # account management works while stephania-maint is down.
    def end_maintenance_for(user)
      closed = settings.maint.call("window.close", {actor: maint_actor_or_owner, opener: user[:username]}, request_id: request_id)
      settings.events.publish("maintenance.window_closed", {actor: maint_actor_or_owner}) if closed["closed"]
    rescue EngineClient::RemoteError, EngineClient::Unavailable
      nil
    end

    def maint_actor_or_owner = @approval ? Approvals.actor(@approval) : (@principal[:username] || "owner")

    # The TCP peer itself, never X-Forwarded-For: certificates are bound to
    # this address (source-address), and there is no proxy in front.
    def client_addr = request.env["REMOTE_ADDR"].to_s

    def tls_listener? = TLS_LISTENER.include?(request.env["HTTPS"])

    # The plain-HTTP listener (bound to 127.0.0.1) with a loopback TCP peer.
    # Decided from the connection only, never from Host or X-Forwarded-*.
    def loopback_request?
      !tls_listener? && IPAddr.new(client_addr).loopback?
    rescue IPAddr::Error
      false
    end

    # The route pattern the router will dispatch this request to (e.g.
    # "/api/v1/users/:id"), or nil. Authorization decides on this, never on
    # the raw PATH_INFO: Mustermann also matches percent-encoded characters,
    # so "/api/v1/%75sers" is routed to "/api/v1/users". Mirrors
    # Sinatra::Base#route! / #process_route.
    def matched_route
      return @matched_route if defined?(@matched_route)

      path = request.path_info
      path = "/" if path.empty? && !settings.empty_path_info?
      path = path[0..-2] if !settings.strict_paths? && path != "/" && path.end_with?("/")
      route = Array(settings.routes[request.request_method]).find do |pattern, _conditions, _block|
        pattern.params(path)
      rescue ArgumentError, Mustermann::Error
        false
      end
      @matched_route = route && route[0].to_s
    end

    def route?(verb, path) = request.request_method == verb && matched_route == path

    def bearer_token
      header = request.env.fetch("HTTP_AUTHORIZATION", "")
      header.delete_prefix("Bearer ") if header.start_with?("Bearer ")
    end

    # Event streams: which credential holds the stream (EventHub limits).
    def stream_principal
      return "session:#{@session[:token_sha256]}" if @session

      "token:#{OpenSSL::Digest::SHA256.hexdigest(bearer_token.to_s)}"
    end

    # Re-validates the stream's credential on every heartbeat. Enrolled
    # tokens are revoked by rewriting tokens.json, sessions expire or end
    # with the account; the bootstrap token never changes while running.
    def stream_check
      db = settings.db
      if @session
        digest = @session[:token_sha256]
        -> { Accounts.session_live?(db, digest) }
      elsif !@bootstrap
        lan = settings.lan
        token = bearer_token
        -> { lan&.issued_token?(token) == true }
      end
    end

    # A client that vanished without FIN/RST would hold its stream until TCP
    # gives up (~15 min); keepalives are unacknowledged data, so
    # TCP_USER_TIMEOUT drops it within a minute and frees the slot.
    def reap_dead_peer
      socket = request.env["puma.socket"]
      socket = socket.to_io if socket.respond_to?(:to_io)
      return unless socket.respond_to?(:setsockopt) && defined?(Socket::TCP_USER_TIMEOUT)

      socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_USER_TIMEOUT, 45_000)
    rescue SystemCallError, IOError
      nil
    end

    def scene_row(id)
      fail_with 400, "invalid_id", "scene id must match #{ID.source}" unless id.match?(ID)
      settings.db[:scenes].where(id: id).first
    end

    # Lowercase slug of `base` that is not taken yet ("name", "name-2", ...).
    def unique_scene_id(base)
      slug = base.to_s.downcase.gsub(/[^a-z0-9_-]+/, "-").gsub(/\A-+|-+\z/, "")[0, 48]
      slug = "scene" if slug.empty?
      taken = settings.db[:scenes].where(Sequel.like(:id, "#{slug}%")).select_map(:id)
      return slug unless taken.include?(slug)

      (2..).each { |n| return "#{slug}-#{n}" unless taken.include?("#{slug}-#{n}") }
    end

    # Scenes may only reference uploaded assets.
    def check_assets!(document)
      ids = AssetStore.referenced(document)
      return if ids.empty?

      known = settings.db[:assets].where(id: ids).select_map(:id)
      missing = ids - known
      fail_with 422, "unknown_asset", "no such asset: #{missing.join(", ")}" unless missing.empty?
    end

    def create_scene(base, document)
      if (violation = SceneValidator.validate(document))
        fail_with 422, "invalid_scene", violation.join(": ")
      end
      check_assets!(document)
      db = settings.db
      raw = JSON.generate(document)
      id = nil
      full = db.transaction(mode: :immediate) do
        next true if db[:scenes].count >= MAX_SCENES

        id = unique_scene_id(base)
        db[:scenes].insert(id: id, revision: 1, document: raw)
        db[:scene_revisions].insert(scene_id: id, revision: 1, document: raw, created_at_unix: Time.now.to_i)
        false
      end
      fail_with 409, "too_many_scenes", "at most #{MAX_SCENES} scenes" if full
      settings.events.publish("scene.updated", {id: id, revision: 1})
      {id: id, revision: 1, document: document}
    end

    def template_json(row)
      {id: row[:id], name: row[:name], width: row[:width], height: row[:height], svg: row[:svg], vars: JSON.parse(row[:vars])}
    end

    def asset_json(row)
      {id: row[:id], name: row[:name], width: row[:width], height: row[:height], bytes: row[:bytes], created_at_unix: row[:created_at_unix]}
    end

    def scene_json(row)
      {id: row[:id], revision: row[:revision], document: JSON.parse(row[:document])}
    end
  end

  before do
    # Date: Connect computes maintenance codes on the device's clock, which
    # may be off (no RTC battery, no internet), from this header.
    headers "Cache-Control" => "no-store", "X-Content-Type-Options" => "nosniff",
      "X-Request-Id" => request_id, "Date" => Time.now.httpdate,
      "Content-Security-Policy" => "default-src 'self'; img-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'"
    @lan_request = !loopback_request?
    if @lan_request
      # Everything but the loopback listener is LAN: TLS only, and only for
      # the names/addresses in the device certificate (DNS-rebinding defence).
      fail_with 403, "forbidden_host", "LAN access requires TLS to a certified device name" unless tls_listener? && settings.lan&.lan_host?(request.host)
      headers "Strict-Transport-Security" => "max-age=31536000"
    elsif !ALLOWED_HOSTS.include?(request.host)
      fail_with 403, "forbidden_host", "loopback access requires Host localhost or 127.0.0.1"
    end
    origin = request.env["HTTP_ORIGIN"]
    fail_with 403, "forbidden_origin", "cross-origin requests are not allowed" if origin && origin != "#{request.scheme}://#{request.host_with_port}"
  end

  before "/api/*" do
    content_type :json
    # Login and asking for an approval are the unauthenticated API calls
    # (host/origin checks above still apply, so on the LAN they are TLS-only).
    next if route?(*LOGIN_ROUTE) || route?(*APPROVAL_REQUEST_ROUTE)

    token = settings.token
    env_token = token.is_a?(String) && token.bytesize >= 32
    unless env_token || settings.lan&.configured?
      fail_with 503, "not_configured", "STEPHANIA_CONTROL_TOKEN must be at least 32 bytes"
    end
    header = request.env.fetch("HTTP_AUTHORIZATION", "")
    supplied = header.delete_prefix("Bearer ")
    bearer = header.start_with?("Bearer ")
    # The bootstrap token is accepted only on the loopback listener; the LAN
    # (the TLS listener, whatever Host it names) accepts only tokens the
    # owner enrolled over BLE (revoked one by one by an admin, or all by a
    # factory reset).
    local = !@lan_request && bearer && env_token && supplied.bytesize == token.bytesize &&
      OpenSSL.fixed_length_secure_compare(supplied, token)
    @bootstrap = local
    @lan_token = (!local && bearer && settings.lan&.issued_token(supplied)) || nil
    owner = local || @lan_token
    @camera = !owner && bearer && camera_credential(supplied)
    @approval = (!owner && !@camera && bearer && Approvals.lookup(settings.db, supplied, Time.now.to_i)) || nil
    if owner
      @principal = {kind: "owner", role: "admin"}
    elsif @approval
      @principal = {kind: "approval", role: "approval"}
    elsif !bearer && (found = Accounts.lookup_session(settings.db, request.cookies[Accounts::COOKIE]))
      session, user = found
      # Cookie sessions need the CSRF token on every state-changing call,
      # in addition to the strict Origin check and SameSite=Strict.
      unless %w[GET HEAD].include?(request.request_method)
        csrf = request.env.fetch("HTTP_X_CSRF_TOKEN", "")
        unless csrf.bytesize == session[:csrf_token].bytesize && OpenSSL.fixed_length_secure_compare(csrf, session[:csrf_token])
          fail_with 403, "csrf_failed", "missing or invalid X-CSRF-Token"
        end
      end
      @session = session
      @principal = {kind: "user", role: user[:role], user_id: user[:id], username: user[:username]}
    end
    fail_with 401, "unauthorized", "missing or invalid credentials" unless @principal || @camera
    # Camera role: media session only (§26).
    if @camera && CAMERA_ROUTES.none? { |verb, path| route?(verb, path) }
      fail_with 403, "forbidden_role", "camera credentials only allow the camera session"
    end
    # Approval role: its scope's routes once approved; before that only its
    # own state.
    if @approval && !Approvals.allowed?(@approval, request.request_method, matched_route.to_s)
      fail_with 403, "forbidden_role", @approval[:state] == "approved" ? "this approval does not cover this operation" : "not approved"
    end
    if @principal && @principal[:role] == "operator"
      allowed = if %w[GET HEAD].include?(request.request_method)
        !matched_route.to_s.match?(ADMIN_ONLY_READS)
      else
        OPERATOR_WRITES.any? { |verb, path| route?(verb, path) }
      end
      fail_with 403, "forbidden_role", "operators cannot do this" unless allowed
    end
  end

  get "/api/v1/capabilities" do
    engine = begin
      settings.engine.call("engine.capabilities", nil, request_id: request_id)
    rescue EngineClient::Unavailable, EngineClient::RemoteError
      {}
    end
    json_reply({scene_drafts: true, program_apply: engine["program_apply"] == true, phone_camera: true,
                audio_mixer: true, accounts: true, engine_reachable: !engine.empty?})
  end

  # --- Accounts and sessions (docs/AUTH.md) -------------------------------

  post "/api/v1/auth/session" do
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[password username] && input["username"].is_a?(String) && input["password"].is_a?(String)
      fail_with 422, "invalid_request", "body must be {username, password}"
    end
    name = input["username"].downcase
    valid_name = name.match?(Accounts::USERNAME)
    # Keyed on the TCP peer (never X-Forwarded-For: there is no proxy) and,
    # for well-formed names only, on the username, so keys stay short.
    keys = ["ip:#{client_addr}"]
    keys << "user:#{name}" if valid_name
    if (wait = settings.throttle.wait(keys)).positive?
      headers "Retry-After" => wait.to_s
      fail_with 429, "login_throttled", "too many failed logins; retry in #{wait} s"
    end
    # scrypt holds the GVL for its whole run: bound how much of it logins
    # can demand, so a flood cannot stall the rest of the control plane.
    unless settings.login_gate.enter
      headers "Retry-After" => "1"
      fail_with 429, "login_busy", "too many sign-ins in progress; retry in 1 s"
    end
    begin
      user = valid_name ? settings.db[:users].where(username: name).first : nil
      # Same scrypt work whether or not the user exists.
      ok = Accounts.verify_password(input["password"], user ? user[:password_hash] : Accounts::DUMMY_HASH) && user && !user[:disabled]
    ensure
      settings.login_gate.leave
    end
    unless ok
      settings.throttle.failure(keys)
      fail_with 401, "invalid_login", "unknown user or wrong password"
    end
    settings.throttle.success(keys)
    value, session = Accounts.create_session(settings.db, user[:id])
    response.set_cookie(Accounts::COOKIE, value: value, path: "/api/", httponly: true, secure: request.ssl?,
      same_site: :strict, expires: Time.at(session[:expires_at_unix]))
    json_reply({user: Accounts.user_json(user), csrf_token: session[:csrf_token], expires_at_unix: session[:expires_at_unix]}, 201)
  end

  delete "/api/v1/auth/session" do
    if @session
      settings.db[:sessions].where(token_sha256: @session[:token_sha256]).delete
      Revocations.session(@session[:token_sha256])
      settings.events.close_where { |sub| sub.session == @session[:token_sha256] }
    end
    response.delete_cookie(Accounts::COOKIE, path: "/api/", httponly: true, secure: request.ssl?, same_site: :strict)
    status 204
    ""
  end

  get "/api/v1/auth/me" do
    fail_with 403, "forbidden_role", "camera credentials have no account" unless @principal
    me = {kind: @principal[:kind], role: @principal[:role]}
    if @session
      me[:username] = @principal[:username]
      me[:user_id] = @principal[:user_id]
      me[:csrf_token] = @session[:csrf_token]
      me[:expires_at_unix] = @session[:expires_at_unix]
    end
    json_reply(me)
  end

  put "/api/v1/auth/password" do
    fail_with 422, "invalid_request", "only signed-in users have a password" unless @session
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[current_password new_password]
      fail_with 422, "invalid_request", "body must be {current_password, new_password}"
    end
    user = settings.db[:users].where(id: @principal[:user_id]).first
    fail_with 403, "invalid_login", "current password is wrong" unless Accounts.verify_password(input["current_password"], user[:password_hash])
    if (problem = Accounts.password_problem(input["new_password"]))
      fail_with 422, "weak_password", problem
    end
    db = settings.db
    ended = nil
    db.transaction do
      db[:users].where(id: user[:id]).update(password_hash: Accounts.hash_password(input["new_password"]))
      # Every other session of this user ends.
      others = db[:sessions].where(user_id: user[:id]).exclude(token_sha256: @session[:token_sha256])
      ended = others.select_map(:token_sha256)
      others.delete
    end
    Revocations.user(db[:users].where(id: user[:id]).first, sessions: ended)
    settings.events.close_where { |sub| sub.user_id == user[:id] && sub.session != @session[:token_sha256] }
    status 204
    ""
  end

  get "/api/v1/users" do
    json_reply(settings.db[:users].order(:id).all.map { |r| Accounts.user_json(r) })
  end

  post "/api/v1/users" do
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[password role username] && input["username"].is_a?(String) &&
        input["username"].match?(Accounts::USERNAME) && Accounts::ROLES.include?(input["role"])
      fail_with 422, "invalid_request", "body must be {username (#{Accounts::USERNAME.source}), password, role (admin|operator)}"
    end
    if (problem = Accounts.password_problem(input["password"]))
      fail_with 422, "weak_password", problem
    end
    db = settings.db
    fail_with 422, "reserved_username", "username #{input["username"]} is reserved" if Accounts.reserved_username?(input["username"])
    fail_with 409, "user_exists", "username is taken" if db[:users].where(username: input["username"]).count.positive?
    id = db[:users].insert(username: input["username"], password_hash: Accounts.hash_password(input["password"]),
      role: input["role"], disabled: false, created_at_unix: Time.now.to_i)
    json_reply(Accounts.user_json(db[:users].where(id: id).first), 201)
  end

  patch "/api/v1/users/:id" do
    id = Integer(params[:id], exception: false)
    db = settings.db
    user = id && db[:users].where(id: id).first
    fail_with 404, "not_found", "no such user" unless user
    input = read_json
    unless input.is_a?(Hash) && !input.empty? && (input.keys - %w[role disabled password]).empty? &&
        (input["role"].nil? || Accounts::ROLES.include?(input["role"])) &&
        (input["disabled"].nil? || [true, false].include?(input["disabled"]))
      fail_with 422, "invalid_request", "body may contain role, disabled, password"
    end
    if input.key?("password") && (problem = Accounts.password_problem(input["password"]))
      fail_with 422, "weak_password", problem
    end
    demoting = user[:role] == "admin" && !user[:disabled] && ((input["role"] && input["role"] != "admin") || input["disabled"] == true)
    fail_with 409, "last_admin", "at least one enabled admin must remain" if demoting && Accounts.admins_remaining(db, user[:id]).zero?
    changes = {}
    changes[:role] = input["role"] if input["role"]
    changes[:disabled] = input["disabled"] unless input["disabled"].nil?
    changes[:password_hash] = Accounts.hash_password(input["password"]) if input["password"]
    ended = nil
    db.transaction do
      db[:users].where(id: user[:id]).update(changes)
      # A changed password, role or disabled account ends existing sessions.
      ended = db[:sessions].where(user_id: user[:id]).select_map(:token_sha256)
      db[:sessions].where(user_id: user[:id]).delete
    end
    updated = db[:users].where(id: user[:id]).first
    Revocations.user(updated, sessions: ended)
    settings.events.close_where { |sub| sub.user_id == user[:id] }
    end_maintenance_for(user)
    json_reply(Accounts.user_json(updated))
  end

  delete "/api/v1/users/:id" do
    id = Integer(params[:id], exception: false)
    db = settings.db
    user = id && db[:users].where(id: id).first
    fail_with 404, "not_found", "no such user" unless user
    if user[:role] == "admin" && !user[:disabled] && Accounts.admins_remaining(db, user[:id]).zero?
      fail_with 409, "last_admin", "at least one enabled admin must remain"
    end
    db[:users].where(id: user[:id]).delete
    Revocations.user_deleted(user)
    settings.events.close_where { |sub| sub.user_id == user[:id] }
    end_maintenance_for(user)
    status 204
    ""
  end

  get "/api/v1/status" do
    result = engine_call("engine.status")
    restarted = Control.observe_engine_instance(result["instance_id"])
    json_reply(result.merge("engine_restarted" => restarted))
  end

  # Server-Sent Events (text/event-stream). First event is `snapshot`
  # ({engine, scenes}); then engine.connected / engine.unavailable /
  # engine.restarted / stream.state_changed / program.changed /
  # scene.updated / scene.deleted, plus comment keepalives. Bounded to
  # EventHub::MAX_CLIENTS concurrent streams (429 beyond), with per-session,
  # per-token and per-account limits (EventHub). A stream ends when its
  # credential stops being valid (revoked token, expired session).
  get "/api/v1/events" do
    hub = settings.events
    settings.poller.start
    settings.levels.start
    snapshot = {engine: settings.poller.last, scenes: settings.db[:scenes].order(:id).select(:id, :revision).all}
    sub = hub.subscribe(user_id: @principal&.dig(:user_id), session: @session&.dig(:token_sha256),
      principal: stream_principal, admin: @principal&.dig(:role) == "admin", check: stream_check)
    fail_with 429, "too_many_streams", "event stream limit reached (#{EventHub::MAX_CLIENTS} in total)" unless sub
    # The poller runs from start-up, so it announced an absent engine before
    # this stream existed: tell this stream too.
    sub.queue.push(EventHub.frame("engine.unavailable", {})) if settings.poller.polled? && settings.poller.last.nil?
    reap_dead_peer
    headers "Content-Type" => "text/event-stream", "X-Accel-Buffering" => "no"
    halt 200, EventHub::Stream.new(hub, sub, snapshot)
  end

  get "/api/v1/engine/capabilities" do
    json_reply(engine_call("engine.capabilities"))
  end

  post "/api/v1/stream/start" do
    # The stored destination travels only over the engine socket; without
    # one the engine falls back to STEPHANIA_OUTPUT (development).
    output = settings.stream_output.output_url
    result = engine_call("stream.start", output && {output: output})
    # Remember that the operator wants to be live, and on which engine
    # instance, so a restarted engine is put back on air (StreamIntent).
    instance = begin
      settings.engine.call("engine.status", nil, request_id: request_id)["instance_id"]
    rescue EngineClient::Unavailable, EngineClient::RemoteError
      nil
    end
    settings.stream_intent&.live!(instance)
    json_reply(result, 202)
  end

  # --- Stream destination (docs/AUTH.md) -----------------------------------
  # Admins set, replace or clear the RTMPS URL and stream key; the key is
  # never returned (admins see its last 4 characters, operators only
  # whether one is configured). Applies at the next stream start.

  get "/api/v1/output" do
    json_reply(settings.stream_output.public_json(admin: @principal[:role] == "admin"))
  end

  put "/api/v1/output" do
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[stream_key url] && input["url"].is_a?(String) && input["stream_key"].is_a?(String)
      fail_with 422, "invalid_request", "body must be {url, stream_key}"
    end
    begin
      settings.stream_output.save(input["url"].strip, input["stream_key"].strip)
    rescue OutputStore::Invalid => e
      fail_with 422, "invalid_output", e.message
    rescue SystemCallError
      fail_with 503, "storage_failed", "could not store the stream output"
    end
    settings.events.publish("output.changed", {configured: true})
    json_reply(settings.stream_output.public_json(admin: true))
  end

  delete "/api/v1/output" do
    begin
      settings.stream_output.clear
    rescue SystemCallError
      fail_with 503, "storage_failed", "could not remove the stream output"
    end
    settings.events.publish("output.changed", {configured: false})
    status 204
    ""
  end

  post "/api/v1/stream/stop" do
    # The operator's stop holds even if the engine cannot be reached now.
    settings.stream_intent&.stopped!
    json_reply(engine_call("stream.stop"))
  end

  # Documents are stored as validated JSON and spliced in unparsed, so the
  # listing costs about the size of the stored documents, not a Ruby object
  # tree per scene (at most MAX_SCENES of at most MAX_BODY_BYTES each).
  get "/api/v1/scenes" do
    out = +"["
    settings.db[:scenes].order(:id).each_with_index do |row, i|
      out << "," unless i.zero?
      out << %({"id":#{JSON.generate(row[:id])},"revision":#{Integer(row[:revision])},"document":#{row[:document]}})
    end
    out << "]"
  end

  get "/api/v1/scenes/:id" do
    row = scene_row(params[:id])
    fail_with 404, "not_found", "scene does not exist" unless row
    json_reply(scene_json(row))
  end

  get "/api/v1/scenes/:id/revisions" do
    row = scene_row(params[:id])
    fail_with 404, "not_found", "scene does not exist" unless row
    revisions = settings.db[:scene_revisions].where(scene_id: row[:id]).reverse(:revision).all
    json_reply(revisions.map { |r| {revision: r[:revision], created_at_unix: r[:created_at_unix], document: JSON.parse(r[:document])} })
  end

  delete "/api/v1/scenes/:id" do
    row = scene_row(params[:id])
    fail_with 404, "not_found", "scene does not exist" unless row
    expected = Integer(params["revision"], exception: false)
    fail_with 422, "invalid_request", "revision query parameter required" unless expected
    deleted = settings.db[:scenes].where(id: row[:id], revision: expected).delete
    fail_with 409, "revision_conflict", "scene revision is #{row[:revision]}" if deleted.zero?
    settings.events.publish("scene.deleted", {id: row[:id]})
    status 204
    ""
  end

  # New scene from a name (and optionally a document). The id is derived
  # from the name and made unique; revision 1 is recorded in the history.
  post "/api/v1/scenes" do
    input = read_json
    unless input.is_a?(Hash) && (input.keys - %w[name document]).empty? && input["name"].is_a?(String)
      fail_with 422, "invalid_request", "body must be {name, document?}"
    end
    document = input["document"] || {"version" => 2, "name" => input["name"],
      "layers" => [{"id" => "hdmi", "type" => "video", "source" => "hdmi", "x" => 0, "y" => 0, "width" => 1920, "height" => 1080, "visible" => true}]}
    document = document.merge("name" => input["name"]) if document.is_a?(Hash)
    json_reply(create_scene(input["name"], document), 201)
  end

  post "/api/v1/scenes/:id/duplicate" do
    row = scene_row(params[:id])
    fail_with 404, "not_found", "scene does not exist" unless row
    document = JSON.parse(row[:document])
    document["name"] = "#{document["name"]} (copy)"[0, 100]
    json_reply(create_scene(row[:id], document), 201)
  end

  # Portable export: {format, version, id, document}. Importing never
  # overwrites; it creates a new scene.
  get "/api/v1/scenes/:id/export" do
    row = scene_row(params[:id])
    fail_with 404, "not_found", "scene does not exist" unless row
    attachment "#{row[:id]}.stephania-scene.json"
    json_reply({format: "stephania-scene", version: 1, id: row[:id], document: JSON.parse(row[:document])})
  end

  post "/api/v1/scenes/import" do
    input = read_json
    unless input.is_a?(Hash) && input["format"] == "stephania-scene" && input["version"] == 1 &&
        (input.keys - %w[format version id document]).empty? && input["document"].is_a?(Hash)
      fail_with 422, "invalid_request", "body must be a stephania-scene export (format, version 1, document)"
    end
    base = input["id"].is_a?(String) ? input["id"] : input["document"]["name"].to_s
    json_reply(create_scene(base, input["document"]), 201)
  end

  # Draft save with optimistic concurrency. `revision` is the revision the
  # client last saw (0 to create). Saving a draft never changes Program.
  put "/api/v1/scenes/:id" do
    id = params[:id]
    scene_row(id)
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[document revision] &&
        input["revision"].is_a?(Integer) && input["revision"] >= 0
      fail_with 422, "invalid_request", "body must be {revision, document}"
    end
    if (violation = SceneValidator.validate(input["document"]))
      fail_with 422, "invalid_scene", violation.join(": ")
    end
    check_assets!(input["document"])
    revision = input["revision"]
    document = JSON.generate(input["document"])
    db = settings.db
    saved = db.transaction(mode: :immediate) do
      row = db[:scenes].where(id: id).first
      if (row && row[:revision] != revision) || (!row && revision != 0)
        false
      elsif !row && db[:scenes].count >= MAX_SCENES
        :full
      else
        if row
          db[:scenes].where(id: id).update(revision: revision + 1, document: document)
        else
          db[:scenes].insert(id: id, revision: 1, document: document)
        end
        db[:scene_revisions].insert(scene_id: id, revision: revision + 1, document: document, created_at_unix: Time.now.to_i)
        cutoff = revision + 1 - MAX_REVISIONS_KEPT
        db[:scene_revisions].where(scene_id: id).where(Sequel[:revision] <= cutoff).delete
        true
      end
    end
    fail_with 409, "too_many_scenes", "at most #{MAX_SCENES} scenes" if saved == :full
    fail_with 409, "revision_conflict", "scene was modified; reload and retry" unless saved
    settings.events.publish("scene.updated", {id: id, revision: revision + 1})
    json_reply({id: id, revision: revision + 1, document: input["document"]})
  end

  # Request Program transition to a stored draft revision. The engine
  # validates independently and answers only after the media thread
  # acknowledged frame-boundary application (first_frame_index). Without the
  # compositor (501), without a running stream (409 program_inactive) or on
  # timeout (503) Program is unchanged.
  post "/api/v1/program/transition" do
    input = read_json
    unless input.is_a?(Hash) && (input.keys - %w[transition]).sort == %w[revision scene_id] &&
        input["scene_id"].is_a?(String) && input["revision"].is_a?(Integer)
      fail_with 422, "invalid_request", "body must be {scene_id, revision, transition?}"
    end
    transition = input["transition"]
    unless transition.nil? || transition == {"type" => "cut"} ||
        (transition.is_a?(Hash) && transition.keys.sort == %w[duration_ms type] && transition["type"] == "fade" &&
         transition["duration_ms"].is_a?(Integer) && transition["duration_ms"].between?(1, 5000))
      fail_with 422, "invalid_request", "transition must be {type: cut} or {type: fade, duration_ms: 1..5000}"
    end
    row = scene_row(input["scene_id"])
    fail_with 404, "not_found", "scene does not exist" unless row
    fail_with 409, "revision_conflict", "scene revision is #{row[:revision]}" unless row[:revision] == input["revision"]
    apply = {scene: JSON.parse(row[:document]), scene_id: row[:id], revision: row[:revision]}
    apply[:transition] = transition if transition
    result = engine_call("scene.apply", apply)
    # Only reachable once the engine reports an acknowledged application.
    settings.events.publish("program.changed", {scene_id: row[:id], revision: row[:revision]})
    json_reply({scene_id: row[:id], revision: row[:revision], engine: result})
  end

  # --- Image assets (docs/SCENE.md) ---------------------------------------
  # Raw PNG upload (Content-Type: image/png), content-addressed: uploading
  # the same file twice returns the existing asset.
  post "/api/v1/assets" do
    fail_with 415, "unsupported_media_type", "upload must be image/png" unless request.media_type == "image/png"
    if request.content_length.to_i > AssetStore::MAX_BYTES
      fail_with 413, "body_too_large", "assets are limited to #{AssetStore::MAX_BYTES} bytes"
    end
    data = request.body.read(AssetStore::MAX_BYTES + 1).to_s.b
    fail_with 413, "body_too_large", "assets are limited to #{AssetStore::MAX_BYTES} bytes" if data.bytesize > AssetStore::MAX_BYTES
    dims = AssetStore.inspect_png(data)
    fail_with 422, "invalid_asset", dims if dims.is_a?(String)
    name = params["name"].to_s[0, 100]
    name = "image.png" unless name.match?(/\A[[:print:]]{1,100}\z/)
    db = settings.db
    id = AssetStore.id_for(data)
    if (row = db[:assets].where(id: id).first)
      halt 200, JSON.generate(asset_json(row))
    end
    fail_with 409, "too_many_assets", "at most #{AssetStore::MAX_ASSETS} assets" if db[:assets].count >= AssetStore::MAX_ASSETS
    AssetStore.write(settings.assets_dir, id, data)
    row = {id: id, sha256: OpenSSL::Digest::SHA256.hexdigest(data), name: name, width: dims[0], height: dims[1],
           bytes: data.bytesize, created_at_unix: Time.now.to_i}
    db[:assets].insert(row)
    json_reply(asset_json(row), 201)
  end

  get "/api/v1/assets" do
    json_reply(settings.db[:assets].order(:created_at_unix, :id).all.map { |r| asset_json(r) })
  end

  get "/api/v1/assets/:id" do
    id = params[:id]
    fail_with 400, "invalid_id", "asset id must be 16 hex digits" unless id.match?(AssetStore::ID)
    fail_with 404, "not_found", "no such asset" unless settings.db[:assets].where(id: id).count.positive?
    path = AssetStore.path(settings.assets_dir, id)
    fail_with 404, "not_found", "asset file is missing" unless File.file?(path)
    headers "Cache-Control" => "private, max-age=31536000, immutable"
    send_file path, type: "image/png"
  end

  delete "/api/v1/assets/:id" do
    id = params[:id]
    fail_with 400, "invalid_id", "asset id must be 16 hex digits" unless id.match?(AssetStore::ID)
    db = settings.db
    fail_with 404, "not_found", "no such asset" unless db[:assets].where(id: id).count.positive?
    # Only documents that mention the id at all are parsed.
    users = db[:scenes].where(Sequel.like(:document, "%#{id}%")).all
      .select { |r| AssetStore.referenced(JSON.parse(r[:document])).include?(id) }.map { |r| r[:id] }
    fail_with 409, "asset_in_use", "used by scene #{users.join(", ")}" unless users.empty?
    db[:assets].where(id: id).delete
    File.unlink(AssetStore.path(settings.assets_dir, id)) if File.exist?(AssetStore.path(settings.assets_dir, id))
    status 204
    ""
  end

  # --- Developer overlay templates (docs/SCENE.md) -----------------------
  get "/api/v1/templates" do
    json_reply(settings.db[:templates].order(:id).all.map { |r| template_json(r) })
  end

  put "/api/v1/templates/:id" do
    id = params[:id]
    input = read_json
    if (problem = TemplateValidator.problem(id, input))
      fail_with 422, "invalid_template", problem
    end
    db = settings.db
    fail_with 409, "too_many_templates", "at most 64 templates" if db[:templates].count >= 64 && db[:templates].where(id: id).count.zero?
    row = {id: id, name: input["name"], width: input["width"], height: input["height"], svg: input["svg"],
           vars: JSON.generate(input["vars"]), updated_at_unix: Time.now.to_i}
    db.transaction do
      db[:templates].where(id: id).delete
      db[:templates].insert(row)
    end
    json_reply(template_json(row))
  end

  delete "/api/v1/templates/:id" do
    id = params[:id]
    fail_with 400, "invalid_id", "template id must match #{TemplateValidator::ID.source}" unless id.match?(TemplateValidator::ID)
    fail_with 404, "not_found", "no such template" if settings.db[:templates].where(id: id).delete.zero?
    status 204
    ""
  end

  # Phone camera session (docs/PHONE.md). The control plane relays SDP
  # only; media flows phone → stephania-phone (WebRTC) → engine, never here.
  post "/api/v1/cameras/session/offer" do
    input = read_json
    unless input.is_a?(Hash) && (input.keys - %w[sdp tracks replace]).empty? && input["sdp"].is_a?(String) &&
        input["tracks"].is_a?(Hash) && (input["replace"].nil? || [true, false].include?(input["replace"]))
      fail_with 422, "invalid_request", "body must be {sdp, tracks, replace?}"
    end
    params = {sdp: input["sdp"], tracks: input["tracks"]}
    params[:replace] = input["replace"] unless input["replace"].nil?
    # stephania-phone records who opened the session and refuses a camera
    # that would take over a live session of anyone else, with or without
    # replace; it also ends the session when the credential expires.
    if @camera
      params[:owner] = @camera[:id]
      params[:expires_at_unix] = @camera[:expires_at_unix]
    end
    result = phone_call("session.offer", params)
    # Revoked while this offer was in flight: the revocation may have closed
    # the old session before this one existed, so close it here.
    if @camera && !camera_credential_live?(@camera[:id])
      close_camera_session(@camera[:id])
      fail_with 401, "unauthorized", "the camera credential was revoked"
    end
    json_reply(result)
  end

  get "/api/v1/cameras/session" do
    json_reply(phone_call("session.status"))
  end

  delete "/api/v1/cameras/session" do
    # A camera may end only the session it opened (stephania-phone answers
    # forbidden otherwise).
    phone_call("session.close", @camera ? {owner: @camera[:id]} : nil)
    status 204
    ""
  end

  # Camera credentials (owner only): short-lived tokens that can do nothing
  # but run the phone camera session. Shown once; stored as SHA-256.
  post "/api/v1/credentials/camera" do
    input = read_json
    ttl = input.is_a?(Hash) ? input.fetch("ttl_s", 12 * 3600) : nil
    label = input.is_a?(Hash) ? input.fetch("label", "camera") : nil
    unless input.is_a?(Hash) && (input.keys - %w[ttl_s label]).empty? && ttl.is_a?(Integer) && ttl.between?(60, MAX_CAMERA_TTL) &&
        label.is_a?(String) && label.match?(/\A[[:print:]]{1,64}\z/)
      fail_with 422, "invalid_request", "body must be {ttl_s: 60..#{MAX_CAMERA_TTL}, label: 1..64 printable}"
    end
    now = Time.now.to_i
    db = settings.db
    db[:camera_credentials].where(Sequel[:expires_at_unix] <= now).delete
    fail_with 409, "too_many_credentials", "at most #{MAX_CAMERA_CREDENTIALS} camera credentials" if db[:camera_credentials].count >= MAX_CAMERA_CREDENTIALS
    token = "t3c_#{SecureRandom.hex(32)}"
    row = {id: SecureRandom.hex(4), token_sha256: OpenSSL::Digest::SHA256.hexdigest(token), label: label,
           created_at_unix: now, expires_at_unix: now + ttl}
    db[:camera_credentials].insert(row)
    json_reply(credential_json(row).merge(token: token), 201)
  end

  get "/api/v1/credentials/camera" do
    rows = settings.db[:camera_credentials].where(Sequel[:expires_at_unix] > Time.now.to_i).order(:created_at_unix).all
    json_reply(rows.map { |r| credential_json(r) })
  end

  delete "/api/v1/credentials/camera/:id" do
    id = params[:id]
    fail_with 400, "invalid_id", "credential id must be 8 hex digits" unless id.match?(/\A[0-9a-f]{8}\z/)
    rows = settings.db[:camera_credentials].where(id: id)
    row = rows.first
    deleted = rows.delete
    Revocations.camera(row) if row
    # Also when the row is already gone: a repeated revoke still ends a
    # session that an in-flight offer opened.
    close_camera_session(id)
    fail_with 404, "not_found", "no such credential" if deleted.zero?
    status 204
    ""
  end

  # Enrolled owner tokens (t3b_, BLE management.enroll; docs/AUTH.md).
  # Admin only. Never returns the tokens or their hashes.
  get "/api/v1/credentials/lan-tokens" do
    json_reply(lan_tokens!.map { |t| lan_token_json(t) })
  end

  delete "/api/v1/credentials/lan-tokens/:id" do
    id = params[:id]
    fail_with 400, "invalid_id", "token id must be 8 hex digits" unless id.match?(/\A[0-9a-f]{8}\z/)
    found = lan_tokens!.select { |t| t["id"] == id }
    fail_with 404, "not_found", "no such token" if found.empty?
    revoke_lan_tokens(found)
    status 204
    ""
  end

  # Revokes every enrolled token; ?keep_current=true keeps the one this
  # request uses ("sign out every other phone").
  delete "/api/v1/credentials/lan-tokens" do
    keep = params["keep_current"] == "true" && @lan_token
    targets = lan_tokens!.reject { |t| keep && t["sha256"] == @lan_token["sha256"] }
    revoke_lan_tokens(targets)
    json_reply({revoked: targets.size})
  end

  # Program audio inputs (docs/AUDIO.md): stored configuration plus the
  # engine's live health and levels.
  get "/api/v1/audio" do
    stored = AudioSettings.load(settings.db)
    live = begin
      settings.engine.call("audio.status", nil, request_id: request_id)
    rescue EngineClient::Unavailable, EngineClient::RemoteError
      nil
    end
    json_reply({stored: stored.values, engine: live})
  end

  # Partial update ({inputs: [{id, ...changed fields}]}). Saved first, then
  # applied live; if the engine is down the configuration is applied when
  # it reconnects (EnginePoller on_connected).
  put "/api/v1/audio" do
    db = settings.db
    input = read_json
    base = AudioSettings.load(db)
    # Inputs never configured here start from the engine's current settings
    # (its built-in defaults), so a partial update keeps e.g. the HDMI device.
    if base.size < AudioSettings::IDS.size
      begin
        live = settings.engine.call("audio.status", nil, request_id: request_id)
        Array(live["inputs"]).each do |i|
          base[i["id"]] ||= i.slice(*AudioSettings::FIELDS) if AudioSettings::IDS.include?(i["id"])
        end
      rescue EngineClient::Unavailable, EngineClient::RemoteError
        nil
      end
    end
    merged, error = AudioSettings.validate(input, base)
    fail_with 422, "invalid_audio", error if error
    applied = begin
      settings.engine.call("audio.configure", AudioSettings.params(merged), request_id: request_id)
    rescue EngineClient::RemoteError => e
      fail_with 422, "invalid_audio", e.message
    rescue EngineClient::Unavailable
      nil
    end
    AudioSettings.save(db, merged)
    settings.events.publish("audio.configured", {inputs: merged.values})
    json_reply({stored: merged.values, engine: applied, applied: !applied.nil?})
  end

  # Observability (docs/OBSERVABILITY.md): metrics for every signed-in
  # account; the activity log (who did what, from where) for admins only.
  get "/api/v1/telemetry" do
    ts, values = settings.telemetry.latest
    metrics = (values || {}).to_h do |name, value|
      unit, description = Telemetry.describe(name)
      [name, {value: value, unit: unit, description: description}]
    end
    json_reply({at: ts, metrics: metrics})
  end

  get "/api/v1/telemetry/series" do
    names = params["metrics"].to_s.split(",")
    range = params["range"] || "1h"
    unless !names.empty? && names.size <= 16 && names.all? { |n| n.match?(Telemetry::NAME) } && Telemetry::Store::RANGES.key?(range)
      fail_with 422, "invalid_request", "metrics=<1-16 names, comma separated>&range=#{Telemetry::Store::RANGES.keys.join("|")}"
    end
    json_reply(settings.telemetry.series(names, range, Time.now.to_i).merge(available: settings.telemetry.known_metrics))
  end

  get "/api/v1/activity" do
    limit = (params["limit"] || "100").to_s
    before = params["before"]&.to_s
    kind = params["kind"]&.to_s
    unless limit.match?(/\A\d{1,4}\z/) && (1..1000).cover?(limit.to_i) && (before.nil? || before.match?(/\A\d{1,12}\z/)) &&
        (kind.nil? || kind.match?(/\A[a-z_.]{1,64}\z/))
      fail_with 422, "invalid_request", "limit=1..1000, before=<id>, kind=<event name prefix>"
    end
    json_reply({entries: settings.telemetry.activity(limit: limit.to_i, before: before&.to_i, kind: kind)})
  end

  # Updating from the network (docs/UPDATE.md): the device downloads the
  # latest signed release and installs it itself. Anyone signed in may see
  # whether an update exists; starting one is an admin write (operators may
  # write only OPERATOR_WRITES). RAUC refuses while streaming, an older
  # version and anything not signed with the release key.
  get "/api/v1/system/update" do
    json_reply(settings.system_update.status)
  end

  post "/api/v1/system/update/check" do
    start_system_update("check")
  end

  post "/api/v1/system/update" do
    start_system_update("install")
  end

  # --- Approvals (docs/AUTH.md "Approvals") --------------------------------

  # A computer asks for one operation. No credentials: it sends the SHA-256
  # of a token it made; the token works once the owner approves in Connect.
  post "/api/v1/approvals" do
    input = read_json
    unless input.is_a?(Hash) && (input.keys - %w[first_contact]).sort == %w[client scope token_sha256] && input["client"].is_a?(String) &&
        input["client"].match?(Approvals::CLIENT) && Approvals::SCOPES.key?(input["scope"]) &&
        input["token_sha256"].is_a?(String) && input["token_sha256"].match?(/\A[0-9a-f]{64}\z/) && [nil, true, false].include?(input["first_contact"])
      fail_with 422, "invalid_request", "body must be {client: 1..64 printable, scope: #{Approvals::SCOPES.keys.join("|")}, token_sha256: 64 hex, first_contact?: boolean}"
    end
    result, row = Approvals.request(settings.db, client: input["client"], client_addr: client_addr, scope: input["scope"],
      token_sha256: input["token_sha256"], first_contact: input["first_contact"] == true, now: Time.now.to_i)
    fail_with 409, "duplicate_token", "make a new token for every request" if result == :duplicate
    settings.events.publish(result == :conflict ? "approval.conflict" : "approval.requested",
      {id: row[:id], client: row[:client], client_addr: row[:client_addr], scope: row[:scope]})
    if result == :conflict
      fail_with 409, "approval_conflict", "another request was waiting on this device; both were refused. Ask again"
    end
    json_reply(Approvals.public_json(row), 201)
  end

  # The computer's own approval, read with its token while it waits.
  get "/api/v1/approvals/current" do
    fail_with 404, "not_found", "only an approval token has a current approval" unless @approval
    json_reply(Approvals.public_json(@approval))
  end

  # The computer is done (stephctl exits): the token stops working.
  delete "/api/v1/approvals/current" do
    fail_with 404, "not_found", "only an approval token has a current approval" unless @approval
    Approvals.finish(settings.db, @approval[:id])
    status 204
    ""
  end

  # What Connect shows: requests waiting, and conflicts to warn about.
  # Admins only (ADMIN_ONLY_READS); approving is an admin write.
  get "/api/v1/approvals" do
    json_reply(Approvals.open(settings.db, Time.now.to_i).map { |r| Approvals.public_json(r) })
  end

  # Maintenance scopes need the code (the root code for maintenance_root)
  # Connect shows after Face ID; stephania-maint checks it when the window
  # opens.
  post "/api/v1/approvals/:id/approve" do
    fail_with 403, "forbidden_role", "only an admin may approve" if @approval
    id = params[:id]
    fail_with 400, "invalid_id", "approval id must be 8 hex digits" unless id.match?(/\A[0-9a-f]{8}\z/)
    input = request.content_length.to_i.zero? ? {} : read_json
    unless input.is_a?(Hash) && (input.keys - %w[code]).empty? && (input["code"].nil? || (input["code"].is_a?(String) && input["code"].match?(/\A[0-9]{6}\z/)))
      fail_with 422, "invalid_request", "body must be {} or {code: 6 digits}"
    end
    row = settings.db[:approvals].where(id: id).first
    if row && Approvals::MAINTENANCE_SCOPES.include?(row[:scope]) != !input["code"].nil?
      fail_with 422, "invalid_request", Approvals::MAINTENANCE_SCOPES.include?(row[:scope]) ? "a maintenance approval needs the code" : "only maintenance approvals take a code"
    end
    decide_approval(id, approve: true, code: input["code"])
  end

  post "/api/v1/approvals/:id/deny" do
    fail_with 403, "forbidden_role", "only an admin may deny" if @approval
    id = params[:id]
    fail_with 400, "invalid_id", "approval id must be 8 hex digits" unless id.match?(/\A[0-9a-f]{8}\z/)
    decide_approval(id, approve: false, code: nil)
  end

  # Maintenance SSH (docs/MAINTENANCE.md). Admins only; control relays to
  # stephania-maint, which checks the code and holds the CAs.
  # Only the window's opener sees its id: certificates are issued to the
  # opener alone, and other admins have no use for it.
  get "/api/v1/maintenance" do
    status_reply = maint_call("status", {})
    window = status_reply["window"]
    if window.is_a?(Hash) && window["actor"] != maint_actor_or_owner
      status_reply = status_reply.merge("window" => window.except("window_id"))
    end
    json_reply(status_reply)
  end

  # A root window (`root: true`) needs the root code Connect shows apart
  # from the normal one; stephania-maint checks which code it is.
  # An approval (docs/AUTH.md "Approvals") sends no body: it opens one
  # window with the code Connect sent when it approved, root for the root
  # scope only.
  post "/api/v1/maintenance/window" do
    if @approval
      code = Approvals.take_code(settings.db, @approval[:id])
      fail_with 409, "approval_used", "this approval already opened a window; ask again" unless code
      root = Approvals.root?(@approval)
    else
      input = read_json
      unless input.is_a?(Hash) && (input.keys - %w[code root]).empty? && input["code"].is_a?(String) &&
          input["code"].match?(/\A[0-9]{6}\z/) && [nil, true, false].include?(input["root"])
        fail_with 422, "invalid_request", "body must be {code: 6 digits, root?: boolean}"
      end
      code = input["code"]
      root = input["root"] == true
    end
    window = maint_call("window.open", {actor: maint_actor, client_addr: client_addr, code: code, root: root})
    settings.events.publish(window["root"] ? "maintenance.root_window_opened" : "maintenance.window_opened",
      {actor: window["actor"], expires_at: window["expires_at"], root: window["root"]})
    json_reply(window.slice("window_id", "expires_at", "sessions_end_at", "root", "user"), 201)
  end

  post "/api/v1/maintenance/certificate" do
    input = read_json
    unless input.is_a?(Hash) && input.keys.sort == %w[public_key window_id] && input["window_id"].is_a?(String) &&
        input["window_id"].match?(/\A[0-9a-f]{16}\z/) && input["public_key"].is_a?(String) && input["public_key"].bytesize <= 512
      fail_with 422, "invalid_request", "body must be {window_id, public_key (ssh-ed25519 …)}"
    end
    cert = maint_call("cert.sign", {window_id: input["window_id"], public_key: input["public_key"], actor: maint_actor, client_addr: client_addr})
    settings.events.publish(cert["user"] == "root" ? "maintenance.root_certificate_issued" : "maintenance.certificate_issued",
      {actor: maint_actor, serial: cert["serial"], valid_before: cert["valid_before"], client_addr: client_addr})
    json_reply(cert.slice("certificate", "valid_before", "serial", "host_ca", "principal", "user")
      .merge("host" => request.host, "port" => 22))
  end

  # Revokes one certificate of the open window (any admin, e.g. one that
  # does not recognise it): stephania-maint lists its serial in the KRL, so
  # it starts no new session. Sessions it started end with the window.
  delete "/api/v1/maintenance/certificates/:serial" do
    serial = params[:serial].match?(/\A[1-9][0-9]{0,18}\z/) ? Integer(params[:serial], 10) : nil
    fail_with 422, "invalid_request", "serial must be a positive integer" unless serial
    maint_call("cert.revoke", {serial: serial, actor: maint_actor})
    settings.events.publish("maintenance.certificate_revoked", {actor: maint_actor, serial: serial})
    status 204
    ""
  end

  delete "/api/v1/maintenance/window" do
    closed = maint_call("window.close", {actor: maint_actor})
    settings.events.publish("maintenance.window_closed", {actor: maint_actor}) if closed["closed"]
    status 204
    ""
  end

  # PC CA certificate (public, no credentials): the root a PC installs to
  # open the Studio by name. The trusted way to get it is the file Connect
  # shares from the phone (it fetched it over the pinned connection); this
  # download is the fallback, compared against the fingerprint Connect shows
  # (docs/AUTH.md). It certifies only <host>.local (crate::pki).
  get "/ca.pem" do
    path = settings.lan&.pc_ca_path
    fail_with 404, "not_found", "device PKI is not configured" unless path && File.file?(path)
    headers "Content-Disposition" => 'attachment; filename="stephania-ca.pem"'
    send_file path, type: "application/x-pem-file"
  end

  # The same certificate in DER for PCs: `certutil -hashfile stephania-ca.crt
  # SHA256` (Windows) or `shasum -a 256` prints exactly the SHA-256 the phone
  # app shows, and double-clicking it opens the system certificate dialog.
  get "/ca.crt" do
    path = settings.lan&.pc_ca_path
    fail_with 404, "not_found", "device PKI is not configured" unless path && File.file?(path)
    der = begin
      OpenSSL::X509::Certificate.new(File.read(path, 65_536)).to_der
    rescue OpenSSL::X509::CertificateError
      fail_with 500, "internal_error", "device CA certificate is unreadable"
    end
    headers "Content-Disposition" => 'attachment; filename="stephania-ca.crt"'
    content_type "application/pkix-cert"
    der
  end

  # The pinned device CA, for stephctl's first contact to pin once it
  # matches the pin Connect hands over (docs/AUTH.md "Approvals"). Never
  # installed as a root.
  get "/device-ca.pem" do
    path = settings.lan&.device_ca_path
    fail_with 404, "not_found", "device PKI is not configured" unless path && File.file?(path)
    send_file path, type: "application/x-pem-file"
  end

  get "/" do
    index = File.join(settings.public_folder, "index.html")
    fail_with 404, "not_found", "studio is not built" unless File.file?(index)
    send_file index
  end

  not_found do
    # A route's own 404 (fail_with) keeps its error code and message.
    next if response.content_type.to_s.start_with?("application/json") && response.body.any?

    content_type :json
    JSON.generate(error: {code: "not_found", message: "no such route", request_id: request_id})
  end

  error do
    content_type :json
    status 500
    JSON.generate(error: {code: "internal_error", message: "unexpected server error", request_id: request_id})
  end
end
