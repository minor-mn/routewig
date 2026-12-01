require "http/server"
require "json"

module Routewig
  # コントローラハンドラが返すレスポンスを表す構造体。
  #
  # ハンドラからは `{status, headers_json, body}` などのタプルを返すだけで
  # 自動的に `Routewig::Response` へ変換される。
  struct Response
    property status : Int32
    property headers : Hash(String, Array(String))
    property body : String

    def initialize(
      @status : Int32 = 200,
      headers : Hash(String, String) | Hash(String, Array(String)) | Nil = nil,
      @body : String = ""
    )
      @headers = {} of String => Array(String)
      if headers
        headers.each do |k, v|
          case v
          when Array(String)
            @headers[k] = v.dup
          when String
            @headers[k] = [v]
          end
        end
      end
    end

    def set_header(key : String, value : String) : Nil
      @headers[key] = [value]
    end

    def add_header(key : String, value : String) : Nil
      (@headers[key] ||= [] of String) << value
    end

    def self.from(raw : Response) : Response
      raw
    end

    # `{200, "{\"Cache-Control\":\"no-store\"}", body}` や Hash / NamedTuple / Nil を統一的に変換する。
    # 想定外のヘッダ型はコンパイルエラーとし、文字列 JSON のパース失敗時のみ安全にフォールバックする。
    def self.from(raw : Tuple(Int32, T, String)) : Response forall T
      status, raw_headers, body = raw
      {% if T == String %}
        new(status, parse_headers_json(raw_headers), body)
      {% elsif T == Hash(String, String) || T == Hash(String, Array(String)) %}
        new(status, raw_headers, body)
      {% elsif T < NamedTuple %}
        map = {} of String => Array(String)
        raw_headers.each do |k, v|
          if v.is_a?(Array)
            map[k.to_s] = v.map(&.to_s)
          else
            map[k.to_s] = [v.to_s]
          end
        end
        new(status, map, body)
      {% elsif T == Nil %}
        new(status, nil, body)
      {% else %}
        {% raise "Unsupported Routewig response header type: #{T}. Expected String (JSON), Hash(String, String), Hash(String, Array(String)), NamedTuple, or Nil." %}
      {% end %}
    end

    def self.parse_headers_json(json_str : String) : Hash(String, Array(String))
      headers = {} of String => Array(String)
      trimmed = json_str.strip
      return headers if trimmed.empty? || trimmed == "{}"

      parsed = JSON.parse(trimmed)
      if obj = parsed.as_h?
        obj.each do |k, v|
          if arr = v.as_a?
            headers[k.to_s] = arr.map(&.to_s)
          else
            headers[k.to_s] = [v.to_s]
          end
        end
      end
      headers
    rescue JSON::ParseException
      {} of String => Array(String)
    end

    def write_to(
      http_response : HTTP::Server::Response,
      default_headers : Hash(String, String)? = nil,
      head_request : Bool = false
    ) : Nil
      http_response.status_code = @status

      if defaults = default_headers
        defaults.each do |k, v|
          http_response.headers[k] = v unless http_response.headers.has_key?(k)
        end
      end

      @headers.each do |k, values|
        next if values.empty?
        http_response.headers[k] = values.first
        values[1..].each do |extra|
          http_response.headers.add(k, extra)
        end
      end

      if !http_response.headers.has_key?("Content-Type") && !@body.empty?
        http_response.content_type = "application/json; charset=utf-8"
      end

      http_response.print(@body) unless head_request || @body.empty?
    end
  end
end
