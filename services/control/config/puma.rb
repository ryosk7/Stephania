# frozen_string_literal: true

require "json"
require "puma/client"

# Single Puma process, bounded threads (docs/MASTER-ARCHITECTURE.md §16).
# Loopback only until trusted LAN TLS exists.
workers 0
# Each Server-Sent Events stream holds one thread for its lifetime, so the
# pool must exceed EventHub::MAX_CLIENTS (8) with headroom for requests.
max_threads = Integer(ENV.fetch("STEPHANIA_CONTROL_MAX_THREADS", 12))
raise ArgumentError, "STEPHANIA_CONTROL_MAX_THREADS must be >= 12 (8 event streams + 4 requests)" if max_threads < 12

threads Integer(ENV.fetch("STEPHANIA_CONTROL_MIN_THREADS", 1)), max_threads
bind "tcp://127.0.0.1:#{Integer(ENV.fetch('STEPHANIA_CONTROL_PORT', 9292))}"

# Trusted LAN: TLS only, with the device-CA certificate from stephania-pki.
# Explicitly configured but missing material is a startup failure, never a
# silent fallback to plain HTTP.
if (tls_port = ENV["STEPHANIA_CONTROL_TLS_PORT"]) && !tls_port.empty?
  pki = ENV.fetch("STEPHANIA_PKI_DIR", "/data/stephania/pki")
  cert = File.join(pki, "server.pem")
  key = File.join(pki, "server-key.pem")
  raise ArgumentError, "STEPHANIA_CONTROL_TLS_PORT set but #{cert} / #{key} missing (run stephania-pki ensure)" unless File.file?(cert) && File.file?(key)

  ssl_bind ENV.fetch("STEPHANIA_CONTROL_TLS_BIND", "0.0.0.0"), Integer(tls_port),
    cert: cert, key: key, verify_mode: "none", no_tlsv1: true, no_tlsv1_1: true

  # Browsers on a PC trust the PC CA, which certifies only <host>.local:
  # its chain is served when the ClientHello names the device (lib/tls_sni.rb).
  # Connections by address keep the pinned chain above. Without the PC
  # files (stephania-pki has not run since an update) only PCs are affected,
  # so this warns instead of failing.
  pc_cert = File.join(pki, "pc-server.pem")
  pc_key = File.join(pki, "pc-server-key.pem")
  host = begin
    JSON.parse(File.read(File.join(pki, "endpoint.json")))["host"]
  rescue SystemCallError, JSON::ParserError
    nil
  end
  if File.file?(pc_cert) && File.file?(pc_key) && host.is_a?(String)
    require "puma/minissl"
    require_relative "../lib/tls_sni"
    pc = Puma::MiniSSL::Context.new
    pc.key = pc_key
    pc.cert = pc_cert
    pc.verify_mode = Puma::MiniSSL::VERIFY_NONE
    pc.no_tlsv1 = true
    pc.no_tlsv1_1 = true
    TlsSni.install(names: [host], context: pc)
  else
    warn "stephania-control: #{pc_cert} / #{pc_key} or endpoint.json missing; PCs get the pinned chain (run stephania-pki ensure)"
  end
end
environment ENV.fetch("RACK_ENV", "production")
# Puma buffers a request body (to a Tempfile in Dir.tmpdir past 112 KB)
# before the app sees it, so cap it here: 413 before reading, for any
# Content-Length above the largest body a route accepts (AssetStore::MAX_BYTES,
# image uploads). BodyLimit (lib/body_limit.rb) applies per-route limits.
# On the device TMPDIR is /var/lib/stephania/control-tmp on the data
# partition (systemd/stephania-control.service), not the RAM-backed /tmp,
# and StephaniaBodyBudget below bounds what all connections buffer there.
http_content_length_limit 8 * 1024 * 1024
persistent_timeout 20
# Event streams never finish on their own; without a bound, a graceful stop
# (systemd TERM) would wait for every open Studio tab. Force-close them.
force_shutdown_after 2
first_data_timeout 10
max_fast_inline 4

# Puma 7 checks http_content_length_limit for chunked bodies only after the
# whole body has been written to its Tempfile. Abort the read as soon as the
# decoded body passes the limit (Puma answers a parser error with 400 and
# closes the connection).
module StephaniaChunkedBodyLimit
  def write_chunk(str)
    if @http_content_length_limit && @chunked_content_length + str.bytesize > @http_content_length_limit
      raise Puma::HttpParserError, "chunked request body exceeds #{@http_content_length_limit} bytes"
    end

    super
  end
end
Puma::Client.prepend(StephaniaChunkedBodyLimit) unless Puma::Client < StephaniaChunkedBodyLimit

# Bodies Puma buffers in Tempfiles, across all connections, stay within a
# budget (STEPHANIA_CONTROL_BODY_BUFFER_BYTES, default 64 MiB): each body
# past Puma's in-memory size reserves its Content-Length (a chunked body,
# and at most any body, reserves the content-length limit) when its
# headers arrive, and releases it when the request is done. A body that
# does not fit is refused at once (Puma answers 400 and closes the
# connection), so parallel slow uploads cannot fill the data partition.
# Covered by events_puma_test.rb.
module StephaniaBodyBudget
  LOCK = Mutex.new
  @used = 0
  @limit = Integer(ENV.fetch("STEPHANIA_CONTROL_BODY_BUFFER_BYTES", 64 * 1024 * 1024))
  raise ArgumentError, "STEPHANIA_CONTROL_BODY_BUFFER_BYTES must be >= 8 MiB (one upload)" if @limit < 8 * 1024 * 1024

  class << self
    attr_reader :limit

    def used = LOCK.synchronize { @used }

    def reserve(bytes)
      LOCK.synchronize do
        next false if @used + bytes > @limit

        @used += bytes
        true
      end
    end

    def release(bytes) = LOCK.synchronize { @used -= bytes }
  end

  def tempfile_close
    super
  ensure
    if @stephania_reserved.to_i.positive?
      StephaniaBodyBudget.release(@stephania_reserved)
      @stephania_reserved = 0
    end
  end

  private

  def setup_body
    result = super
    if @tempfile && @stephania_reserved.to_i.zero?
      # A Content-Length above the limit is answered 413 by Puma before any
      # of its body is read; it reserves no more than the limit meanwhile.
      limit = @http_content_length_limit || StephaniaBodyBudget.limit
      bytes = @chunked_body ? limit : [@env[Puma::Const::CONTENT_LENGTH].to_i, limit].min
      unless StephaniaBodyBudget.reserve(bytes)
        tempfile_close
        raise Puma::HttpParserError, "request bodies buffered by control exceed #{StephaniaBodyBudget.limit} bytes"
      end
      @stephania_reserved = bytes
    end
    result
  end
end
Puma::Client.prepend(StephaniaBodyBudget) unless Puma::Client < StephaniaBodyBudget
