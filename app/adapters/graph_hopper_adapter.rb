require "json"
require "net/http"

class GraphHopperAdapter < RoutingProvider
  PROVIDER_NAME = "graphhopper".freeze
  CH_ENABLED_PROFILES = %w[car].freeze
  RATE_LIMIT_HEADER_MAP = {
    limit: "x-ratelimit-limit",
    remaining: "x-ratelimit-remaining",
    reset_seconds: "x-ratelimit-reset",
    credits: "x-ratelimit-credits"
  }.freeze

  def initialize(
    base_url: ENV.fetch("GRAPH_HOPPER_BASE_URL", "http://localhost:8989"),
    api_key: ENV["GRAPH_HOPPER_API_KEY"],
    timeout: ENV.fetch("GRAPH_HOPPER_TIMEOUT_SECONDS", "5").to_f,
    restricted_plan: ENV["GRAPH_HOPPER_RESTRICTED_PLAN"],
    elevation_enabled: ENV.fetch("GRAPH_HOPPER_ELEVATION_ENABLED", "false").casecmp?("true")
  )
    @base_url = base_url
    @api_key = api_key
    @timeout = timeout
    @restricted_plan = ActiveModel::Type::Boolean.new.cast(restricted_plan)
    @elevation_enabled = elevation_enabled == true
  end

  def route(profile:, points:, options: {})
    include_details = options.is_a?(Hash) && options[:include_details] == true
    elevation = include_details && @elevation_enabled
    response = perform_request(route_uri, route_body(profile:, points:, options:, include_details:, elevation:))
    cache_usage_snapshot(response)
    payload = parse_json(response.body)
    unless response.is_a?(Net::HTTPSuccess)
      raise UpstreamError.new(
        message: payload["message"] || "Routing provider returned an error",
        details: {
          provider: PROVIDER_NAME,
          status: response.code.to_i,
          body: payload
        }
      )
    end

    path = payload.fetch("paths", []).first
    geometry = path&.dig("points")

    unless geometry.is_a?(Hash) && geometry["type"] == "LineString" && geometry["coordinates"].is_a?(Array)
      raise UpstreamError.new(
        message: "Routing provider returned an unexpected response",
        details: {
          provider: PROVIDER_NAME,
          status: response.code.to_i,
          body: payload
        }
      )
    end

    # Keep every index aligned with GraphHopper's instruction intervals.
    coordinates = geometry.fetch("coordinates").map { |position| position_with_elevation(position, elevation) }
    route = {
      provider: PROVIDER_NAME,
      geometry: geometry.merge("coordinates" => coordinates),
      distance_meters: path.fetch("distance").to_f,
      duration_seconds: path.fetch("time").to_f / 1000.0,
      warnings: extract_warnings(payload)
    }
    add_route_details(route, path, points.size, elevation) if include_details
    route
  rescue Timeout::Error, Errno::ETIMEDOUT
    raise UpstreamTimeoutError.new(provider: PROVIDER_NAME)
  rescue JSON::ParserError, KeyError, NoMethodError
    raise UpstreamError.new(
      message: "Routing provider returned an unexpected response",
      details: { provider: PROVIDER_NAME }
    )
  end

  private

  def route_body(profile:, points:, options:, include_details:, elevation:)
    body = {
      profile: profile,
      points: points.map { |point| [point.fetch(:lon), point.fetch(:lat)] },
      instructions: include_details,
      calc_points: true,
      points_encoded: false
    }.merge(translated_options(profile:, options:))
    body[:elevation] = true if elevation
    body
  end

  def add_route_details(route, path, point_count, elevation)
    warnings = route.fetch(:warnings)
    if path.key?("snapped_waypoints")
      snapped = snapped_positions(path["snapped_waypoints"], point_count, elevation)
      if snapped
        route[:snapped_waypoints] = snapped
      else
        warnings << "Invalid snapped waypoints from routing provider"
      end
    end

    return unless path.key?("instructions")

    coordinates = route.fetch(:geometry).fetch("coordinates")
    raw_instructions = path["instructions"]
    unless raw_instructions.is_a?(Array)
      warnings << "Invalid instructions from routing provider"
      return
    end

    instructions = raw_instructions.filter_map do |instruction|
      resolve_instruction(instruction, coordinates, warnings)
    end
    warnings << "Invalid instructions from routing provider" if instructions.size < raw_instructions.size
    route[:instructions] = instructions if raw_instructions.empty? || instructions.any?
  end

  def snapped_positions(geometry, point_count, elevation)
    return unless geometry.is_a?(Hash) && geometry["type"] == "LineString"

    positions = geometry["coordinates"]
    return unless positions.is_a?(Array) && positions.size == point_count && positions.all? { |position| valid_position?(position) }

    positions.map { |position| position_with_elevation(position, elevation) }
  end

  def resolve_instruction(instruction, coordinates, warnings)
    return unless instruction.is_a?(Hash)

    interval = instruction["interval"]
    return unless interval.is_a?(Array) && interval.size == 2 && interval.all?(Integer)

    first, last = interval
    return unless first >= 0 && first <= last && last < coordinates.size

    position = coordinates[first]
    return unless valid_position?(position)

    text, street_name, distance, time, sign = instruction.values_at("text", "street_name", "distance", "time", "sign")
    duration = time / 1000.0 if finite_number?(time) && time >= 0
    metadata = {
      text: text.is_a?(String) ? text : nil,
      street_name: street_name.is_a?(String) ? street_name : nil,
      distance_meters: finite_number?(distance) && distance >= 0 ? distance : nil,
      duration_seconds: duration&.finite? ? duration : nil,
      provider_code: sign.is_a?(Integer) ? sign : nil
    }.compact
    if metadata.size < instruction.slice("text", "street_name", "distance", "time", "sign").size
      warning = "Invalid instruction attributes from routing provider"
      warnings << warning unless warnings.include?(warning)
    end
    { coordinate: position, **metadata }
  end

  def valid_position?(position)
    return false unless position.is_a?(Array)

    lon, lat = position
    finite_number?(lon) && lon.between?(-180, 180) && finite_number?(lat) && lat.between?(-90, 90)
  end

  def position_with_elevation(position, elevation)
    return position unless position.is_a?(Array) && position.size > 2

    lon, lat, height = position
    return [lon, lat, height] if elevation && finite_number?(height)

    [lon, lat]
  end

  def finite_number?(value)
    value.is_a?(Numeric) && value.finite?
  end

  def translated_options(profile:, options:)
    translated = {}
    translated[:locale] = options[:locale] if options.is_a?(Hash) && options[:locale].is_a?(String)
    translated[:"ch.disable"] = true if should_disable_ch?(profile)
    translated
  end

  def should_disable_ch?(profile)
    return false if @restricted_plan

    !CH_ENABLED_PROFILES.include?(profile)
  end

  def route_uri
    uri = URI.parse(@base_url)
    path_parts = [uri.path, "route"].map { |part| part.to_s.gsub(%r{\A/|/\z}, "") }.reject(&:empty?)
    uri.path = "/#{path_parts.join('/')}"

    query = uri.query ? URI.decode_www_form(uri.query) : []
    query << ["key", @api_key] unless @api_key.to_s.empty?
    uri.query = query.empty? ? nil : URI.encode_www_form(query)
    uri
  end

  def perform_request(uri, body)
    request = Net::HTTP::Post.new(uri)
    request["Content-Type"] = "application/json"
    request.body = JSON.dump(body)

    Net::HTTP.start(
      uri.host,
      uri.port,
      use_ssl: uri.scheme == "https",
      open_timeout: @timeout,
      read_timeout: @timeout,
      write_timeout: @timeout
    ) do |http|
      http.request(request)
    end
  rescue SocketError, EOFError, IOError, SystemCallError => error
    raise UpstreamError.new(
      message: "Routing provider request failed",
      details: {
        provider: PROVIDER_NAME,
        cause: error.class.name
      }
    )
  end

  def parse_json(body)
    return {} if body.to_s.empty?

    JSON.parse(body)
  end

  def cache_usage_snapshot(response)
    snapshot = usage_snapshot_from_response(response)
    return if snapshot.nil?

    ProviderUsageSnapshotStore.write(provider: PROVIDER_NAME, snapshot: snapshot)
  rescue StandardError => error
    Rails.logger.warn(
      "GraphHopperAdapter failed to cache usage snapshot: #{error.class}: #{error.message}"
    )
  end

  def usage_snapshot_from_response(response)
    snapshot = RATE_LIMIT_HEADER_MAP.each_with_object({}) do |(key, header_name), memo|
      header_value = extract_header_value(response, header_name)
      next if header_value.nil?

      memo[key] = parse_integer(header_value) || header_value
    end

    snapshot.empty? ? nil : snapshot
  end

  def extract_header_value(response, header_name)
    values = response.get_fields(header_name)
    value = Array(values).first
    return nil if value.to_s.empty?

    value
  end

  def parse_integer(value)
    Integer(value, 10)
  rescue ArgumentError, TypeError
    nil
  end

  def extract_warnings(payload)
    Array(payload["hints"]).filter_map do |hint|
      next unless hint.is_a?(Hash)

      hint["message"] || hint["details"]
    end
  end
end
