require "./spec_helper"
require "log/spec"

private def dispatch(
  handler : HTTP::Handler,
  method : String,
  path : String,
  body : String? = nil,
  headers : HTTP::Headers = HTTP::Headers.new,
) : HTTP::Client::Response
  io = IO::Memory.new
  request = HTTP::Request.new(method, path, headers: headers, body: body)
  response = HTTP::Server::Response.new(io)
  handler.call(HTTP::Server::Context.new(request, response))
  response.close
  io.rewind
  HTTP::Client::Response.from_io(io, ignore_body: method == "HEAD")
end

private def client_ip(remote : String, headers : HTTP::Headers) : String?
  request = HTTP::Request.new("GET", "/", headers)
  request.remote_address = Socket::IPAddress.new(remote, 1)
  context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  Routewig::Request.new(context, trusted_proxies: Routewig::TrustedProxy::DEFAULT_LOCAL).client_ip
end

class RobustnessApi
  include Routewig::Router

  # Resolved relative to this file, not to the working directory.
  Routewig.define_params("fixtures/robustness.yml")

  def initialize
    load_openapi_file("#{__DIR__}/fixtures/robustness.yml")
  end

  def search(req : Routewig::Request)
    {200, req.input}
  end

  def path_list(req : Routewig::Request)
    {200, req.input}
  end

  def multipart(req : Routewig::Request)
    {200, req.input}
  end

  def json_or_binary(params : JsonOrBinaryParams)
    {200, {title: params.title, size: params.file.try(&.size)}}
  end

  @[Routewig::Operation]
  def boom(req : Routewig::Request)
    raise "db down" if req.path == "/boom"
    {200, ""}
  end
end

class RobustnessEmptyController
  include Routewig::Controller
end

describe "Robustness" do
  app = RobustnessApi.new

  it "answers 400 instead of 500 for malformed client input" do
    multipart = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=X"}
    part = "--X\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n"
    ["garbage", "#{part}abc", "#{part}\xFF\r\n--X--\r\n"].each do |body|
      dispatch(app, "POST", "/multipart", body, multipart).status_code.should eq(400)
    end
    dispatch(app, "POST", "/multipart", "#{part}abc\r\n--X--\r\n", multipart).status_code.should eq(200)

    dispatch(app, "GET", "/search?n=%FF").status_code.should eq(400)
    dispatch(app, "GET", "/search?s=%FF").status_code.should eq(400)

    binary = HTTP::Headers{"Content-Type" => "application/octet-stream", "Content-Disposition" => "filename=\xFF"}
    dispatch(app, "POST", "/json_or_binary", "abc", binary).status_code.should eq(200)
  end

  it "parses comma-separated header, cookie and path arrays" do
    response = dispatch(app, "GET", "/search", headers: HTTP::Headers{"ids" => "1, 2", "Cookie" => "tags=a,b"})
    response.status_code.should eq(200)
    input = JSON.parse(response.body)
    input["ids"].should eq(JSON.parse("[1,2]"))
    input["tags"].should eq(JSON.parse(%(["a","b"])))

    exploded = dispatch(app, "GET", "/search", headers: HTTP::Headers{"Cookie" => "x=1; tags=a; tags=b"})
    JSON.parse(exploded.body)["tags"].should eq(JSON.parse(%(["a","b"])))

    dispatch(app, "GET", "/search", headers: HTTP::Headers{"ids" => "1,abc"}).status_code.should eq(400)
    dispatch(app, "GET", "/search", headers: HTTP::Headers{"ids" => "1,2,3"}).status_code.should eq(400)
    JSON.parse(dispatch(app, "GET", "/search", headers: HTTP::Headers{"ids" => ""}).body)["ids"].should eq(JSON.parse("[]"))
    JSON.parse(dispatch(app, "GET", "/list/1,2").body)["ids"].should eq(JSON.parse("[1,2]"))
  end

  it "accepts either media type when JSON and binary bodies are both declared" do
    json = HTTP::Headers{"Content-Type" => "application/json"}
    binary = HTTP::Headers{"Content-Type" => "application/octet-stream"}
    dispatch(app, "POST", "/json_or_binary", %({"title":"x"}), json).body.should eq(%({"title":"x","size":null}))
    dispatch(app, "POST", "/json_or_binary", "abc", binary).body.should eq(%({"title":"","size":3}))
    dispatch(app, "POST", "/json_or_binary", "", binary).status_code.should eq(400)
  end

  it "logs unhandled exceptions behind the default 500 response" do
    Log.capture("routewig") do |logs|
      dispatch(app, "GET", "/boom").status_code.should eq(500)
      logs.check(:error, /GET \/boom/)
      logs.entry.exception.try(&.message).should eq("db down")
    end
  end

  it "answers 405 with Allow when only the method is wrong" do
    response = dispatch(app, "DELETE", "/search")
    response.status_code.should eq(405)
    response.headers["Allow"].should eq("GET, HEAD")
    dispatch(app, "GET", "/multipart").headers["Allow"].should eq("POST")
    dispatch(app, "DELETE", "/list/1").status_code.should eq(405)
    dispatch(app, "GET", "/missing").status_code.should eq(404)
  end

  it "reports the GET Content-Length on HEAD without a body" do
    length = dispatch(app, "GET", "/search").body.bytesize
    response = dispatch(app, "HEAD", "/search")
    response.headers["Content-Length"].should eq(length.to_s)
    response.body.should be_empty
  end

  it "does not repeat route warnings on every mount" do
    router = RobustnessApi.new
    router.load_openapi_yaml("paths:\n  /a:\n    get: {operationId: search}\n  /a/:\n    get: {operationId: other, x-handler: search}\n")
    2.times { router.mount(RobustnessEmptyController.new) }
    router.openapi_warnings.size.should eq(1)
  end

  describe "client_ip" do
    it "ignores a client-sent X-Real-IP when the proxy appends X-Forwarded-For" do
      client_ip("10.0.0.5", HTTP::Headers{"X-Real-IP" => "1.2.3.4", "X-Forwarded-For" => "203.0.113.9"}).should eq("203.0.113.9")
    end

    it "does not read past an unparsable hop" do
      client_ip("10.0.0.5", HTTP::Headers{"X-Forwarded-For" => "1.2.3.4, unknown"}).should eq("10.0.0.5")
    end

    it "matches IPv4-mapped IPv6 peers against IPv4 ranges" do
      headers = HTTP::Headers{"X-Forwarded-For" => "203.0.113.9"}
      client_ip("::ffff:10.0.0.5", headers).should eq("203.0.113.9")
      client_ip("::ffff:198.51.100.1", headers).should eq("::ffff:198.51.100.1")
    end
  end

  describe "startup validation" do
    it "raises on duplicate operationId" do
      expect_raises(Routewig::OpenApiParseError, /Duplicate operationId 'x'/) do
        Routewig::OpenApiParser.parse_yaml("paths:\n  /a:\n    get: {operationId: x}\n  /b:\n    get: {operationId: x}\n")
      end
    end

    it "raises when a shared handler has conflicting typed params" do
      expect_raises(Routewig::OpenApiParseError, /Conflicting parameter definitions/) do
        Routewig::CodeGenerator.generate_from_yaml(<<-YAML)
          paths:
            /a:
              get: {operationId: x}
            /b:
              get:
                operationId: y
                x-handler: x
                parameters: [{name: p, in: query, schema: {type: string}}]
          YAML
      end
    end

    it "raises on unresolvable parameter and requestBody refs" do
      [%(parameters: [{$ref: "#/components/parameters/None"}]), %(requestBody: {$ref: "#/components/requestBodies/None"})].each do |bad|
        expect_raises(Routewig::OpenApiParseError, /Unresolvable/) do
          Routewig::OpenApiParser.parse_yaml("paths:\n  /a:\n    post:\n      operationId: x\n      #{bad}\n")
        end
      end
    end

    it "accepts only OpenAPI 3.1.x" do
      paths = "paths:\n  /a:\n    get: {operationId: x}\n"
      ["3.1", "3.1.1", %("3.1.0")].each { |v| Routewig::OpenApiParser.parse_yaml("openapi: #{v}\n#{paths}").size.should eq(1) }
      ["3.0.3", "2.0", "3.10.0"].each do |v|
        expect_raises(Routewig::OpenApiParseError, /Unsupported OpenAPI version/) do
          Routewig::OpenApiParser.parse_yaml("openapi: #{v}\n#{paths}")
        end
      end
    end
  end
end
