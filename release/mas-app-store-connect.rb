require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'securerandom'
require 'time'

class AppStoreConnectError < StandardError; end

class AppStoreConnect
  ORIGIN = 'https://api.appstoreconnect.apple.com'.freeze

  def initialize
    @key = OpenSSL::PKey.read(File.binread(ENV.fetch('ASC_API_KEY_FILE')))
    @key_id = ENV.fetch('ASC_API_KEY_ID')
    @issuer = ENV.fetch('ASC_API_ISSUER_ID')
  end

  def get(path, query = {})
    uri = URI("#{ORIGIN}#{path}")
    uri.query = URI.encode_www_form(query) unless query.empty?
    request(uri)
  end

  def resources(path, query = {})
    return enum_for(__method__, path, query) unless block_given?

    page = get(path, { 'limit' => 200 }.merge(query))
    loop do
      page.fetch('data').each { |resource| yield resource }
      next_page = page.dig('links', 'next')
      break if next_page.nil?

      page = request(URI(next_page))
    end
  end

  def create_profile(bundle, certificate)
    body = { data: {
      type: 'profiles',
      attributes: { name: "Bury the Swarm Mac App Store #{SecureRandom.hex(4)}", profileType: 'MAC_APP_STORE' },
      relationships: {
        bundleId: { data: { type: 'bundleIds', id: bundle.fetch('id') } },
        certificates: { data: [{ type: 'certificates', id: certificate.fetch('id') }] }
      }
    } }
    request(URI("#{ORIGIN}/v1/profiles"), body).fetch('data')
  end

  private

  def token
    header = { alg: 'ES256', kid: @key_id, typ: 'JWT' }
    issued_at = Time.now.to_i
    claims = { iss: @issuer, iat: issued_at, exp: issued_at + 300, aud: 'appstoreconnect-v1' }
    payload = [header, claims].map { |value| Base64.urlsafe_encode64(JSON.generate(value), padding: false) }.join('.')
    # ES256 stores the two 32-byte integers directly. OpenSSL returns them as a DER sequence.
    signature = OpenSSL::ASN1.decode(@key.sign('SHA256', payload)).value.map do |integer|
      [integer.value.to_i.to_s(16).rjust(64, '0')].pack('H*')
    end.join
    "#{payload}.#{Base64.urlsafe_encode64(signature, padding: false)}"
  end

  def request(uri, body = nil)
    unless uri.is_a?(URI::HTTPS) && uri.host == URI(ORIGIN).host && uri.port == 443 && uri.userinfo.nil?
      raise AppStoreConnectError, 'Unexpected App Store Connect pagination URL'
    end

    request = body ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
    request['Authorization'] = "Bearer #{token}"
    if body
      request['Content-Type'] = 'application/json'
      request.body = JSON.generate(body)
    end
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |http|
      http.request(request)
    end
    unless response.is_a?(Net::HTTPSuccess)
      raise AppStoreConnectError, "App Store Connect #{request.method} #{uri.path} returned HTTP #{response.code}"
    end
    JSON.parse(response.body)
  end
end

begin
  bundle_id, fingerprint, profile_path = ARGV
  app_id = ENV.fetch('ASC_APP_ID')
  raise AppStoreConnectError, 'ASC_APP_ID must be the numeric Apple ID of the app' unless app_id.match?(/\A[0-9]+\z/)

  api = AppStoreConnect.new
  app = api.get("/v1/apps/#{app_id}", 'fields[apps]' => 'bundleId').fetch('data')
  raise AppStoreConnectError, "ASC_APP_ID must point to #{bundle_id}" unless app.dig('attributes', 'bundleId') == bundle_id

  builds = api.resources('/v1/builds', 'filter[app]' => app_id, 'sort' => '-version', 'fields[builds]' => 'version')
  highest = builds.map do |build|
    version = build.fetch('attributes').fetch('version')
    raise AppStoreConnectError, 'App Store Connect returned a non-numeric build version' unless version.match?(/\A[0-9]+(?:\.[0-9]+){0,2}\z/)

    # The next integer also sorts above an older dotted CFBundleVersion with the same first component.
    version.to_i
  end.max || 0

  bundles = api.resources('/v1/bundleIds', 'filter[identifier]' => bundle_id, 'fields[bundleIds]' => 'identifier')
  bundle = bundles.find { |record| record.dig('attributes', 'identifier') == bundle_id }
  raise AppStoreConnectError, "No registered App ID for #{bundle_id}" unless bundle

  certs = api.resources('/v1/certificates', 'filter[certificateType]' => 'DISTRIBUTION,MAC_APP_DISTRIBUTION',
                                           'fields[certificates]' => 'certificateContent')
  certificate = certs.find do |cert|
    der = Base64.strict_decode64(cert.fetch('attributes').fetch('certificateContent'))
    OpenSSL::Digest::SHA1.hexdigest(der).casecmp?(fingerprint)
  end
  raise AppStoreConnectError, 'The imported app signing certificate was not found in App Store Connect' unless certificate

  profiles = api.resources("/v1/bundleIds/#{bundle.fetch('id')}/profiles",
                           'fields[profiles]' => 'profileType,profileState,expirationDate,profileContent')
  profile = profiles.find do |record|
    attributes = record.fetch('attributes')
    next false unless attributes['profileType'] == 'MAC_APP_STORE' && attributes['profileState'] == 'ACTIVE' &&
                      Time.iso8601(attributes.fetch('expirationDate')) > Time.now

    profile_certs = api.resources("/v1/profiles/#{record.fetch('id')}/certificates", 'fields[certificates]' => 'serialNumber')
    profile_certs.any? { |cert| cert.fetch('id') == certificate.fetch('id') }
  end
  warn(profile ? 'Reusing the Mac App Store provisioning profile' : 'Creating a Mac App Store provisioning profile')
  profile ||= api.create_profile(bundle, certificate)
  File.binwrite(profile_path, Base64.strict_decode64(profile.fetch('attributes').fetch('profileContent')))
  puts highest + 1
rescue AppStoreConnectError => e
  abort "Mac App Store: #{e.message}"
rescue KeyError, ArgumentError, JSON::ParserError, OpenSSL::OpenSSLError, SystemCallError, SocketError, IOError, Timeout::Error => e
  abort "Mac App Store: could not read the API key, response or profile (#{e.class})"
end
