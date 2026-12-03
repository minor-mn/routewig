require "http/server"
require "json"

module Routewig
  # コントローラハンドラが返すレスポンスを表す構造体。
  #
  # ハンドラからは `{status, headers, body}` のタプルを返すだけで
  # 自動的に `Routewig::Response` へ変換される。
  struct Response
    property status : Int32
    property headers : Hash(String, Array(String))
    property body : String

    def initialize(
      @status : Int32 = 200,
      headers : Hash(String, String) | Hash(String, Array(String)) | Hash(String, String | Array(String)) | Nil = nil,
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

    def has_header?(key : String) : Bool
      @headers.each_key do |k|
        return true if k.compare(key, case_insensitive: true) == 0
      end
      false
    end

    # OpenAPI の `responses.<status>` 定義から未指定のヘッダ・Content-Type・デフォルトボディを補完する。
    # ハンドラや `on_error` が既に設定したヘッダやボディは上書きしない。
    def apply_spec(spec : ResponseSpec) : Response
      spec.default_headers.each do |k, v|
        set_header(k, v) unless has_header?(k)
      end
      if (ct = spec.content_type) && !has_header?("Content-Type")
        set_header("Content-Type", ct)
      end
      if @body.empty? && (default_body = spec.default_body)
        @body = default_body
      end
      self
    end

    def self.from(raw : Response) : Response
      raw
    end

    # `{200, {id: id}}` のようなヘッダ省略タプルを `Routewig::Response` へ変換する。
    def self.from(raw : Tuple(Int32, B)) : Response forall B
      status, raw_body = raw
      new(status, nil, serialize_body(raw_body))
    end

    # `{200, {"X-User" => id}, {id: id}}` のようなタプルを統一的に変換する。
    # ヘッダは Hash / NamedTuple / JSON 文字列 / Nil をサポートし、想定外の型はコンパイルエラーとする。
    # ボディは String はそのまま、Nil は空文字、その他の型は `to_json` でシリアライズする。
    def self.from(raw : Tuple(Int32, H, B)) : Response forall H, B
      status, raw_headers, raw_body = raw
      new(status, normalize_headers(raw_headers), serialize_body(raw_body))
    end

    private def self.serialize_body(raw_body) : String
      case raw_body
      when String
        raw_body
      when Nil
        ""
      else
        raw_body.to_json
      end
    end

    private def self.normalize_headers(raw_headers) : Hash(String, Array(String))
      case raw_headers
      when String
        parse_headers_json(raw_headers)
      when Nil
        {} of String => Array(String)
      when Hash(String, String)
        map = {} of String => Array(String)
        raw_headers.each do |k, v|
          map[k] = [v]
        end
        map
      when Hash(String, Array(String))
        map = {} of String => Array(String)
        raw_headers.each do |k, v|
          map[k] = v.dup
        end
        map
      when Hash(String, String | Array(String))
        map = {} of String => Array(String)
        raw_headers.each do |k, v|
          case v
          when Array(String)
            map[k] = v.dup
          when String
            map[k] = [v]
          end
        end
        map
      when NamedTuple
        map = {} of String => Array(String)
        raw_headers.each do |k, v|
          if v.is_a?(Array)
            map[k.to_s] = v.map(&.to_s)
          else
            map[k.to_s] = [v.to_s]
          end
        end
        map
      else
        raise_unsupported_header_type(raw_headers)
      end
    end

    private def self.raise_unsupported_header_type(raw_headers : T) : NoReturn forall T
      {% raise "Unsupported Routewig response header type: #{T}. Expected String (JSON), Hash(String, String), Hash(String, Array(String)), Hash(String, String | Array(String)), NamedTuple, or Nil." %}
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
