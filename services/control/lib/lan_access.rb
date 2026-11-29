# frozen_string_literal: true

require "json"
require "openssl"

# Trusted-LAN access state shared with the device core:
# - endpoint.json from stephania-pki (crate::pki): the device's certified
#   host name and addresses, the only non-loopback Host values accepted,
#   and only over TLS;
# - tokens.json from stephania-provision (crate::management_tokens): SHA-256
#   hashes of owner-issued tokens, the only credentials accepted on the LAN.
# - the control plane's own list of revoked token hashes (revoked_file):
#   stephania-provision owns tokens.json and control cannot write it, so a
#   revoked token is refused here until it leaves tokens.json (oldest-first
#   eviction, factory reset). The list lives outside the control database,
#   so restoring a pre-update snapshot cannot bring a revoked token back.
# All files are re-read when their mtime changes; anything missing or
# malformed means "no LAN access" (fail closed), except a missing
# revocation list, which means "nothing revoked".
class LanAccess
  def initialize(pki_dir:, tokens_file:, revoked_file: nil)
    @pki_dir = pki_dir
    @endpoint_path = pki_dir && File.join(pki_dir, "endpoint.json")
    @tokens_path = tokens_file
    @revoked_path = revoked_file
    @mutex = Mutex.new
    @write_mutex = Mutex.new
    @cache = {}
  end

  def configured? = !@tokens_path.nil?

  # The PC CA certificate, the root PCs install (public; crate::pki
  # writes it 0644). It certifies only the device name.
  def pc_ca_path = @pki_dir && File.join(@pki_dir, "pc-ca.pem")

  # The pinned device CA (Connect, stephctl). Not meant to be installed as
  # a root: it also certifies private addresses.
  def device_ca_path = @pki_dir && File.join(@pki_dir, "ca.pem")

  # Hosts (lowercase, IPv6 without brackets) certified for LAN TLS.
  def hosts
    endpoint = load(@endpoint_path) { |v| v if v.is_a?(Hash) }
    return [] unless endpoint

    [endpoint["host"], *Array(endpoint["ips"])].grep(String).map(&:downcase)
  end

  def lan_host?(host) = hosts.include?(host.to_s.downcase.delete_prefix("[").delete_suffix("]"))

  def issued_token?(supplied) = !issued_token(supplied).nil?

  # The tokens.json entry ({"id", "sha256", "created_unix"}) of a valid,
  # unrevoked owner token, or nil.
  def issued_token(supplied)
    return nil unless supplied.is_a?(String) && supplied.start_with?("t3b_") && supplied.bytesize == 68

    digest = OpenSSL::Digest::SHA256.hexdigest(supplied)
    # Compare against every entry so timing does not reveal which matched.
    found = issued.select { |t| t["sha256"].bytesize == digest.bytesize && OpenSSL.fixed_length_secure_compare(t["sha256"], digest) }.first
    found unless found.nil? || revoked.include?(found["sha256"])
  end

  # Enrolled, unrevoked tokens (never the secrets), oldest first; nil when
  # tokens.json cannot be read.
  def tokens
    list = load(@tokens_path) { |v| entries(v) }
    list && list.reject { |t| revoked.include?(t["sha256"]) }
  end

  # Revokes the given token hashes. Hashes that are no longer in
  # tokens.json are dropped from the list, which keeps it as small as
  # tokens.json. Raises when tokens.json is unreadable (nothing to revoke
  # against) or the list cannot be written.
  def revoke(hashes)
    raise ArgumentError, "token revocation is not configured" unless @revoked_path

    @write_mutex.synchronize do
      current = load(@tokens_path) { |v| entries(v) }
      raise IOError, "tokens.json is not readable" unless current

      live = current.map { |t| t["sha256"] }
      list = ((revoked + hashes) & live).uniq.sort
      tmp = "#{@revoked_path}.tmp"
      File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
        f.write(JSON.generate({revoked: list}))
        f.fsync
      end
      File.rename(tmp, @revoked_path)
      @mutex.synchronize { @cache.delete(@revoked_path) }
    end
  end

  private

  def entries(value)
    return nil unless value.is_a?(Hash)

    Array(value["tokens"]).select { |t| t.is_a?(Hash) && t["sha256"].is_a?(String) && t["id"].is_a?(String) }
  end

  def issued = load(@tokens_path) { |v| entries(v) } || []

  def revoked
    return [] unless @revoked_path && File.exist?(@revoked_path)

    # Present but unreadable: refuse every token rather than accept revoked ones.
    load(@revoked_path) { |v| Array(v["revoked"]).grep(String) if v.is_a?(Hash) } || issued.map { |t| t["sha256"] }
  end

  def load(path)
    return nil unless path

    @mutex.synchronize do
      stat = File.stat(path)
      key = [stat.mtime.to_r, stat.size, stat.ino]
      cached = @cache[path]
      return cached[1] if cached && cached[0] == key

      value = yield(JSON.parse(File.read(path, 65_536)))
      @cache[path] = [key, value]
      value
    end
  rescue SystemCallError, JSON::ParserError
    @mutex.synchronize { @cache.delete(path) }
    nil
  end
end
