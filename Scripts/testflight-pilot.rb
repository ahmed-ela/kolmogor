# frozen_string_literal: true
# JSON in/out. Uses the system Ruby and OpenSSL, no Fastlane session or stored JWT.
require 'base64'
require 'json'
require 'net/http'
require 'openssl'

class Connect
  HOST = 'api.appstoreconnect.apple.com'

  def initialize(config)
    path = config.fetch('key')
    stat = File.lstat(path)
    raise 'Expected private API key owned by signing user' unless stat.file? && stat.owned? && (stat.mode & 0o077).zero?
    @kid = File.basename(path).match(/\AAuthKey_([A-Z0-9]+)\.p8\z/)[1]
    @issuer = config.fetch('issuer')
    @key = OpenSSL::PKey.read(File.binread(path))
  end

  def encode(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def jwt
    now = Time.now.to_i
    head = encode(JSON.generate(alg: 'ES256', kid: @kid, typ: 'JWT'))
    body = encode(JSON.generate(iss: @issuer, iat: now, exp: now + 180, aud: 'appstoreconnect-v1'))
    payload = "#{head}.#{body}"
    signature = @key.sign(OpenSSL::Digest::SHA256.new, payload)
    raw = OpenSSL::ASN1.decode(signature).value.map { |i| i.value.to_s(2).rjust(32, "\x00") }.join
    "#{payload}.#{encode(raw)}"
  end

  def call(path, query = {}, method: Net::HTTP::Get, data: nil)
    raise 'Invalid API path' unless path.start_with?('/v1/')
    uri = URI("https://#{HOST}#{path}")
    uri.query = URI.encode_www_form(query) unless query.empty?
    request = method.new(uri)
    request['Authorization'] = "Bearer #{jwt}"
    request['Content-Type'] = 'application/json'
    request.body = JSON.generate(data: data) if data
    res = Net::HTTP.start(HOST, 443, use_ssl: true, open_timeout: 12, read_timeout: 30) { |h| h.request(request) }
    parsed = res.body.to_s.empty? ? {} : JSON.parse(res.body)
    unless res.is_a?(Net::HTTPSuccess)
      raise "Apple #{res.code} #{path} " + parsed.fetch('errors', []).map { |e| e['detail'] }.join(' ')[0, 400]
    end
    parsed
  end

  def rows(path, query = {})
    return enum_for(:rows, path, query) unless block_given?
    loop do
      response = call(path, query)
      response.fetch('data').each { |row| yield row, response.fetch('included', []) }
      link = response.dig('links', 'next')
      break unless link
      path = URI(link).request_uri
      query = {}
    end
  end
end

class Pilot
  APP = '6840331887'
  BUNDLE = 'com.ahmedelamin.Kolmogor'
  NAME = 'Kolmogor Pilot'

  def initialize(api, group)
    @api = api
    @group = "/v1/betaGroups/#{group}"
  end

  def verify_target
    raise 'Unexpected app' unless @api.call("/v1/apps/#{APP}").dig('data', 'attributes', 'bundleId') == BUNDLE
    attrs = @api.call(@group).fetch('data').fetch('attributes')
    unless attrs['name'] == NAME && attrs['isInternalGroup'] == true && !attrs['publicLinkEnabled'] &&
           @api.call("#{@group}/app").dig('data', 'id') == APP
      raise 'Expected the private internal Kolmogor Pilot group for this app'
    end
  end

  def lookup(version, number)
    # Check the global increasing iOS build counter across marketing versions.
    query = { 'filter[app]' => APP, 'include' => 'preReleaseVersion', 'limit' => '200' }
    found = nil
    highest = 0
    @api.rows('/v1/builds', query).each do |build, included|
      ref = build.dig('relationships', 'preReleaseVersion', 'data')
      release = included.find { |r| r['type'] == ref.fetch('type') && r['id'] == ref.fetch('id') }
      attrs = release.fetch('attributes')
      next unless attrs.fetch('platform') == 'IOS'
      n = build.fetch('attributes').fetch('version')
      highest = [highest, Integer(n)].max
      next unless n == number && attrs.fetch('version') == version
      found = { 'id' => build.fetch('id'), 'processing' => build['attributes'].fetch('processingState'),
                'expired' => build['attributes'].fetch('expired') }
    end
    (found || {}).merge('highest' => highest)
  end

  def localization(path)
    @api.rows(path).find { |item, _| item.dig('attributes', 'locale') == 'en-US' }&.first
  end

  def assigned?(id)
    @api.rows("#{@group}/builds", { 'limit' => '200' }).any? { |row, _| row.fetch('id') == id }
  end

  def distribute(build, notes)
    raise 'Build is unavailable' unless build['processing'] == 'VALID' && build['expired'] == false
    id = build.fetch('id')
    path = "/v1/builds/#{id}"
    locs = "#{path}/betaBuildLocalizations"
    loc = localization(locs)
    payload = { type: 'betaBuildLocalizations', attributes: { whatsNew: notes } }
    if loc.nil?
      payload[:attributes][:locale] = 'en-US'
      payload[:relationships] = { build: { data: { type: 'builds', id: id } } }
      @api.call('/v1/betaBuildLocalizations', method: Net::HTTP::Post, data: payload)
    elsif loc.dig('attributes', 'whatsNew') != notes
      @api.call("/v1/betaBuildLocalizations/#{loc.fetch('id')}", method: Net::HTTP::Patch,
                data: payload.merge(id: loc['id']))
    end
    unless assigned?(id)
      @api.call("#{@group}/relationships/builds", method: Net::HTTP::Post, data: [{ type: 'builds', id: id }])
    end
    build.merge('notesVerified' => localization(locs)&.dig('attributes', 'whatsNew') == notes,
                'group' => assigned?(id) ? NAME : nil,
                'internalBuildState' => @api.call("#{path}/buildBetaDetail").dig('data', 'attributes', 'internalBuildState'),
                'url' => "https://appstoreconnect.apple.com/apps/#{APP}/testflight/ios/#{id}")
  end
end

if __FILE__ == $PROGRAM_NAME
  config = JSON.parse(File.read(ARGV.fetch(0)))
  pilot = Pilot.new(Connect.new(config), config.fetch('group'))
  pilot.verify_target
  result = pilot.lookup(ARGV.fetch(1), ARGV.fetch(2))
  expected = ARGV.fetch(3, '')
  raise 'Unexpected Apple build ID' if result['id'] && !expected.empty? && expected != result['id']
  notes = STDIN.read.strip
  result = pilot.distribute(result, notes) if !notes.empty? && result['processing'] == 'VALID'
  puts JSON.generate(result)
end
