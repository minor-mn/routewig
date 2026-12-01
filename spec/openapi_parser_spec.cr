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
end
