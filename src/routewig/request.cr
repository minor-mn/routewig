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

    @body_cache : String?

    def initialize(
      @context : HTTP::Server::Context,
      @params : Hash(String, String) = {} of String => String,
      @route : RouteEntry? = nil,
      @max_body_size : Int64? = DEFAULT_MAX_BODY_SIZE
    )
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
