require "rails_helper"

RSpec.describe GraphHopperAdapter, "route details" do
  let(:url) { "http://graphhopper.test/route" }
  let(:adapter) { described_class.new(base_url: "http://graphhopper.test", api_key: nil, restricted_plan: false) }
  let(:points) { [{ lat: 35.68, lon: 139.76 }, { lat: 35.69, lon: 139.77 }] }
  let(:options) { { include_details: true } }
  let(:elevation_setting) { nil }
  let(:coordinates) { [[139.761, 35.681], [139.765, 35.685], [139.771, 35.691]] }
  let(:path) do
    {
      "distance" => 1234.5,
      "time" => 456700,
      "points" => { "type" => "LineString", "coordinates" => coordinates }
    }
  end
  let(:request_body) do
    {
      "profile" => "car",
      "points" => [[139.76, 35.68], [139.77, 35.69]],
      "instructions" => true,
      "calc_points" => true,
      "points_encoded" => false
    }
  end

  around do |example|
    previous = ENV["GRAPH_HOPPER_ELEVATION_ENABLED"]
    elevation_setting.nil? ? ENV.delete("GRAPH_HOPPER_ELEVATION_ENABLED") : ENV["GRAPH_HOPPER_ELEVATION_ENABLED"] = elevation_setting
    example.run
  ensure
    previous.nil? ? ENV.delete("GRAPH_HOPPER_ELEVATION_ENABLED") : ENV["GRAPH_HOPPER_ELEVATION_ENABLED"] = previous
  end

  def stub_route(body: request_body, paths: [path], hints: [])
    stub_request(:post, url).with(body:).to_return(body: { paths:, hints: }.to_json)
  end

  def route
    adapter.route(profile: "car", points:, options:)
  end

  [true, false].each do |include_details|
    context "with include_details set to #{include_details} on a 2D connection" do
      let(:options) { { include_details: } }
      let(:elevation_setting) { "false" }
      let(:coordinates) { [[139.761, 35.681, 0], [139.771, 35.691, 9]] }

      it "does not request elevation or return unexpected third ordinates" do
        path["snapped_waypoints"] = path["points"]
        path["instructions"] = [{ "interval" => [0, 1] }]
        stub_route(body: request_body.merge("instructions" => include_details))

        result = route
        expect(result.dig(:geometry, "coordinates")).to eq([[139.761, 35.681], [139.771, 35.691]])
        if include_details
          expect(result[:snapped_waypoints]).to eq(result.dig(:geometry, "coordinates"))
          expect(result[:instructions]).to eq([{ coordinate: [139.761, 35.681] }])
        else
          expect(result.keys).to contain_exactly(:provider, :geometry, :distance_meters, :duration_seconds, :warnings)
        end
      end
    end
  end

  it "ignores unexpected third ordinates when the elevation setting is omitted" do
    coordinates[0] << 42
    stub_route

    expect(route.dig(:geometry, "coordinates").first).to eq([139.761, 35.681])
  end

  context "with an unrecognized elevation setting" do
    let(:elevation_setting) { "treu" }

    it "does not opt in to elevation" do
      upstream = stub_route

      route

      expect(upstream).to have_been_requested.once
    end
  end

  ["ja", "ja-JP", "en", "en-US"].each do |locale|
    it "forwards #{locale} as-is in a detailed request" do
      options[:locale] = locale
      upstream = stub_route(body: request_body.merge("locale" => locale))

      route

      expect(upstream).to have_been_requested.once
    end
  end

  it "continues to ignore non-string locales and unknown options" do
    options.merge!(locale: 123, algorithm: "alternative_route")
    upstream = stub_route

    route

    expect(upstream).to have_been_requested.once
  end

  it "distinguishes missing instructions and snaps from an explicit empty instruction list" do
    stub_route
    expect(route.keys).not_to include(:instructions, :snapped_waypoints)
    expect(route[:warnings]).to eq([])

    path["instructions"] = []
    stub_route
    expect(route[:instructions]).to eq([])
    expect(route[:warnings]).to eq([])
  end

  it "resolves only valid intervals against the original shape and preserves the base route" do
    coordinates[1] = [nil, 35.685]
    path["instructions"] = [
      {},
      false,
      { "interval" => "0,1" },
      { "interval" => [0] },
      { "interval" => [0, 1, 2] },
      { "interval" => [0.0, 1] },
      { "interval" => [-1, 0] },
      { "interval" => [1, 0] },
      { "interval" => [1, 1] },
      { "interval" => [3, 3] },
      { "interval" => [0, 3] },
      { "interval" => [2, 2] }
    ]
    stub_route(hints: [{ message: "Existing upstream hint" }])

    expect(route).to include(
      geometry: path["points"],
      distance_meters: 1234.5,
      duration_seconds: 456.7,
      instructions: [{ coordinate: coordinates.last }],
      warnings: ["Existing upstream hint", "Invalid instructions from routing provider"]
    )
  end

  [nil, {}, [{ "interval" => [99, 99] }]].each do |invalid|
    it "omits instructions and warns when the upstream value is #{invalid.inspect}" do
      path["instructions"] = invalid
      stub_route

      result = route
      expect(result).not_to have_key(:instructions)
      expect(result[:warnings]).to eq(["Invalid instructions from routing provider"])
      expect(result[:geometry]).to eq(path["points"])
    end
  end

  it "retains a valid instruction coordinate when optional attributes are invalid" do
    path["instructions"] = [
      { interval: [0, 1], text: 1, street_name: nil, distance: -1, time: "1000", sign: 1.0 },
      { interval: [2, 2] }
    ]
    stub_route

    expect(route).to include(
      instructions: [{ coordinate: coordinates.first }, { coordinate: coordinates.last }],
      warnings: ["Invalid instruction attributes from routing provider"]
    )
  end

  [nil, [], [[139.76, 35.68]], [[139.76, 35.68], [139.77, 91]]].each do |invalid|
    it "omits the entire snapped list when its coordinates are #{invalid.inspect}" do
      path["snapped_waypoints"] = { type: "LineString", coordinates: invalid }
      stub_route

      result = route
      expect(result).not_to have_key(:snapped_waypoints)
      expect(result[:warnings]).to eq(["Invalid snapped waypoints from routing provider"])
    end
  end

  it "keeps all details from the first path when the upstream returns multiple paths" do
    path["instructions"] = [{ interval: [0, 2], text: "First" }]
    path["snapped_waypoints"] = { type: "LineString", coordinates: coordinates.values_at(0, 2) }
    second_path = {
      "points" => { "type" => "LineString", "coordinates" => [[140, 36], [141, 37]] },
      "instructions" => [{ interval: [0, 1], text: "Second" }]
    }
    stub_route(paths: [path, second_path])

    expect(route).to include(
      geometry: path["points"],
      instructions: [{ coordinate: coordinates.first, text: "First" }],
      snapped_waypoints: coordinates.values_at(0, 2)
    )
  end

  context "with elevation enabled for the upstream" do
    let(:elevation_setting) { "true" }

    it "preserves finite heights and keeps valid XY for missing or malformed heights" do
      coordinates.replace([
        [139.761, 35.681, 0],
        [139.763, 35.683, -3.5],
        [139.765, 35.685],
        [139.767, 35.687, nil],
        [139.769, 35.689, "3.0"],
        [139.771, 35.691, "overflow"]
      ])
      path["snapped_waypoints"] = { type: "LineString", coordinates: coordinates.values_at(0, 5) }
      path["instructions"] = coordinates.each_index.map { |i| { interval: [i, i] } }
      body = { paths: [path] }.to_json.sub('"overflow"', '1e309')
      upstream = stub_request(:post, url).with(body: request_body.merge("elevation" => true)).to_return(body:)

      expected_positions = coordinates.first(2) + coordinates.drop(2).map { |position| position.first(2) }
      expect(route).to include(
        geometry: { "type" => "LineString", "coordinates" => expected_positions },
        snapped_waypoints: expected_positions.values_at(0, 5),
        instructions: expected_positions.map { |position| { coordinate: position } },
        warnings: []
      )
      expect(upstream).to have_been_requested.once
    end

    it "uses the normal upstream error handling without retrying without elevation" do
      upstream = stub_request(:post, url).with(body: request_body.merge("elevation" => true))
        .to_return(status: 400, body: { message: "Elevation not supported" }.to_json)

      expect { route }.to raise_error(UpstreamError, "Elevation not supported")
      expect(upstream).to have_been_requested.once
    end

    [{}, { include_details: false }].each do |legacy_options|
      context "with legacy options #{legacy_options.inspect}" do
        let(:options) { legacy_options }

        it "keeps the original upstream request and two-dimensional response" do
          coordinates[0] << 0
          path["instructions"] = [{ interval: [0, 2] }]
          stub_route(body: request_body.merge("instructions" => false))

          result = route
          expect(result.dig(:geometry, "coordinates")).to eq(coordinates.map { |position| position.first(2) })
          expect(result.keys).not_to include(:instructions, :snapped_waypoints)
        end
      end
    end
  end
end
