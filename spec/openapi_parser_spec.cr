require "./spec_helper"

describe Routewig::OpenApiParser do
  it "parses standard OpenAPI 3.x YAML" do
    yaml = <<-YAML
      openapi: 3.0.3
      info:
        title: Sample API
        version: 1.0.0
      paths:
        /users:
          get:
            operationId: listUsers
            tags:
              - users
            responses:
              "200":
                description: ok
        /users/{code}/info:
          parameters:
            - name: code
              in: path
              required: true
              schema:
                type: string
                pattern: "[a-z0-9]{6}"
          get:
            operationId: get_user_info
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    routes.size.should eq(2)

    routes[0].method.should eq("GET")
    routes[0].path.should eq("/users")
    routes[0].operation_id.should eq("listUsers")
    routes[0].tags.should eq(["users"])

    routes[1].method.should eq("GET")
    routes[1].path.should eq("/users/{code}/info")
    routes[1].operation_id.should eq("get_user_info")
    routes[1].param_patterns["code"].matches?("abc123").should be_true
    routes[1].param_patterns["code"].matches?("ABC").should be_false
  end

  it "tolerates minimal or incomplete YAML without raising" do
    yaml = <<-YAML
      paths:
        /healthz:
          get: {}
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    routes.size.should eq(1)
    routes[0].method.should eq("GET")
    routes[0].path.should eq("/healthz")
    routes[0].operation_id.should eq("get_healthz")
  end

  it "returns empty array on broken YAML, empty string, or missing file in lenient mode, and raises in strict mode" do
    Routewig::OpenApiParser.parse_yaml("").should eq([] of Routewig::RouteEntry)
    Routewig::OpenApiParser.parse_yaml("{{broken: [yaml").should eq([] of Routewig::RouteEntry)
    Routewig::OpenApiParser.parse_file("/nonexistent/path/openapi.yml").should eq([] of Routewig::RouteEntry)

    expect_raises(Routewig::OpenApiParseError) do
      Routewig::OpenApiParser.parse_yaml("{{broken: [yaml", strict: true)
    end
    expect_raises(Routewig::OpenApiParseError) do
      Routewig::OpenApiParser.parse_file("/nonexistent/path/openapi.yml", strict: true)
    end
  end

  it "anchors alternation regexes across the entire segment" do
    yaml = <<-YAML
      paths:
        /items/{key}:
          parameters:
            - name: key
              in: path
              required: true
              schema:
                type: string
                pattern: "^a|b$"
          get:
            operationId: get_item
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    pattern = routes[0].param_patterns["key"]
    pattern.matches?("a").should be_true
    pattern.matches?("b").should be_true
    pattern.matches?("xxb").should be_false
    pattern.matches?("ax").should be_false
  end

  it "supports base_path prefixing" do
    yaml = <<-YAML
      paths:
        /healthz:
          get:
            operationId: healthz
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml, base_path: "/sns")
    routes[0].path.should eq("/sns/healthz")
  end

  it "extracts response Content-Type and default/const headers including local $ref and range fallbacks" do
    yaml = <<-YAML
      openapi: 3.1.0
      components:
        headers:
          NoStore:
            schema:
              type: string
              default: no-store
        responses:
          PlainOk:
            description: ok
            headers:
              Cache-Control:
                $ref: "#/components/headers/NoStore"
              X-Version:
                schema:
                  type: string
                  const: "v1"
              X-Dynamic:
                schema:
                  type: string
            content:
              text/plain:
                schema:
                  type: string
      paths:
        /ping:
          get:
            operationId: ping
            responses:
              "200":
                $ref: "#/components/responses/PlainOk"
              "2XX":
                description: other 2xx
                headers:
                  X-Range:
                    schema:
                      type: string
                      default: "2xx"
              default:
                description: fallback
                headers:
                  X-Fallback:
                    schema:
                      type: string
                      default: "yes"
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    entry = routes[0]

    spec200 = entry.response_spec_for(200).not_nil!
    spec200.content_type.should eq("text/plain")
    spec200.default_headers.should eq({"Cache-Control" => "no-store", "X-Version" => "v1"})

    spec201 = entry.response_spec_for(201).not_nil!
    spec201.content_type.should be_nil
    spec201.default_headers.should eq({"X-Range" => "2xx"})

    spec500 = entry.response_spec_for(500).not_nil!
    spec500.default_headers.should eq({"X-Fallback" => "yes"})
  end

  it "parses components.securitySchemes and top-level/operation security inheritance" do
    yaml = <<-YAML
      openapi: 3.0.3
      components:
        securitySchemes:
          bearerAuth:
            type: http
            scheme: Bearer
            bearerFormat: JWT
          internalKey:
            type: apiKey
            in: header
            name: X-Internal-Token
      security:
        - bearerAuth: []
      paths:
        /healthz:
          get:
            operationId: healthz
            security: []
        /me:
          get:
            operationId: get_me
        /optional:
          post:
            operationId: optional_op
            security:
              - {}
              - bearerAuth: []
        /internal:
          post:
            operationId: internal_op
            security:
              - internalKey: []
    YAML

    result = Routewig::OpenApiParser.parse_yaml_with_warnings(yaml)
    result.security_schemes.keys.should eq(["bearerAuth", "internalKey"])
    result.security_schemes["bearerAuth"].scheme.should eq("bearer")
    result.security_schemes["internalKey"].in_location.should eq("header")
    result.security_schemes["internalKey"].param_name.should eq("X-Internal-Token")

    by_op = result.routes.to_h { |r| {r.operation_id, r} }
    by_op["healthz"].security.should be_empty
    by_op["get_me"].security.should eq([{"bearerAuth" => [] of String}])
    by_op["optional_op"].security.should eq([{} of String => Array(String), {"bearerAuth" => [] of String}])
    by_op["internal_op"].security.should eq([{"internalKey" => [] of String}])
  end

  it "extracts default response bodies for JSON and plain text while ignoring example-only schemas" do
    yaml = <<-YAML
      openapi: 3.0.3
      components:
        responses:
          NotFoundJson:
            description: not found
            content:
              application/json:
                schema:
                  type: object
                  properties:
                    message:
                      type: string
                      default: User not found
          NotFoundText:
            description: not found text
            content:
              text/plain:
                schema:
                  type: string
                  default: User not found
          ExampleOnly:
            description: doc example only
            content:
              application/json:
                schema:
                  type: object
                  properties:
                    message:
                      type: string
                      example: Documentation example
      paths:
        /users/{id}:
          get:
            operationId: get_user
            responses:
              "404":
                $ref: "#/components/responses/NotFoundJson"
              "410":
                $ref: "#/components/responses/NotFoundText"
              "400":
                $ref: "#/components/responses/ExampleOnly"
              "500":
                description: internal error
                content:
                  application/problem+json:
                    schema:
                      type: object
                      default:
                        title: Internal Server Error
                        status: 500
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    entry = routes[0]

    entry.response_spec_for(404).not_nil!.default_body.should eq(%({"message":"User not found"}))
    entry.response_spec_for(410).not_nil!.default_body.should eq("User not found")
    entry.response_spec_for(400).not_nil!.default_body.should be_nil
    entry.response_spec_for(500).not_nil!.default_body.should eq(%({"title":"Internal Server Error","status":500}))
  end

  it "prioritizes x-handler over operationId so alias routes can keep unique operationIds" do
    yaml = <<-YAML
      openapi: 3.0.3
      paths:
        /healthz:
          get:
            operationId: healthz_root
            x-handler: healthz
            responses:
              "200":
                description: OK
    YAML

    routes = Routewig::OpenApiParser.parse_yaml(yaml)
    routes.size.should eq(1)
    routes[0].operation_id.should eq("healthz")
  end
end
