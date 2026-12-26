require "rails_helper"

RSpec.describe "POST /route details", type: :request do
  let(:upstream_url) { "http://graphhopper.test/route" }
  let(:first) { [139.761, 35.681] }
  let(:middle) { [139.765, 35.685] }
  let(:last) { [139.771, 35.691] }
  let(:elevation_setting) { "false" }
  let(:arrival) { { interval: [2, 2], text: "到着", distance: 0, time: 0, sign: 4 } }
  let(:instructions) do
    [
      { interval: [0, 0], text: "出発", distance: 0, time: 0, sign: 0 },
      { interval: [0, 2], text: "直進", street_name: "テスト通り", distance: 1234.5, time: 456700, sign: 0 },
      arrival
    ]
  end
  let(:coordinates) { [first, middle, last] }
  let(:snapped) { [first, last] }
  let(:path) do
    {
      distance: 1234.5,
      time: 456700,
      points: { type: "LineString", coordinates: },
      snapped_waypoints: { type: "LineString", coordinates: snapped },
      instructions:
    }
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PHLOEM_API_KEY").and_return(nil)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("GRAPH_HOPPER_ELEVATION_ENABLED", "false").and_return(elevation_setting)
    allow(GraphHopperAdapter).to receive(:new).and_wrap_original do |constructor|
      constructor.call(base_url: "http://graphhopper.test", api_key: nil, restricted_plan: false)
    end
  end

  shared_examples "a public route fixture" do |name|
    let(:fixture) { JSON.parse(file_fixture("route_details/#{name}.json").read) }
    let(:request_payload) { fixture.fetch("request") }
    let(:expected_request) do
      body = {
        "profile" => "car",
        "points" => request_payload.fetch("points").map { |point| point.values_at("lon", "lat") },
        "instructions" => request_payload.dig("options", "include_details") == true,
        "calc_points" => true,
        "points_encoded" => false
      }
      locale = request_payload.dig("options", "locale")
      body["locale"] = locale if locale
      body["elevation"] = true if elevation_setting == "true"
      body
    end

    it "returns the #{name} fixture through the controller and real adapter" do
      upstream = stub_request(:post, upstream_url).with(body: expected_request).to_return(body: { paths: [path] }.to_json)

      post "/route", params: request_payload, as: :json

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to eq(fixture.fetch("response"))
      expect(upstream).to have_been_requested.once
    end
  end

  it_behaves_like "a public route fixture", "legacy"
  it_behaves_like "a public route fixture", "details"

  context "with elevation enabled" do
    let(:elevation_setting) { "true" }
    let(:first) { super() + [0] }
    let(:last) { super() + [-3.5] }

    it_behaves_like "a public route fixture", "elevation"
  end

  context "with a malformed snap list and one usable instruction" do
    let(:snapped) { [first] }
    let(:instructions) { [{ text: "Missing interval" }, { interval: [2, 2] }] }

    it_behaves_like "a public route fixture", "partial"
  end

  context "with an intermediate input point" do
    let(:snapped) { coordinates }
    let(:instructions) do
      [
        { interval: [0, 1], text: "直進", street_name: "テスト通り", distance: 400, time: 123456, sign: 0 },
        { interval: [1, 1], text: "経由地に到着", distance: 0, time: 0, sign: 5 },
        { interval: [1, 2], text: "右折", distance: 834.5, time: 333244, sign: 2 },
        arrival
      ]
    end

    it_behaves_like "a public route fixture", "via"
  end

  [nil, "true", 1, [], {}].each do |invalid|
    it "rejects include_details equal to #{invalid.inspect} before contacting the provider" do
      request_payload = JSON.parse(file_fixture("route_details/legacy.json").read).fetch("request")
      request_payload["options"] = { "include_details" => invalid }
      expect(GraphHopperAdapter).not_to receive(:new)

      post "/route", params: request_payload, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body).fetch("error")).to include(
        "code" => "validation_error",
        "details" => { "options" => ["include_details must be a boolean"] }
      )
    end
  end
end
