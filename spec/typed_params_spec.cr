require "./spec_helper"

private def dispatch_typed(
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

private def build_typed_multipart(boundary : String, parts : Array(NamedTuple(name: String, value: String | Bytes, filename: String?, content_type: String?))) : Bytes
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

TYPED_API_YAML = <<-YAML
openapi: 3.1.0
paths:
  /posts:
    get:
      operationId: list_posts
      parameters:
        - name: tags
          in: query
          required: false
          schema:
            type: array
            items:
              type: string
        - name: limit
          in: query
          required: false
          schema:
            type: integer
        - name: note
          in: query
          required: false
          schema:
            type: ["string", "null"]
        - name: union_val
          in: query
          required: false
          schema:
            type: ["string", "integer"]
  /free-payload:
    post:
      operationId: free_payload
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
  /avatars:
    post:
      operationId: upload_avatar
      requestBody:
        required: true
        content:
          image/*: {}
          application/octet-stream: {}
  /mail:
    post:
      operationId: send_mail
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

class TypedParamsApi
  include Routewig::Router

  Routewig.define_params_yaml(<<-YAML)
    openapi: 3.1.0
    paths:
      /posts:
        get:
          operationId: list_posts
          parameters:
            - name: tags
              in: query
              required: false
              schema:
                type: array
                items:
                  type: string
            - name: limit
              in: query
              required: false
              schema:
                type: integer
            - name: note
              in: query
              required: false
              schema:
                type: ["string", "null"]
            - name: union_val
              in: query
              required: false
              schema:
                type: ["string", "integer"]
      /free-payload:
        post:
          operationId: free_payload
          requestBody:
            required: true
            content:
              application/json:
                schema:
                  type: object
      /avatars:
        post:
          operationId: upload_avatar
          requestBody:
            required: true
            content:
              image/*: {}
              application/octet-stream: {}
      /mail:
        post:
          operationId: send_mail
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

  def initialize
    load_openapi_yaml(TYPED_API_YAML)
  end

  def list_posts(params : ListPostsParams)
    # Compile-time type checks!
    tags : Array(String) = params.tags
    limit : Int64 = params.limit
    note : String? = params.note
    union_val : String | Int64 = params.union_val

    {200, {
      tags:       tags,
      tags_type:  typeof(tags).name,
      limit:      limit,
      limit_type: typeof(limit).name,
      note:       note,
      union_val:  union_val,
      union_is_i: union_val.is_a?(Int64),
    }}
  end

  def free_payload(params : FreePayloadParams)
    body : Hash(String, JSON::Any) = params.body
    {200, {keys: body.keys, body: body}}
  end

  def upload_avatar(req : Routewig::Request, params : UploadAvatarParams)
    file : Routewig::UploadedFile = params.file
    {200, {
      method: req.method,
      name:   file.name,
      type:   file.type,
      size:   file.size,
      hex:    file.body.hexstring,
    }}
  end

  def send_mail(params : SendMailParams)
    subject : String = params.subject
    atts : Array(Routewig::UploadedFile) = params.attachments
    {200, {
      subject: subject,
      count:   atts.size,
      names:   atts.map(&.name),
      types:   atts.map(&.type),
    }}
  end
end

describe "Routewig compile-time TypedParams" do
  it "injects strongly-typed Params with zero-value Array(String) and Int64 on omitted optionals" do
    app = TypedParamsApi.new

    status, _, body = dispatch_typed(app, "GET", "/posts")
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["tags"].as_a.should eq([] of JSON::Any)
    parsed["tags_type"].as_s.should eq("Array(String)")
    parsed["limit"].as_i64.should eq(0)
    parsed["limit_type"].as_s.should eq("Int64")
    parsed["note"].raw.should be_nil
    parsed["union_val"].as_s.should eq("")
    parsed["union_is_i"].as_bool.should be_false

    # With values provided
    status, _, body = dispatch_typed(app, "GET", "/posts?tags=crystal&tags=openapi&limit=25&note=hi&union_val=42")
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["tags"].as_a.map(&.as_s).should eq(["crystal", "openapi"])
    parsed["limit"].as_i64.should eq(25)
    parsed["note"].as_s.should eq("hi")
    parsed["union_val"].as_i64.should eq(42)
    parsed["union_is_i"].as_bool.should be_true
  end

  it "injects free-form JSON object as Hash(String, JSON::Any)" do
    app = TypedParamsApi.new
    headers = HTTP::Headers{"Content-Type" => "application/json"}

    status, _, body = dispatch_typed(app, "POST", "/free-payload", body: %({"a":1,"b":"two"}), headers: headers)
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["body"]["a"].as_i64.should eq(1)
    parsed["body"]["b"].as_s.should eq("two")
  end

  it "injects UploadedFile on raw binary uploads alongside Request" do
    app = TypedParamsApi.new
    png = Bytes[0x89, 0x50, 0x4E, 0x47]
    headers = HTTP::Headers{
      "Content-Type"        => "image/png",
      "Content-Disposition" => %(attachment; filename="icon.png"),
    }

    status, _, body = dispatch_typed(app, "POST", "/avatars", body: png, headers: headers)
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["method"].as_s.should eq("POST")
    parsed["name"].as_s.should eq("icon.png")
    parsed["type"].as_s.should eq("image/png")
    parsed["size"].as_i64.should eq(4)
    parsed["hex"].as_s.should eq(png.hexstring)
  end

  it "injects Array(UploadedFile) and typed text fields on multipart/form-data" do
    app = TypedParamsApi.new
    boundary = "----TypedMultipart789"
    headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{boundary}"}

    payload = build_typed_multipart(boundary, [
      {name: "subject", value: "Report", filename: nil, content_type: nil},
      {name: "attachments", value: Bytes[1, 2], filename: "a.bin", content_type: "application/octet-stream"},
      {name: "attachments", value: Bytes[3, 4], filename: "b.png", content_type: "image/png"},
    ])
    status, _, body = dispatch_typed(app, "POST", "/mail", body: payload, headers: headers)
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["subject"].as_s.should eq("Report")
    parsed["count"].as_i64.should eq(2)
    parsed["names"].as_a.map(&.as_s).should eq(["a.bin", "b.png"])
    parsed["types"].as_a.map(&.as_s).should eq(["application/octet-stream", "image/png"])

    # Zero attachments -> empty Array(UploadedFile)
    payload_empty = build_typed_multipart(boundary, [
      {name: "subject", value: "No files", filename: nil, content_type: nil},
    ])
    status, _, body = dispatch_typed(app, "POST", "/mail", body: payload_empty, headers: headers)
    status.should eq(200)
    JSON.parse(body)["count"].as_i64.should eq(0)
  end

  it "raises OpenApiParseError when parameter name cannot be used as a Crystal method name" do
    ["user-id", "userId", "foo.bar", "123abc"].each do |bad_name|
      yaml = <<-YAML
        openapi: 3.1.0
        paths:
          /test:
            get:
              operationId: test_op
              parameters:
                - name: #{bad_name}
                  in: query
                  schema:
                    type: string
      YAML
      expect_raises(Routewig::OpenApiParseError, /Invalid parameter name/) do
        Routewig::CodeGenerator.generate_from_yaml(yaml)
      end
    end

    yaml_kw = <<-YAML
      openapi: 3.1.0
      paths:
        /test:
          get:
            operationId: test_op
            parameters:
              - name: type
                in: query
                schema:
                  type: string
    YAML
    expect_raises(Routewig::OpenApiParseError, /reserved keyword/) do
      Routewig::CodeGenerator.generate_from_yaml(yaml_kw)
    end
  end
end
