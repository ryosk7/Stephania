# frozen_string_literal: true

# Runs /api/v1/maintenance against the real stephania-maint binary
# (docs/MAINTENANCE.md). Enabled when STEPHANIA_MAINT_BIN points at it.
# sshd is not started (systemctl is a stand-in); ci/maint-ssh-e2e.sh covers
# logging in with the real OpenSSH.
require_relative "test_helper"
require "base64"
require "openssl"

class MaintIntegrationTest < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "i" * 32
  ISSUED = "t3b_#{"7" * 64}"

  def app = Control

  def setup
    bin = ENV["STEPHANIA_MAINT_BIN"]
    skip "STEPHANIA_MAINT_BIN not set" unless bin && File.executable?(bin)
    @dir = Dir.mktmpdir("stephania-maint")
    pki = File.join(@dir, "pki")
    FileUtils.mkdir_p(pki)
    File.write(File.join(pki, "endpoint.json"), JSON.generate(host: "stephania-it.local", port: 9443, ips: ["192.168.1.9"], urls: [],
      ca_sha256: "0" * 64, not_after_unix: 4_102_444_800))
    @socket = File.join(@dir, "maint.sock")
    @log = File.join(@dir, "maint.log")
    env = {"STEPHANIA_MAINT_DIR" => File.join(@dir, "maint"), "STEPHANIA_MAINT_SOCKET" => @socket,
           "STEPHANIA_PKI_DIR" => pki, "STEPHANIA_MAINT_SYSTEMCTL" => "true"}
    @pid = Process.spawn(env, bin, out: @log, err: @log)
    50.times { break if File.socket?(@socket); sleep 0.1 }
    assert File.socket?(@socket), "stephania-maint did not listen: #{File.read(@log)}"
    Control.configure_storage(":memory:")
    Control.token = TOKEN
    Control.maint = EngineClient.new(socket_path: @socket, timeout: 15.0, max_connections: 2)
    # A LAN client (TLS listener, certified Host, enrolled owner token):
    # stephania-maint refuses loopback and the device's own addresses
    # (192.168.1.9 in endpoint.json).
    File.write(File.join(pki, "tokens.json"), JSON.generate(tokens: [{id: "it", sha256: OpenSSL::Digest::SHA256.hexdigest(ISSUED)}]))
    Control.lan = LanAccess.new(pki_dir: pki, tokens_file: File.join(pki, "tokens.json"))
    header "Content-Type", "application/json"
    header "Authorization", "Bearer #{ISSUED}"
    env "REMOTE_ADDR", "192.168.1.20"
    env "HTTPS", "on"
    env "rack.url_scheme", "https"
    env "HTTP_HOST", "stephania-it.local"
  end

  def teardown
    Control.lan = LanAccess.new(pki_dir: nil, tokens_file: nil)
    if @pid
      Process.kill("TERM", @pid)
      Process.wait(@pid)
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def body = JSON.parse(last_response.body)

  # RFC 6238 code from the device's secret, as Connect computes it; with
  # root, from the derived root secret (Connect's "Root code").
  def code(offset = 0, root: false)
    secret = [JSON.parse(File.read(File.join(@dir, "maint", "state.json")))["otp_secret"]].pack("H*")
    secret = OpenSSL::HMAC.digest("SHA256", secret, "stephania-maint-root-code-v1")[0, 20] if root
    mac = OpenSSL::HMAC.digest("SHA1", secret, [(Time.now.to_i / 30) + offset].pack("Q>"))
    o = mac.getbyte(19) & 15
    format("%06d", (mac[o, 4].unpack1("N") & 0x7fffffff) % 1_000_000)
  end

  def ssh_public_key
    raw = OpenSSL::PKey.generate_key("ED25519").raw_public_key
    blob = ["ssh-ed25519".bytesize].pack("N") + "ssh-ed25519" + [raw.bytesize].pack("N") + raw
    "ssh-ed25519 #{Base64.strict_encode64(blob)} it"
  end

  def test_window_certificate_and_close_through_control
    post "/api/v1/maintenance/window", JSON.generate(code: code == "000000" ? "111111" : "000000")
    assert_equal [401, "invalid_code"], [last_response.status, body.dig("error", "code")]

    post "/api/v1/maintenance/window", JSON.generate(code: code)
    assert_equal 201, last_response.status, last_response.body
    window = body
    assert_equal "maint", window["user"]

    get "/api/v1/maintenance"
    assert_equal [true, "owner"], [body["open"], body.dig("window", "actor")]

    post "/api/v1/maintenance/certificate", JSON.generate(window_id: window["window_id"], public_key: ssh_public_key)
    assert_equal 200, last_response.status, last_response.body
    assert body["certificate"].start_with?("ssh-ed25519-cert-v01@openssh.com ")
    assert body["host_ca"].start_with?("ssh-ed25519 ")
    assert_equal({"user" => "maint", "host" => "stephania-it.local", "port" => 22}, body.slice("user", "host", "port"))
    assert File.read(File.join(@dir, "maint", "ssh_host_ed25519_key-cert.pub")).start_with?("ssh-ed25519-cert-v01@openssh.com ")

    delete "/api/v1/maintenance/window"
    assert_equal 204, last_response.status
    post "/api/v1/maintenance/certificate", JSON.generate(window_id: window["window_id"], public_key: ssh_public_key)
    assert_equal [409, "window_closed"], [last_response.status, body.dig("error", "code")]
    log = File.read(@log)
    assert_includes log, '"event":"maintenance.certificate_issued"'
    assert_includes log, '"actor":"owner"'
  end

  def test_root_windows_need_the_root_code_and_certificates_can_be_revoked
    post "/api/v1/maintenance/window", JSON.generate(code: code, root: true)
    assert_equal [401, "invalid_code"], [last_response.status, body.dig("error", "code")], "a normal code must not open a root window"
    post "/api/v1/maintenance/window", JSON.generate(code: code(1, root: true), root: true)
    assert_equal [201, "root"], [last_response.status, body["user"]], last_response.body
    window = body
    post "/api/v1/maintenance/certificate", JSON.generate(window_id: window["window_id"], public_key: ssh_public_key)
    assert_equal 200, last_response.status, last_response.body
    serial = body["serial"]
    delete "/api/v1/maintenance/certificates/#{serial + 1}"
    assert_equal [404, "certificate_not_found"], [last_response.status, body.dig("error", "code")]
    delete "/api/v1/maintenance/certificates/#{serial}"
    assert_equal 204, last_response.status, last_response.body
    get "/api/v1/maintenance"
    assert_equal [{"serial" => serial, "revoked" => true}], body.dig("window", "certificates").map { |c| c.slice("serial", "revoked") }
    assert_includes File.read(@log), '"event":"maintenance.certificate_revoked"'
    assert File.binread(File.join(@dir, "maint", "revoked.krl")).end_with?([0x20, 8, serial].pack("CNQ>"))
  end

  def test_loopback_and_the_device_itself_are_refused
    ["127.0.0.1", "::1", "192.168.1.9"].each do |addr|
      post "/api/v1/maintenance/window", JSON.generate(code: code), {"REMOTE_ADDR" => addr}
      assert_equal [422, "invalid_params"], [last_response.status, body.dig("error", "code")], addr
    end
    post "/api/v1/maintenance/window", JSON.generate(code: code)
    assert_equal 201, last_response.status, last_response.body
    window = body
    post "/api/v1/maintenance/certificate", JSON.generate(window_id: window["window_id"], public_key: ssh_public_key), {"REMOTE_ADDR" => "192.168.1.30"}
    assert_equal [403, "not_window_opener"], [last_response.status, body.dig("error", "code")]
    post "/api/v1/maintenance/certificate", JSON.generate(window_id: window["window_id"], public_key: ssh_public_key), {"REMOTE_ADDR" => "127.0.0.1"}
    assert_equal [422, "invalid_params"], [last_response.status, body.dig("error", "code")]
    assert File.file?(File.join(@dir, "maint", "revoked.krl"))
  end
end
