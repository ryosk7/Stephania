# frozen_string_literal: true

# TLS certificate selection by server name (lib/tls_sni.rb): the ClientHello
# parser, and a real Puma TLS listener serving the PC chain only to clients
# that name the device. ci/lan-tls-e2e.sh runs the same with the device's
# real certificates.
require "minitest/autorun"
require "openssl"
require "socket"
require "tmpdir"
require_relative "../lib/tls_sni"

class TlsSniTest < Minitest::Test
  NAME = "stephania-t.local"

  # The bytes an OpenSSL client sends first, with or without SNI.
  def client_hello(hostname)
    a, b = UNIXSocket.pair
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    ssl = OpenSSL::SSL::SSLSocket.new(a, ctx)
    ssl.hostname = hostname if hostname
    begin
      ssl.connect_nonblock
    rescue IO::WaitReadable
      nil
    end
    b.read_nonblock(65_536)
  ensure
    [a, b].each { |s| s&.close }
  end

  def test_parses_the_server_name_of_real_client_hellos
    hello = client_hello("Stephania-T.local")
    assert_equal NAME, TlsSni.server_name(hello)
    assert_nil TlsSni.server_name(client_hello(nil)), "no SNI (an IP literal) means the default chain"
    assert_equal :incomplete, TlsSni.server_name(hello.byteslice(0, 3))
    assert_equal :incomplete, TlsSni.server_name(hello.byteslice(0, hello.bytesize - 1))
    assert_nil TlsSni.server_name("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    assert_nil TlsSni.server_name("\x16\x03\x01\x00\x05\x01\x00\x00\xff\x03".b), "a truncated hello is not trusted"
    assert_nil TlsSni.server_name("\x16\x03\x01\xff\xff".b), "an oversize record is not buffered"
  end

  def test_names_outside_the_list_get_the_default
    TlsSni.instance_variable_set(:@names, [NAME])
    TlsSni.instance_variable_set(:@engine_context, :pc)
    assert_equal :pc, TlsSni.engine_context_for(NAME)
    assert_nil TlsSni.engine_context_for("evil.example")
    assert_nil TlsSni.engine_context_for(nil)
  end

  def cert(dir, cn)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    c = OpenSSL::X509::Certificate.new
    c.version = 2
    c.serial = rand(1 << 32)
    c.subject = c.issuer = OpenSSL::X509::Name.parse("/CN=#{cn}")
    c.public_key = key
    c.not_before = Time.now - 60
    c.not_after = Time.now + 3600
    c.sign(key, OpenSSL::Digest.new("SHA256"))
    File.write(File.join(dir, "#{cn}.pem"), c.to_pem)
    File.write(File.join(dir, "#{cn}-key.pem"), key.to_pem)
    c
  end

  def context(dir, cn)
    ctx = Puma::MiniSSL::Context.new
    ctx.key = File.join(dir, "#{cn}-key.pem")
    ctx.cert = File.join(dir, "#{cn}.pem")
    ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE
    ctx.no_tlsv1 = true
    ctx.no_tlsv1_1 = true
    ctx
  end

  def peer(port, hostname)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), ctx)
    ssl.hostname = hostname if hostname
    ssl.sync_close = true
    ssl.connect
    ssl.write("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    body = ssl.read
    [ssl.peer_cert.subject.to_s, body]
  ensure
    ssl&.close
  end

  def test_puma_serves_the_pc_chain_only_for_the_device_name
    begin
      require "puma"
      require "puma/server"
      require "puma/minissl"
    rescue LoadError
      flunk "puma is required" if ENV["STEPHANIA_REQUIRE_PUMA"] == "1"
      skip "puma not installed"
    end
    Dir.mktmpdir("stephania-sni") do |dir|
      cert(dir, "pinned")
      cert(dir, "pc")
      TlsSni.install(names: [NAME], context: context(dir, "pc"))
      server = Puma::Server.new(->(_env) { [200, {"content-type" => "text/plain"}, ["ok"]] }, nil, {min_threads: 1, max_threads: 2})
      port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
      server.add_ssl_listener("127.0.0.1", port, context(dir, "pinned"))
      thread = server.run
      begin
        subject, body = peer(port, NAME)
        assert_equal "/CN=pc", subject
        assert_match(/ok\z/, body)
        assert_equal "/CN=pinned", peer(port, nil).first, "no SNI (connection by address)"
        assert_equal "/CN=pinned", peer(port, "evil.example").first

        # A ClientHello split across writes is reassembled before choosing.
        hello = client_hello(NAME)
        s = TCPSocket.new("127.0.0.1", port)
        s.write(hello.byteslice(0, 7))
        sleep 0.1
        s.write(hello.byteslice(7..))
        assert IO.select([s], nil, nil, 5), "no ServerHello after a split ClientHello"
        assert_equal 22, s.readpartial(5).getbyte(0)
        s.close
      ensure
        server.stop(true)
        thread&.join(5)
      end
    end
  end
end
