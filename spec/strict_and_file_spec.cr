require "./spec_helper"

private def dispatch_raw(
  handler : HTTP::Handler,
  method : String,
  path : String,
  body : String | Bytes | Nil = nil,
  headers : HTTP::Headers? = nil,
) : Tuple(Int32, HTTP::Headers, String)
  io = IO::Memory.new
  body_io : IO? = case body
                  when String then IO::Memory.new(body)
                  when Bytes  then IO::Memory.new(body)
                  else             nil
                  end
  request = HTTP::Request.new(method, path, headers: headers || HTTP::Headers.new, body: body_io)
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  handler.call(context)
  response.close
  io.rewind
  parsed = HTTP::Client::Response.from_io(io)
  {parsed.status_code, parsed.headers, parsed.body}
end

private def build_multipart(boundary : String, parts : Array(NamedTuple(name: String, value: String | Bytes, filename: String?, content_type: String?))) : Bytes
  io = IO::Memory.new
  parts.each do |p|
    io << "--" << boundary << "\r\n"
    io << "Content-Disposition: form-data; name=\"" << p[:name] << "\""
    if fn = p[:filename]
      io << "; filename=\"" << fn << "\""
    end
    io << "\r\n"
    if ct = p[:content_type]
      io << "Content-Type: " << ct << "\r\n"
    end
    io << "\r\n"
    case v = p[:value]
    when String then io << v
    when Bytes  then io.write(v)
    end
    io << "\r\n"
  end
  io << "--" << boundary << "--\r\n"
  io.to_slice.dup
end

class StrictAndFileApi
  include Routewig::Router

  def initialize
    self.strict = true
    load_openapi_yaml(<<-YAML)
      openapi: 3.0.3
      paths:
        /users/{id}:
          get:
            operationId: get_user
            parameters:
              - name: id
                in: path
                required: true
                schema:
                  type: integer
              - name: verbose
                in: query
                required: false
                schema:
                  type: boolean
              - name: filter
                in: query
                required: false
                content:
                  application/json:
                    schema:
                      type: object
                      properties:
                        status:
                          type: string
                        limit:
                          type: integer
        /free-json:
          post:
            operationId: free_json
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
        /strict-json:
          post:
            operationId: strict_json
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
                    required:
                      - name
                      - nullable_req
                    properties:
                      name:
                        type: string
                      nullable_req:
                        type: ["integer", "null"]
                      note:
                        type: ["string", "null"]
                      count:
                        type: integer
                      label:
                        type: string
                      union_val:
                        type: ["string", "integer"]
        /form-null-check:
          get:
            operationId: form_null_check
            parameters:
              - name: req_str
                in: query
                required: true
                schema:
                  type: string
              - name: req_nullable_int
                in: query
                required: true
                schema:
                  type: ["integer", "null"]
              - name: opt_int
                in: query
                required: false
                schema:
                  type: integer
              - name: opt_union
                in: query
                required: false
                schema:
                  type: ["string", "integer"]
              - name: opt_nullable_int
                in: query
                required: false
                schema:
                  type: ["integer", "null"]
        /upload-icon:
          post:
            operationId: upload_icon
            x-max-body-size: 4096
            requestBody:
              required: true
              content:
                image/*:
                  schema:
                    type: string
                    format: binary
                application/octet-stream: {}
                multipart/form-data:
                  schema:
                    type: object
                    required:
                      - icon
                    properties:
                      icon:
                        type: string
                        format: binary
                      size:
                        type: integer
                      label:
                        type: string
        /upload-multi:
          post:
            operationId: upload_multi
            requestBody:
              required: true
              content:
                multipart/form-data:
                  schema:
                    type: object
                    required:
                      - subject
                    properties:
                      subject:
                        type: string
                      attachments:
                        type: array
                        items:
                          type: string
                          format: binary
    YAML
  end

  @[Routewig::Operation]
  def get_user(req : Routewig::Request)
    {200, {
      id:      req.int("id"),
      verbose: req.bool("verbose"),
      filter:  req.hash?("filter"),
    }}
  end

  @[Routewig::Operation]
  def free_json(req : Routewig::Request)
    {200, {body: req.permitted_body}}
  end

  @[Routewig::Operation]
  def strict_json(req : Routewig::Request)
    {200, {
      name:         req.str("name"),
      nullable_req: req.int?("nullable_req"),
      note:         req.str?("note"),
      count:        req.int("count"),
      label:        req.str("label"),
      union_val:    req.input["union_val"]?,
    }}
  end

  @[Routewig::Operation]
  def form_null_check(req : Routewig::Request)
    {200, {
      req_str:          req.str("req_str"),
      req_nullable_int: req.int?("req_nullable_int"),
      opt_int:          req.int("opt_int"),
      opt_union:        req.input["opt_union"]?,
      opt_nullable_int: req.int?("opt_nullable_int"),
    }}
  end

  @[Routewig::Operation]
  def upload_icon(req : Routewig::Request)
    file = req.file
    {200, {
      name:  file.name,
      type:  file.type,
      size:  file.size,
      hex:   file.body.hexstring,
      param: req.int?("size"),
      label: req.str?("label"),
    }}
  end

  @[Routewig::Operation]
  def upload_multi(req : Routewig::Request)
    files = req.files("attachments")
    {200, {
      subject: req.str("subject"),
      count:   files.size,
      files:   files.map { |f| {name: f.name, type: f.type, size: f.size} },
    }}
  end
end

describe "Routewig strict mode & UploadedFile" do
  describe "startup strict schema validation" do
    it "raises OpenApiParseError when parameter schema lacks type" do
      yaml = <<-YAML
        openapi: 3.0.3
        paths:
          /items:
            get:
              operationId: list_items
              parameters:
                - name: q
                  in: query
                  schema: {}
      YAML
      expect_raises(Routewig::OpenApiParseError, /missing 'type'/) do
        Routewig::OpenApiParser.parse_yaml(yaml, strict: true)
      end
    end

    it "raises OpenApiParseError when path parameter is missing from parameters definition" do
      yaml = <<-YAML
        openapi: 3.0.3
        paths:
          /items/{id}:
            get:
              operationId: get_item
      YAML
      expect_raises(Routewig::OpenApiParseError, /missing path parameter definition 'id'/) do
        Routewig::OpenApiParser.parse_yaml(yaml, strict: true)
      end
    end

    it "raises OpenApiParseError when array schema lacks items" do
      yaml = <<-YAML
        openapi: 3.0.3
        paths:
          /items:
            get:
              operationId: list_items
              parameters:
                - name: tags
                  in: query
                  schema:
                    type: array
      YAML
      expect_raises(Routewig::OpenApiParseError, /missing 'items'/) do
        Routewig::OpenApiParser.parse_yaml(yaml, strict: true)
      end
    end

    it "raises OpenApiParseError when JSON requestBody lacks schema or property type" do
      yaml_no_schema = <<-YAML
        openapi: 3.0.3
        paths:
          /items:
            post:
              operationId: create_item
              requestBody:
                content:
                  application/json: {}
      YAML
      expect_raises(Routewig::OpenApiParseError, /missing schema/) do
        Routewig::OpenApiParser.parse_yaml(yaml_no_schema, strict: true)
      end

      yaml_no_prop_type = <<-YAML
        openapi: 3.0.3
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
                        foo: {}
      YAML
      expect_raises(Routewig::OpenApiParseError, /missing 'type'/) do
        Routewig::OpenApiParser.parse_yaml(yaml_no_prop_type, strict: true)
      end
    end

    it "raises OpenApiParseError when OpenAPI 3.0 nullable keyword is used in strict mode" do
      yaml = <<-YAML
        openapi: 3.1.0
        paths:
          /items:
            get:
              operationId: list_items
              parameters:
                - name: q
                  in: query
                  schema:
                    type: string
                    nullable: true
      YAML
      expect_raises(Routewig::OpenApiParseError, /nullable/) do
        Routewig::OpenApiParser.parse_yaml(yaml, strict: true)
      end
    end

    it "allows object without properties as free-form JSON object and raw binary without schema" do
      yaml = <<-YAML
        openapi: 3.0.3
        paths:
          /free:
            post:
              operationId: free
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
          /bin:
            post:
              operationId: bin
              requestBody:
                content:
                  application/octet-stream: {}
                  image/*: {}
      YAML
      routes = Routewig::OpenApiParser.parse_yaml(yaml, strict: true)
      routes.size.should eq(2)
    end
  end

  describe "request-time strict validation" do
    it "accepts optional parameters when omitted and rejects unknown or mistyped parameters" do
      app = StrictAndFileApi.new
      app.strict?.should be_true
      app.unknown_param_policy.should eq(Routewig::UnknownParamPolicy::Reject)

      # Optional query params omitted -> 200 with zero-value normalization for non-null types
      status, _, body = dispatch_raw(app, "GET", "/users/42")
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["id"].as_i64.should eq(42)
      parsed["verbose"].as_bool.should be_false

      # Unknown query param -> 400
      dispatch_raw(app, "GET", "/users/42?unknown=1").first.should eq(400)

      # Wrong type for path / query -> 400
      dispatch_raw(app, "GET", "/users/abc").first.should eq(400)
      dispatch_raw(app, "GET", "/users/42?verbose=maybe").first.should eq(400)

      # Unexpected body on endpoint without requestBody -> 400
      headers = HTTP::Headers{"Content-Type" => "application/json"}
      dispatch_raw(app, "GET", "/users/42", body: %({"a":1}), headers: headers).first.should eq(400)
    end

    it "supports content: application/json in query parameters" do
      app = StrictAndFileApi.new
      q = URI.encode_www_form(%({"status":"active","limit":10}))
      status, _, body = dispatch_raw(app, "GET", "/users/7?filter=#{q}")
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["filter"]["status"].as_s.should eq("active")
      parsed["filter"]["limit"].as_i64.should eq(10)

      # Unknown key inside filter JSON -> 400 in strict mode
      q_extra = URI.encode_www_form(%({"status":"active","extra":true}))
      dispatch_raw(app, "GET", "/users/7?filter=#{q_extra}").first.should eq(400)

      # Invalid JSON -> 400
      dispatch_raw(app, "GET", "/users/7?filter=not-json").first.should eq(400)
    end

    it "allows arbitrary keys for object without properties, rejects non-object JSON" do
      app = StrictAndFileApi.new
      headers = HTTP::Headers{"Content-Type" => "application/json"}

      status, _, body = dispatch_raw(app, "POST", "/free-json", body: %({"any":1,"nested":{"ok":true}}), headers: headers)
      status.should eq(200)
      JSON.parse(body)["body"]["nested"]["ok"].as_bool.should be_true

      # Array instead of object -> 400
      dispatch_raw(app, "POST", "/free-json", body: %([1,2,3]), headers: headers).first.should eq(400)

      # Missing Content-Type in strict mode -> 400
      dispatch_raw(app, "POST", "/free-json", body: %({"a":1})).first.should eq(400)
    end

    it "supports OpenAPI 3.1 Union types, null rules, and zero-value normalization in JSON" do
      app = StrictAndFileApi.new
      headers = HTTP::Headers{"Content-Type" => "application/json"}

      # Required nullable field with null + omitted non-null optional fields -> zero-values filled
      status, _, body = dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":null,"note":null}), headers: headers)
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["name"].as_s.should eq("alice")
      parsed["nullable_req"].raw.should be_nil
      parsed["note"].raw.should be_nil
      parsed["count"].as_i64.should eq(0)
      parsed["label"].as_s.should eq("")
      parsed["union_val"].as_s.should eq("")

      # Union type accepts both string and integer
      status, _, body = dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":7,"union_val":123}), headers: headers)
      status.should eq(200)
      JSON.parse(body)["union_val"].as_i64.should eq(123)

      status, _, body = dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":7,"union_val":"hello"}), headers: headers)
      status.should eq(200)
      JSON.parse(body)["union_val"].as_s.should eq("hello")

      # Union type rejects boolean or null
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":7,"union_val":true}), headers: headers).first.should eq(400)
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":7,"union_val":null}), headers: headers).first.should eq(400)

      # Required nullable field missing key completely -> 400
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice"}), headers: headers).first.should eq(400)

      # Wrong type for ["integer", "null"] -> 400
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":"abc"}), headers: headers).first.should eq(400)

      # Explicit null for non-null optional field -> 400
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":1,"count":null}), headers: headers).first.should eq(400)

      # Unknown field -> 400
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":"alice","nullable_req":1,"extra":1}), headers: headers).first.should eq(400)

      # Non-nullable required field set to null -> 400
      dispatch_raw(app, "POST", "/strict-json", body: %({"name":null,"nullable_req":1}), headers: headers).first.should eq(400)
    end

    it "handles required/null/empty-string/zero-value rules for query parameters" do
      app = StrictAndFileApi.new

      # required nullable int with empty value -> allowed as nil; omitted non-null optionals -> zero values
      status, _, body = dispatch_raw(app, "GET", "/form-null-check?req_str=hi&req_nullable_int=")
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["req_str"].as_s.should eq("hi")
      parsed["req_nullable_int"].raw.should be_nil
      parsed["opt_int"].as_i64.should eq(0)
      parsed["opt_union"].as_s.should eq("")
      parsed["opt_nullable_int"].raw.should be_nil

      # required non-null string with empty value -> 400
      dispatch_raw(app, "GET", "/form-null-check?req_str=&req_nullable_int=1").first.should eq(400)

      # required nullable int with wrong type "abc" -> 400
      dispatch_raw(app, "GET", "/form-null-check?req_str=hi&req_nullable_int=abc").first.should eq(400)

      # optional union query param coerces integer and string properly
      status, _, body = dispatch_raw(app, "GET", "/form-null-check?req_str=hi&req_nullable_int=5&opt_union=99")
      status.should eq(200)
      JSON.parse(body)["opt_union"].as_i64.should eq(99)

      status, _, body = dispatch_raw(app, "GET", "/form-null-check?req_str=hi&req_nullable_int=5&opt_union=text")
      status.should eq(200)
      JSON.parse(body)["opt_union"].as_s.should eq("text")
    end
  end

  describe "UploadedFile unified binary handling" do
    it "populates UploadedFile from application/octet-stream with raw binary bytes" do
      app = StrictAndFileApi.new
      raw_bytes = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0x00]
      headers = HTTP::Headers{
        "Content-Type"        => "application/octet-stream",
        "Content-Disposition" => %(attachment; filename="avatar.bin"),
      }

      status, _, body = dispatch_raw(app, "POST", "/upload-icon", body: raw_bytes, headers: headers)
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["name"].as_s.should eq("avatar.bin")
      parsed["type"].as_s.should eq("application/octet-stream")
      parsed["size"].as_i64.should eq(10)
      parsed["hex"].as_s.should eq(raw_bytes.hexstring)
    end

    it "populates UploadedFile from image/* wildcard media type" do
      app = StrictAndFileApi.new
      png_bytes = Bytes[0x89, 0x50, 0x4E, 0x47]
      headers = HTTP::Headers{"Content-Type" => "image/png"}

      status, _, body = dispatch_raw(app, "POST", "/upload-icon", body: png_bytes, headers: headers)
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["name"].as_s.should eq("")
      parsed["type"].as_s.should eq("image/png")
      parsed["size"].as_i64.should eq(4)
      parsed["hex"].as_s.should eq(png_bytes.hexstring)
    end

    it "populates UploadedFile and typed text fields from multipart/form-data" do
      app = StrictAndFileApi.new
      boundary = "----RoutewigBoundary123"
      img_bytes = Bytes[0xFF, 0xD8, 0xFF, 0xE0]
      payload = build_multipart(boundary, [
        {name: "icon", value: img_bytes, filename: "me.jpg", content_type: "image/jpeg"},
        {name: "size", value: "128", filename: nil, content_type: nil},
        {name: "label", value: "profile", filename: nil, content_type: nil},
      ])
      headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{boundary}"}

      status, _, body = dispatch_raw(app, "POST", "/upload-icon", body: payload, headers: headers)
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["name"].as_s.should eq("me.jpg")
      parsed["type"].as_s.should eq("image/jpeg")
      parsed["size"].as_i64.should eq(4)
      parsed["hex"].as_s.should eq(img_bytes.hexstring)
      parsed["param"].as_i64.should eq(128)
      parsed["label"].as_s.should eq("profile")

      # Unknown field in strict multipart -> 400
      bad_payload = build_multipart(boundary, [
        {name: "icon", value: img_bytes, filename: "me.jpg", content_type: "image/jpeg"},
        {name: "unknown", value: "x", filename: nil, content_type: nil},
      ])
      dispatch_raw(app, "POST", "/upload-icon", body: bad_payload, headers: headers).first.should eq(400)

      # Mistyped text field in multipart -> 400
      bad_type = build_multipart(boundary, [
        {name: "icon", value: img_bytes, filename: "me.jpg", content_type: "image/jpeg"},
        {name: "size", value: "not-a-number", filename: nil, content_type: nil},
      ])
      dispatch_raw(app, "POST", "/upload-icon", body: bad_type, headers: headers).first.should eq(400)

      # Unsupported Content-Type -> 400
      dispatch_raw(app, "POST", "/upload-icon", body: "hello", headers: HTTP::Headers{"Content-Type" => "text/plain"}).first.should eq(400)
    end

    it "supports multiple uploaded files and empty array when none provided" do
      app = StrictAndFileApi.new
      boundary = "----RoutewigMulti456"
      headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{boundary}"}

      # Multiple attachments
      payload = build_multipart(boundary, [
        {name: "subject", value: "Hello", filename: nil, content_type: nil},
        {name: "attachments", value: Bytes[1, 2, 3], filename: "a.bin", content_type: "application/octet-stream"},
        {name: "attachments", value: Bytes[4, 5], filename: "b.png", content_type: "image/png"},
      ])
      status, _, body = dispatch_raw(app, "POST", "/upload-multi", body: payload, headers: headers)
      status.should eq(200)
      parsed = JSON.parse(body)
      parsed["subject"].as_s.should eq("Hello")
      parsed["count"].as_i64.should eq(2)
      parsed["files"][0]["name"].as_s.should eq("a.bin")
      parsed["files"][1]["name"].as_s.should eq("b.png")
      parsed["files"][1]["type"].as_s.should eq("image/png")

      # Zero attachments -> req.files returns empty array
      payload_no_files = build_multipart(boundary, [
        {name: "subject", value: "No files", filename: nil, content_type: nil},
      ])
      status, _, body = dispatch_raw(app, "POST", "/upload-multi", body: payload_no_files, headers: headers)
      status.should eq(200)
      JSON.parse(body)["count"].as_i64.should eq(0)
    end

    it "enforces x-max-body-size on binary uploads with 413" do
      app = StrictAndFileApi.new
      too_large = Bytes.new(5000, 0xAA_u8)
      headers = HTTP::Headers{"Content-Type" => "application/octet-stream"}

      dispatch_raw(app, "POST", "/upload-icon", body: too_large, headers: headers).first.should eq(413)
    end
  end
end
