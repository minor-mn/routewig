require "./spec_helper"

private def dispatch(
  handler : HTTP::Handler,
  method : String,
  path : String,
  body : String? = nil,
  content_type : String? = nil,
) : Tuple(Int32, String)
  io = IO::Memory.new
  headers = HTTP::Headers.new
  headers["Content-Type"] = content_type if content_type
  request = HTTP::Request.new(method, path, headers: headers, body: body)
  response = HTTP::Server::Response.new(io)
  handler.call(HTTP::Server::Context.new(request, response))
  response.close
  io.rewind
  parsed = HTTP::Client::Response.from_io(io)
  {parsed.status_code, parsed.body}
end

private FORM      = "application/x-www-form-urlencoded"
private JSON_TYPE = "application/json"

private def route_yaml(security : String) : String
  <<-YAML
    openapi: 3.1.0
    paths:
      /me:
        get:
          operationId: me
          security: #{security}
    YAML
end

private def body_yaml(schema : String) : String
  <<-YAML
    openapi: 3.1.0
    components:
      schemas:
        Name: {type: string}
    paths:
      /items:
        post:
          operationId: create_item
          requestBody:
            content:
              application/json:
                schema:
                  type: object
                  properties:
                    v: #{schema}
    YAML
end

class StrictEnforcementApi
  include Routewig::Router

  Routewig.define_params_yaml(<<-YAML)
    openapi: 3.1.0
    paths:
      /typed_form:
        post:
          operationId: typed_form
          requestBody:
            required: true
            content:
              application/json:
                schema: &fields
                  type: object
                  required: [name]
                  properties:
                    name: {type: string}
                    age: {type: integer}
              application/x-www-form-urlencoded:
                schema: *fields
    YAML

  def initialize
    load_openapi_yaml(<<-YAML)
      openapi: 3.1.0
      components:
        securitySchemes:
          queryKey: {type: apiKey, in: query, name: api_key}
      paths:
        /by_key:
          get:
            operationId: by_key
            security: [{queryKey: []}]
        /open:
          get:
            operationId: open_route
        /form:
          post:
            operationId: form
            requestBody:
              required: true
              content:
                application/x-www-form-urlencoded:
                  schema:
                    type: object
                    required: [name, age]
                    properties:
                      name: {type: string, minLength: 2}
                      age: {type: integer}
                      tags: {type: array, items: {type: string}, maxItems: 2}
                      note: {type: [string, "null"]}
                      size: {type: string, default: m}
        /typed_form:
          post:
            operationId: typed_form
            requestBody:
              required: true
              content:
                application/json:
                  schema: &fields
                    type: object
                    required: [name]
                    properties:
                      name: {type: string}
                      age: {type: integer}
                application/x-www-form-urlencoded:
                  schema: *fields
        /rules:
          post:
            operationId: rules
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
                    properties:
                      kind: {type: string, const: fixed}
                      maybe: {type: [string, "null"], const: x}
                      gt: {type: integer, exclusiveMinimum: 0, default: 1}
                      lt: {type: number, exclusiveMaximum: 10}
                      five: {type: integer, multipleOf: 5}
                      tenth: {type: number, multipleOf: 0.1}
                      list: {type: array, items: {type: integer}, minItems: 2, maxItems: 3, uniqueItems: true}
                      counts: {type: object, additionalProperties: {type: integer}}
        /upload:
          post:
            operationId: upload
            requestBody:
              content:
                multipart/form-data:
                  schema:
                    type: object
                    properties:
                      docs: {type: array, maxItems: 1, items: {type: string, format: binary}}
      YAML
    register_security("queryKey") { |_req, key, _scopes| key == "ok" }
  end

  def by_key(req : Routewig::Request)
    {200, req.input}
  end

  def open_route(req : Routewig::Request)
    {200, req.input}
  end

  def form(req : Routewig::Request)
    {200, req.input}
  end

  def rules(req : Routewig::Request)
    {200, req.input}
  end

  def upload(req : Routewig::Request)
    {200, {count: req.files("docs").size}}
  end

  def typed_form(params : TypedFormParams)
    {200, {name: params.name, age: params.age}}
  end
end

describe "Strict enforcement" do
  app = StrictEnforcementApi.new

  describe "security definitions" do
    it "raises on malformed security instead of making the route public" do
      ["{bearerAuth: []}", "[bearerAuth]", "bearerAuth", "null", "[{bearerAuth: read}]", "[{bearerAuth: [1]}]"].each do |bad|
        expect_raises(Routewig::OpenApiParseError, /security/) do
          Routewig::OpenApiParser.parse_yaml(route_yaml(bad))
        end
      end
    end

    it "raises on malformed top-level security" do
      expect_raises(Routewig::OpenApiParseError, /security/) do
        Routewig::OpenApiParser.parse_yaml("security: {bearerAuth: []}\npaths:\n  /me:\n    get: {operationId: me}\n")
      end
    end

    it "still accepts public and optional security" do
      Routewig::OpenApiParser.parse_yaml(route_yaml("[]"))[0].security.should be_empty
      Routewig::OpenApiParser.parse_yaml(route_yaml("[{}, {bearerAuth: []}]"))[0].security.size.should eq(2)
    end
  end

  it "accepts apiKey credentials in the query only on routes that use the scheme" do
    dispatch(app, "GET", "/by_key?api_key=ok").should eq({200, "{}"})
    dispatch(app, "GET", "/by_key?api_key=bad")[0].should eq(401)
    dispatch(app, "GET", "/by_key")[0].should eq(401)
    dispatch(app, "GET", "/by_key?api_key=ok&other=1")[0].should eq(400)
    dispatch(app, "GET", "/open?api_key=ok")[0].should eq(400)
  end

  describe "application/x-www-form-urlencoded" do
    it "coerces fields and applies defaults" do
      status, body = dispatch(app, "POST", "/form", "name=a%20b&age=3&tags=x&tags=y&note=", FORM)
      status.should eq(200)
      JSON.parse(body).should eq(JSON.parse(%({"name":"a b","age":3,"tags":["x","y"],"note":null,"size":"m"})))
    end

    it "rejects invalid forms" do
      ["", "zzz=1", "name=ab", "name=ab&age=x", "name=a&age=1", "name=&age=1", "name=ab&age=1&zzz=1",
       "name=ab&age=1&tags=a&tags=b&tags=c", "name=ab&age=%FF"].each do |bad|
        dispatch(app, "POST", "/form", bad, FORM)[0].should eq(400)
      end
    end

    it "shares typed params between JSON and form bodies" do
      expected = {200, %({"name":"bob","age":7})}
      dispatch(app, "POST", "/typed_form", "name=bob&age=7", FORM).should eq(expected)
      dispatch(app, "POST", "/typed_form", %({"name":"bob","age":7}), JSON_TYPE).should eq(expected)
    end
  end

  describe "schema constraints" do
    it "accepts values satisfying every constraint" do
      body = %({"kind":"fixed","maybe":"x","gt":1,"lt":9.9,"five":-10,"tenth":0.3,"list":[1,2],"counts":{"a":1}})
      dispatch(app, "POST", "/rules", body, JSON_TYPE)[0].should eq(200)
    end

    it "rejects values violating a constraint" do
      [
        %({"kind":"other"}), %({"maybe":null}), %({"gt":0}), %({"lt":10}), %({"five":7}), %({"tenth":0.35}),
        %({"list":[1]}), %({"list":[1,2,3,4]}), %({"list":[1,1]}), %({"counts":{"a":"x"}}),
      ].each do |bad|
        dispatch(app, "POST", "/rules", bad, JSON_TYPE)[0].should eq(400)
      end
    end

    it "enforces maxItems on multipart file arrays" do
      part = "--X\r\nContent-Disposition: form-data; name=\"docs\"; filename=\"a\"\r\n\r\nabc\r\n"
      type = "multipart/form-data; boundary=X"
      dispatch(app, "POST", "/upload", "#{part}--X--\r\n", type)[0].should eq(200)
      dispatch(app, "POST", "/upload", "#{part}#{part}--X--\r\n", type)[0].should eq(400)
    end

    it "raises at startup on keywords or values that cannot be enforced" do
      [
        %q<{type: string, pattern: "("}>,
        "{type: string, pattern: 1}",
        "{type: string, minLength: -1}",
        "{type: integer, exclusiveMinimum: true}",
        "{type: integer, multipleOf: 0}",
        "{type: string, enum: a}",
        "{type: string, anyOf: [{minLength: 1}]}",
        "{type: object, minProperties: 1}",
        "{type: object, additionalProperties: {minLength: 1}}",
        %q({$ref: "#/components/schemas/Name", maxLength: 3}),
      ].each do |bad|
        expect_raises(Routewig::OpenApiParseError) do
          Routewig::OpenApiParser.parse_yaml(body_yaml(bad))
        end
      end
    end

    it "allows annotations next to $ref" do
      Routewig::OpenApiParser.parse_yaml(body_yaml(%q({$ref: "#/components/schemas/Name", description: d}))).size.should eq(1)
    end
  end
end
