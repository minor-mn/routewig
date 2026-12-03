require "http/server"
require "json"

module Routewig
  # リクエストボディが設定された上限を超えた場合に発生する例外。
  class PayloadTooLargeError < Exception
  end

  # パスの不正なエンコーディングやパラメータ変換失敗など、クライアント起因の不正リクエスト例外（400）。
  class BadRequestError < Exception
  end

  # 読み込みバイト数をカウントし、上限を超えた瞬間に `PayloadTooLargeError` を発生させる IO ラッパー。
  class LimitedIO < IO
    getter max_bytes : Int64
    getter bytes_read : Int64 = 0_i64
    getter? exceeded : Bool = false

    def initialize(@inner : IO, @max_bytes : Int64)
    end

    def read(slice : Bytes) : Int32
      n = @inner.read(slice)
      if n > 0
        @bytes_read += n
        if @bytes_read > @max_bytes
          @exceeded = true
          raise PayloadTooLargeError.new("Request body exceeds #{@max_bytes} bytes")
        end
      end
      n
    end

    def write(slice : Bytes) : NoReturn
      raise IO::Error.new("Cannot write to read-only LimitedIO")
    end
  end

  # リクエスト情報をラップし、パスパラメータや JSON ボディへの安全なアクセスを提供する。
  class Request
    DEFAULT_MAX_BODY_SIZE = 1_i64 * 1024 * 1024 # 1 MiB

    getter context : HTTP::Server::Context
    getter params : Hash(String, String)
    getter route : RouteEntry?
    getter max_body_size : Int64?
    getter auth_scheme : String?
    getter auth_credential : String?
    getter input : Hash(String, JSON::Any) = {} of String => JSON::Any
    getter permitted_body : JSON::Any?

    @body_cache : String?
    @auth_box : AuthBox?

    def initialize(
      @context : HTTP::Server::Context,
      @params : Hash(String, String) = {} of String => String,
      @route : RouteEntry? = nil,
      @max_body_size : Int64? = DEFAULT_MAX_BODY_SIZE
    )
    end

    # :nodoc:
    def __routewig_set_input__(input : Hash(String, JSON::Any)) : Nil
      @input = input
    end

    # :nodoc:
    def __routewig_set_permitted_body__(body : JSON::Any) : Nil
      @permitted_body = body
    end

    # OpenAPI でパース・検証済みの入力パラメータから文字列を取得する（未指定・型不一致は nil）。
    def str?(key : String) : String?
      @input[key]?.try(&.as_s?)
    end

    # OpenAPI でパース・検証済みの入力パラメータから文字列を取得する（未指定・型不一致は 400）。
    def str(key : String) : String
      str?(key) || raise BadRequestError.new("Missing or invalid string parameter: #{key}")
    end

    # OpenAPI でパース・検証済みの入力パラメータから Int64 を取得する。
    def int?(key : String) : Int64?
      @input[key]?.try(&.as_i64?)
    end

    # OpenAPI でパース・検証済みの入力パラメータから Int64 を取得する（未指定・型不一致は 400）。
    def int(key : String) : Int64
      int?(key) || raise BadRequestError.new("Missing or invalid integer parameter: #{key}")
    end

    # OpenAPI でパース・検証済みの入力パラメータから Int32 を取得する。
    def int32?(key : String) : Int32?
      if v = int?(key)
        return nil if v < Int32::MIN || v > Int32::MAX
        v.to_i32
      end
    end

    # OpenAPI でパース・検証済みの入力パラメータから Int32 を取得する（未指定・範囲外は 400）。
    def int32(key : String) : Int32
      int32?(key) || raise BadRequestError.new("Missing or invalid int32 parameter: #{key}")
    end

    # OpenAPI でパース・検証済みの入力パラメータから Float64 を取得する。
    def float?(key : String) : Float64?
      if val = @input[key]?
        case raw = val.raw
        when Float64 then raw
        when Int64   then raw.to_f64
        else              nil
        end
      end
    end

    # OpenAPI でパース・検証済みの入力パラメータから Float64 を取得する（未指定・型不一致は 400）。
    def float(key : String) : Float64
      float?(key) || raise BadRequestError.new("Missing or invalid number parameter: #{key}")
    end

    # OpenAPI でパース・検証済みの入力パラメータから Bool を取得する。
    def bool?(key : String) : Bool?
      @input[key]?.try(&.as_bool?)
    end

    # OpenAPI でパース・検証済みの入力パラメータから Bool を取得する（未指定・型不一致は 400）。
    def bool(key : String) : Bool
      v = bool?(key)
      raise BadRequestError.new("Missing or invalid boolean parameter: #{key}") if v.nil?
      v
    end

    # OpenAPI でパース・検証済みの入力パラメータから配列を取得する。
    def array?(key : String) : Array(JSON::Any)?
      @input[key]?.try(&.as_a?)
    end

    # OpenAPI でパース・検証済みの入力パラメータからオブジェクトを取得する。
    def hash?(key : String) : Hash(String, JSON::Any)?
      @input[key]?.try(&.as_h?)
    end

    # 認証ハンドラが解決した任意の型（struct / class / プリミティブ）をリクエストに紐づける。
    def set_auth(value : T, scheme : String? = nil, credential : String? = nil) : Nil forall T
      @auth_box = TypedAuthBox(T).new(value)
      @auth_scheme = scheme if scheme
      @auth_credential = credential if credential
    end

    # :nodoc:
    def __routewig_set_auth_meta__(scheme : String, credential : String) : Nil
      @auth_scheme = scheme
      @auth_credential = credential
    end

    # :nodoc:
    def __routewig_clear_auth__ : Nil
      @auth_box = nil
      @auth_scheme = nil
      @auth_credential = nil
    end

    def authenticated? : Bool
      !@auth_box.nil? || !@auth_scheme.nil?
    end

    # 紐づけられた認証オブジェクトを型安全に取り出す（未認証または型不一致時は `nil`）。
    def auth?(type : T.class) : T? forall T
      if box = @auth_box
        box.is_a?(TypedAuthBox(T)) ? box.value : nil
      end
    end

    # 紐づけられた認証オブジェクトを型安全に取り出す（未認証または型不一致時は `UnauthorizedError` -> 401）。
    def auth!(type : T.class) : T forall T
      auth?(type) || raise UnauthorizedError.new("unauthorized")
    end

    # `Authorization: Bearer <token>` からトークンを取り出す便利ヘルパー。
    def bearer_token : String?
      raw = headers["Authorization"]?
      return nil unless raw
      if m = raw.strip.match(/\ABearer\s+(\S+)\z/i)
        m[1]
      end
    end

    # `context.request.body` 自体を `LimitedIO` でラップし、直接参照されても上限を強制する。
    def wrap_body_io! : Nil
      limit = @max_body_size
      return unless limit
      if io = @context.request.body
        unless io.is_a?(LimitedIO)
          @context.request.body = LimitedIO.new(io, limit)
        end
      end
    end

    # ハンドラが `PayloadTooLargeError` を握りつぶした場合でも上限超過を検知できるようにする。
    def body_limit_exceeded? : Bool
      if io = @context.request.body
        return io.exceeded? if io.is_a?(LimitedIO)
      end
      false
    end

    # パスパラメータを安全に `Int32` へ変換する（不正・オーバーフロー時は `nil`）。
    def param_i32?(name : String) : Int32?
      @params[name]?.try(&.to_i32?)
    end

    # パスパラメータを `Int32` へ変換する（不正・オーバーフロー時は `BadRequestError` -> 400）。
    def param_i32!(name : String) : Int32
      param_i32?(name) || raise BadRequestError.new("Invalid integer parameter: #{name}")
    end

    # パスパラメータを安全に `Int64` へ変換する（不正・オーバーフロー時は `nil`）。
    def param_i64?(name : String) : Int64?
      @params[name]?.try(&.to_i64?)
    end

    # パスパラメータを `Int64` へ変換する（不正・オーバーフロー時は `BadRequestError` -> 400）。
    def param_i64!(name : String) : Int64
      param_i64?(name) || raise BadRequestError.new("Invalid integer parameter: #{name}")
    end

    def method : String
      @context.request.method
    end

    def path : String
      @context.request.path
    end

    def headers : HTTP::Headers
      @context.request.headers
    end

    def query : HTTP::Params
      @context.request.query_params
    end

    def body : String
      if cached = @body_cache
        return cached
      end

      wrap_body_io!
      raw = @context.request.body.try(&.gets_to_end) || ""
      @body_cache = raw
      raw
    end

    # リクエストボディを JSON として安全にパースする（不正な JSON や空ボディは nil を返す）。
    def json : JSON::Any?
      raw = body
      return nil if raw.empty?
      JSON.parse(raw)
    rescue JSON::ParseException
      nil
    end
  end
end
