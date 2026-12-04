require "./spec_helper"

describe Routewig::RouteTable do
  it "matches static and dynamic routes without collision" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/users", "list_users"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200, body: "list") }
    )
    table.add(
      Routewig::RouteEntry.new("GET", "/users/{id}/info", "user_info"),
      ->(req : Routewig::Request) { Routewig::Response.new(200, body: "info:#{req.params["id"]}") }
    )

    m1 = table.match("GET", "/users")
    m1.should_not be_nil
    m1.not_nil!.route.entry.operation_id.should eq("list_users")
    m1.not_nil!.params.should be_empty

    m2 = table.match("GET", "/users/100/info")
    m2.should_not be_nil
    m2.not_nil!.route.entry.operation_id.should eq("user_info")
    m2.not_nil!.params["id"].should eq("100")

    # Trailing extra segments do not match and return nil (404)
    table.match("GET", "/users/100/info/email").should be_nil
    table.match("POST", "/users").should be_nil
  end

  it "prioritizes static segments over parameter segments" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/users/{id}", "show_user"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200, body: "id") }
    )
    table.add(
      Routewig::RouteEntry.new("GET", "/users/me", "show_me"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200, body: "me") }
    )

    me = table.match("GET", "/users/me")
    me.should_not be_nil
    me.not_nil!.route.entry.operation_id.should eq("show_me")

    other = table.match("GET", "/users/42")
    other.should_not be_nil
    other.not_nil!.route.entry.operation_id.should eq("show_user")
    other.not_nil!.params["id"].should eq("42")
  end

  it "enforces parameter regex constraints" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new(
        "GET",
        "/sns/users/{code}",
        "get_user",
        param_patterns: {"code" => /\A(?:[a-z0-9]{6})\z/}
      ),
      ->(_req : Routewig::Request) { Routewig::Response.new(200, body: "ok") }
    )

    table.match("GET", "/sns/users/abc123").should_not be_nil
    table.match("GET", "/sns/users/too_long_code").should be_nil
  end

  it "decodes percent-encoded path parameters after splitting segments" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/u/{id}", "show_user"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    m1 = table.match("GET", "/u/a%20b")
    m1.should_not be_nil
    m1.not_nil!.params["id"].should eq("a b")

    m2 = table.match("GET", "/u/a%2Fb")
    m2.should_not be_nil
    m2.not_nil!.params["id"].should eq("a/b")
  end

  it "does not match double slashes in dynamic paths" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/u/{id}", "show_user"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    table.match("GET", "//u//1").should be_nil
  end

  it "supports partial path templates like /files/{name}.json and HEAD fallback to GET" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/files/{name}.json", "get_json_file"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    m = table.match("GET", "/files/report.json")
    m.should_not be_nil
    m.not_nil!.params["name"].should eq("report")

    table.match("GET", "/files/report.txt").should be_nil

    head_m = table.match("HEAD", "/files/report.json")
    head_m.should_not be_nil
    head_m.not_nil!.route.entry.operation_id.should eq("get_json_file")
  end

  it "normalizes lowercase methods, whitespace, and trailing slashes" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/users/{id}/info", "user_info"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    m = table.match("get", " /users/42/info/ ")
    m.should_not be_nil
    m.not_nil!.route.entry.operation_id.should eq("user_info")
    m.not_nil!.params["id"].should eq("42")
  end

  it "backtracks cleanly across distinct param branches without leaking params" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/users/{user_id}/settings", "user_settings"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )
    table.add(
      Routewig::RouteEntry.new("GET", "/users/{id}/info", "user_info"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    m = table.match("GET", "/users/42/info")
    m.should_not be_nil
    m.not_nil!.route.entry.operation_id.should eq("user_info")
    m.not_nil!.params.should eq({"id" => "42"})
  end

  it "rejects invalid percent-encoding and decoded control characters" do
    table = Routewig::RouteTable.new
    table.add(
      Routewig::RouteEntry.new("GET", "/u/{id}", "show_user"),
      ->(_req : Routewig::Request) { Routewig::Response.new(200) }
    )

    expect_raises(Routewig::BadRequestError) do
      table.match("GET", "/u/%FF")
    end

    expect_raises(Routewig::BadRequestError) do
      table.match("GET", "/u/foo%00bar")
    end
  end
end
