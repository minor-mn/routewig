require "http/server"
require "json"

module Routewig
  class PayloadTooLargeError < Exception
  end

  class BadRequestError < Exception
  end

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

  class Request
    DEFAULT_MAX_BODY_SIZE = 1_i64 * 1024 * 1024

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
      @max_body_size : Int64? = DEFAULT_MAX_BODY_SIZE,
    )
    end

    def __routewig_set_input__(input : Hash(String, JSON::Any)) : Nil
      @input = input
    end

    def __routewig_set_permitted_body__(body : JSON::Any) : Nil
      @permitted_body = body
    end

    def str?(key : String) : String?
      @input[key]?.try(&.as_s?)
    end

    def str(key : String) : String
      str?(key) || raise BadRequestError.new("Missing or invalid string parameter: #{key}")
    end

    def int?(key : String) : Int64?
      @input[key]?.try(&.as_i64?)
    end

    def int(key : String) : Int64
      int?(key) || raise BadRequestError.new("Missing or invalid integer parameter: #{key}")
    end

    def int32?(key : String) : Int32?
      if v = int?(key)
        return nil if v < Int32::MIN || v > Int32::MAX
        v.to_i32
      end
    end

    def int32(key : String) : Int32
      int32?(key) || raise BadRequestError.new("Missing or invalid int32 parameter: #{key}")
    end

    def float?(key : String) : Float64?
      if val = @input[key]?
        case raw = val.raw
        when Float64 then raw
        when Int64   then raw.to_f64
        else              nil
        end
      end
    end

    def float(key : String) : Float64
      float?(key) || raise BadRequestError.new("Missing or invalid number parameter: #{key}")
    end

    def bool?(key : String) : Bool?
      @input[key]?.try(&.as_bool?)
    end

    def bool(key : String) : Bool
      v = bool?(key)
      raise BadRequestError.new("Missing or invalid boolean parameter: #{key}") if v.nil?
      v
    end

    def array?(key : String) : Array(JSON::Any)?
      @input[key]?.try(&.as_a?)
    end

    def hash?(key : String) : Hash(String, JSON::Any)?
      @input[key]?.try(&.as_h?)
    end

    def set_auth(value : T, scheme : String? = nil, credential : String? = nil) : Nil forall T
      @auth_box = TypedAuthBox(T).new(value)
      @auth_scheme = scheme if scheme
      @auth_credential = credential if credential
    end

    def __routewig_set_auth_meta__(scheme : String, credential : String) : Nil
      @auth_scheme = scheme
      @auth_credential = credential
    end

    def __routewig_clear_auth__ : Nil
      @auth_box = nil
      @auth_scheme = nil
      @auth_credential = nil
    end

    def authenticated? : Bool
      !@auth_box.nil? || !@auth_scheme.nil?
    end

    def auth?(type : T.class) : T? forall T
      if box = @auth_box
        box.is_a?(TypedAuthBox(T)) ? box.value : nil
      end
    end

    def auth!(type : T.class) : T forall T
      auth?(type) || raise UnauthorizedError.new("unauthorized")
    end

    def bearer_token : String?
      raw = headers["Authorization"]?
      return nil unless raw
      if m = raw.strip.match(/\ABearer\s+(\S+)\z/i)
        m[1]
      end
    end

    def wrap_body_io! : Nil
      limit = @max_body_size
      return unless limit
      if io = @context.request.body
        unless io.is_a?(LimitedIO)
          @context.request.body = LimitedIO.new(io, limit)
        end
      end
    end

    def body_limit_exceeded? : Bool
      if io = @context.request.body
        return io.exceeded? if io.is_a?(LimitedIO)
      end
      false
    end

    def param_i32?(name : String) : Int32?
      @params[name]?.try(&.to_i32?)
    end

    def param_i32!(name : String) : Int32
      param_i32?(name) || raise BadRequestError.new("Invalid integer parameter: #{name}")
    end

    def param_i64?(name : String) : Int64?
      @params[name]?.try(&.to_i64?)
    end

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

    def json : JSON::Any?
      raw = body
      return nil if raw.empty?
      JSON.parse(raw)
    rescue JSON::ParseException
      nil
    end
  end
end
