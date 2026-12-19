require "./spec_helper"

describe "Security credential extraction with invalid UTF-8" do
  it "returns 401 instead of 500 when Authorization Bearer contains invalid UTF-8" do
    app = SecurityDemoApp.new
    io = IO::Memory.new
    res = HTTP::Server::Response.new(io)
    bad_header = String.new(Bytes['B'.ord.to_u8, 'e'.ord.to_u8, 'a'.ord.to_u8, 'r'.ord.to_u8, 'e'.ord.to_u8, 'r'.ord.to_u8, ' '.ord.to_u8, 0xff_u8, 0xfe_u8])
    req = HTTP::Request.new("GET", "/me", HTTP::Headers{"Authorization" => bad_header})
    ctx = HTTP::Server::Context.new(req, res)
    app.call(ctx)
    res.close

    res.status_code.should eq(401)
  end

  it "returns nil from Request#bearer_token when Authorization header contains invalid UTF-8" do
    io = IO::Memory.new
    res = HTTP::Server::Response.new(io)
    bad_header = String.new(Bytes['B'.ord.to_u8, 'e'.ord.to_u8, 'a'.ord.to_u8, 'r'.ord.to_u8, 'e'.ord.to_u8, 'r'.ord.to_u8, ' '.ord.to_u8, 0xff_u8, 0xfe_u8])
    raw_req = HTTP::Request.new("GET", "/me", HTTP::Headers{"Authorization" => bad_header})
    req = Routewig::Request.new(HTTP::Server::Context.new(raw_req, res))

    req.bearer_token.should be_nil
  end
end
