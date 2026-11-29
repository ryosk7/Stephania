# frozen_string_literal: true

# Certificate selection by TLS server name (SNI) for Puma's MiniSSL
# listener, which serves a single certificate on its own.
#
# The device has two CAs (crate::pki): the pinned device CA, whose leaf
# covers the device's name and private addresses (Connect and stephctl),
# and the PC CA, which PCs install as a trusted root and which can only
# certify `<host>.local`. A ClientHello whose server_name is the device
# name gets the PC chain; anything else, including connections by address
# (clients send no SNI for an IP literal), gets the pinned chain.
#
# The ClientHello is read from the socket before any TLS engine sees it,
# then handed to the engine made from the chosen context. Nothing else in
# Puma's TLS handling changes. Covered by tls_sni_test.rb and
# ci/lan-tls-e2e.sh.
module TlsSni
  # One TLS record: a 5-byte header and at most 2^14 bytes. A ClientHello
  # that does not fit is handled by the default (pinned) context.
  MAX_HELLO = 5 + 16_384

  class << self
    attr_reader :names

    # Serve `context` (a Puma::MiniSSL::Context) to clients that ask for
    # one of `names`. Requires Puma's MiniSSL.
    def install(names:, context:)
      @names = names.map { |n| n.to_s.downcase }.freeze
      @engine_context = Puma::MiniSSL::SSLContext.new(context)
      Puma::MiniSSL::Server.prepend(ServerHook) unless Puma::MiniSSL::Server < ServerHook
      Puma::MiniSSL::Socket.prepend(SocketHook) unless Puma::MiniSSL::Socket < SocketHook
    end

    # The engine context for a server name, nil for the default one.
    def engine_context_for(name)
      @engine_context if name && @names&.include?(name)
    end

    # The server_name of a TLS ClientHello in `buf` (lowercase), nil when
    # it has none or `buf` is not a ClientHello, :incomplete when the first
    # record has not fully arrived.
    def server_name(buf)
      return :incomplete if buf.bytesize < 5
      return nil unless buf.getbyte(0) == 22 # handshake record

      length = buf.byteslice(3, 2).unpack1("n")
      return nil if length > 16_384
      return :incomplete if buf.bytesize < 5 + length

      parse_hello(buf.byteslice(5, length))
    end

    private

    # A ClientHello may continue in a further record; only what the first
    # record holds is searched, which always includes the extensions of a
    # hello that fits one record.
    def parse_hello(rec)
      return nil unless rec.getbyte(0) == 1 # client_hello

      r = Reader.new(rec, 4)
      r.skip(2 + 32) # legacy_version, random
      r.skip(r.u8) # session id
      r.skip(r.u16) # cipher suites
      r.skip(r.u8) # compression methods
      stop = r.u16 + r.pos
      while r.pos + 4 <= stop
        type = r.u16
        size = r.u16
        return sni(Reader.new(r.bytes(size), 0)) if type.zero?

        r.skip(size)
      end
      nil
    rescue Reader::Short
      nil
    end

    def sni(r)
      stop = r.u16 + r.pos
      while r.pos + 3 <= stop
        kind = r.u8
        name = r.bytes(r.u16)
        next unless kind.zero? # host_name

        return nil unless name.match?(/\A[a-zA-Z0-9.-]{1,253}\z/)

        return name.downcase
      end
      nil
    end
  end

  # Bounds-checked big-endian reader.
  class Reader
    class Short < StandardError; end

    attr_reader :pos

    def initialize(data, pos)
      @data = data
      @pos = pos
    end

    def u8 = bytes(1).getbyte(0)
    def u16 = bytes(2).unpack1("n")
    def skip(n) = bytes(n)

    def bytes(n)
      raise Short if @pos + n > @data.bytesize

      out = @data.byteslice(@pos, n)
      @pos += n
      out
    end
  end

  # Marks each accepted connection as waiting for its ClientHello.
  module ServerHook
    def accept = TlsSni.defer(super)
    def accept_nonblock = TlsSni.defer(super)
  end

  def self.defer(socket)
    socket.instance_variable_set(:@tls_sni_hello, (+"").b)
    socket
  end

  # Reads the ClientHello, picks the engine, then behaves like MiniSSL.
  module SocketHook
    def read_nonblock(size, *rest)
      return super unless @tls_sni_hello

      data = @socket.read_nonblock(size, exception: false)
      raise IO::EAGAINWaitReadable if data == :wait_readable || data == :wait_writable

      if data.nil?
        @tls_sni_hello = nil
        return nil
      end
      raise IO::EAGAINWaitReadable unless tls_sni_choose(data)

      output = engine_read_all
      return output if output

      queue_ciphertext
      flush_write_buffer_nonblock
      raise IO::EAGAINWaitReadable
    end

    def readpartial(size)
      if @tls_sni_hello
        nil until tls_sni_choose(@socket.readpartial(size))
        output = engine_read_all
        return output if output

        queue_ciphertext
        flush_write_buffer
      end
      super
    end

    private

    # Buffers `data`; once the server name is known, swaps in the engine for
    # it (the default engine has seen nothing yet) and feeds it the hello.
    def tls_sni_choose(data)
      @tls_sni_hello << data
      name = TlsSni.server_name(@tls_sni_hello)
      if name == :incomplete
        return false if @tls_sni_hello.bytesize < MAX_HELLO

        name = nil
      end
      hello = @tls_sni_hello
      @tls_sni_hello = nil
      if (ctx = TlsSni.engine_context_for(name))
        @engine = Puma::MiniSSL::Engine.server(ctx)
      end
      @engine.inject(hello)
      true
    end
  end
end
