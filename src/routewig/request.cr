require "http/server"
require "json"
require "socket"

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

  struct TrustedProxy
    DEFAULT_LOCAL_CIDRS = [
      "127.0.0.0/8",
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16",
      "::1/128",
      "fc00::/7",
      "fe80::/10",
    ]

    DEFAULT_LOCAL = DEFAULT_LOCAL_CIDRS.compact_map { |cidr| TrustedProxy.parse?(cidr) }

    getter raw : String
    @ipv6 : Bool
    @v4_network : UInt32
    @v4_mask : UInt32
    @v6_network : StaticArray(UInt8, 16)
    @v6_prefix : Int32

    def self.parse?(spec : String) : TrustedProxy?
      trimmed = spec.strip
      return nil if trimmed.empty?

      if slash_idx = trimmed.index('/')
        ip_part = trimmed[0...slash_idx]
        prefix_part = trimmed[(slash_idx + 1)..]
        prefix = prefix_part.to_i32?
        return nil unless prefix
      else
        ip_part = trimmed
        prefix = nil
      end

      if v4 = parse_ipv4(ip_part)
        p = prefix || 32
        return nil if p < 0 || p > 32
        mask = p == 0 ? 0_u32 : (0xFFFF_FFFF_u32 << (32 - p))
        return new(trimmed, false, v4 & mask, mask, StaticArray(UInt8, 16).new(0_u8), 0)
      end

      if v6 = parse_ipv6(ip_part)
        p = prefix || 128
        return nil if p < 0 || p > 128
        return new(trimmed, true, 0_u32, 0_u32, mask_ipv6(v6, p), p)
      end

      nil
    end

    def self.valid_ip?(ip : String) : Bool
      !parse_ipv4(ip).nil? || !parse_ipv6(ip).nil?
    end

    def initialize(
      @raw : String,
      @ipv6 : Bool,
      @v4_network : UInt32,
      @v4_mask : UInt32,
      @v6_network : StaticArray(UInt8, 16),
      @v6_prefix : Int32,
    )
    end

    def matches?(ip : String) : Bool
      if @ipv6
        if bytes = TrustedProxy.parse_ipv6(ip)
          return TrustedProxy.mask_ipv6(bytes, @v6_prefix) == @v6_network
        end
        false
      else
        if v4 = TrustedProxy.parse_ipv4(ip) || TrustedProxy.parse_mapped_ipv4(ip)
          return (v4 & @v4_mask) == @v4_network
        end
        false
      end
    end

    def self.parse_ipv4(ip : String) : UInt32?
      return nil if ip.empty? || ip.includes?('\0')
      buf = StaticArray(UInt8, 4).new(0_u8)
      return nil unless LibC.inet_pton(LibC::AF_INET, ip, buf.to_unsafe.as(Void*)) == 1
      (buf[0].to_u32 << 24) | (buf[1].to_u32 << 16) | (buf[2].to_u32 << 8) | buf[3].to_u32
    end

    def self.parse_ipv6(ip : String) : StaticArray(UInt8, 16)?
      return nil if ip.empty? || ip.includes?('\0')
      buf = StaticArray(UInt8, 16).new(0_u8)
      return nil unless LibC.inet_pton(LibC::AF_INET6, ip, buf.to_unsafe.as(Void*)) == 1
      buf
    end

    # Extracts the IPv4 part of an IPv4-mapped IPv6 address (`::ffff:a.b.c.d`),
    # which is how dual-stack sockets report IPv4 peers.
    def self.parse_mapped_ipv4(ip : String) : UInt32?
      bytes = parse_ipv6(ip)
      return nil unless bytes
      10.times { |i| return nil unless bytes[i] == 0_u8 }
      return nil unless bytes[10] == 0xFF_u8 && bytes[11] == 0xFF_u8
      (bytes[12].to_u32 << 24) | (bytes[13].to_u32 << 16) | (bytes[14].to_u32 << 8) | bytes[15].to_u32
    end

    def self.mask_ipv6(bytes : StaticArray(UInt8, 16), prefix : Int32) : StaticArray(UInt8, 16)
      out = StaticArray(UInt8, 16).new(0_u8)
      full_bytes = prefix // 8
      rem_bits = prefix % 8
      i = 0
      while i < full_bytes
        out[i] = bytes[i]
        i += 1
      end
      if rem_bits > 0 && full_bytes < 16
        mask = (0xFF_u8 << (8 - rem_bits))
        out[full_bytes] = bytes[full_bytes] & mask
      end
      out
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
    getter permitted_body : JSON::Any?

    @input : Hash(String, JSON::Any)?
    @files : Hash(String, Array(UploadedFile))?
    @body_file : UploadedFile?
    @body_cache : String?
    @auth_box : AuthBox?
    @trusted_proxies : Array(TrustedProxy)?

    def initialize(
      @context : HTTP::Server::Context,
      @params : Hash(String, String) = {} of String => String,
      @route : RouteEntry? = nil,
      @max_body_size : Int64? = DEFAULT_MAX_BODY_SIZE,
      @trusted_proxies : Array(TrustedProxy)? = nil,
    )
    end

    def input : Hash(String, JSON::Any)
      @input ||= {} of String => JSON::Any
    end

    def __routewig_set_input__(input : Hash(String, JSON::Any)) : Nil
      @input = input
    end

    def __routewig_set_permitted_body__(body : JSON::Any) : Nil
      @permitted_body = body
    end

    def __routewig_set_files__(files : Hash(String, Array(UploadedFile))) : Nil
      @files = files
    end

    def __routewig_set_body_file__(file : UploadedFile) : Nil
      @body_file = file
    end

    def file?(name : String? = nil) : UploadedFile?
      if name
        if f = @files
          return f[name]?.try(&.first?)
        end
        return nil
      end

      if bf = @body_file
        return bf
      end

      if f = @files
        f.each_value do |list|
          return list.first unless list.empty?
        end
      end

      nil
    end

    def file(name : String? = nil) : UploadedFile
      file?(name) || raise BadRequestError.new(name ? "Missing file parameter: #{name}" : "Missing uploaded file")
    end

    def files(name : String? = nil) : Array(UploadedFile)
      if name
        if f = @files
          return f[name]? || [] of UploadedFile
        end
        return [] of UploadedFile
      end

      if bf = @body_file
        return [bf]
      end

      if f = @files
        result = [] of UploadedFile
        f.each_value { |list| result.concat(list) }
        return result
      end

      [] of UploadedFile
    end

    def str?(key : String) : String?
      if inp = @input
        inp[key]?.try(&.as_s?)
      end
    end

    def str(key : String) : String
      str?(key) || raise BadRequestError.new("Missing or invalid string parameter: #{key}")
    end

    def int?(key : String) : Int64?
      if inp = @input
        inp[key]?.try(&.as_i64?)
      end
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
      if inp = @input
        if val = inp[key]?
          case raw = val.raw
          when Float64 then raw
          when Int64   then raw.to_f64
          else              nil
          end
        end
      end
    end

    def float(key : String) : Float64
      float?(key) || raise BadRequestError.new("Missing or invalid number parameter: #{key}")
    end

    def bool?(key : String) : Bool?
      if inp = @input
        inp[key]?.try(&.as_bool?)
      end
    end

    def bool(key : String) : Bool
      v = bool?(key)
      raise BadRequestError.new("Missing or invalid boolean parameter: #{key}") if v.nil?
      v
    end

    def array?(key : String) : Array(JSON::Any)?
      if inp = @input
        inp[key]?.try(&.as_a?)
      end
    end

    def hash?(key : String) : Hash(String, JSON::Any)?
      if inp = @input
        inp[key]?.try(&.as_h?)
      end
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
      return nil unless raw && raw.valid_encoding?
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

    def remote_ip : String?
      if addr = @context.request.remote_address
        addr.is_a?(Socket::IPAddress) ? addr.address : nil
      end
    end

    def client_ip : String?
      remote = remote_ip
      proxies = @trusted_proxies
      return remote if proxies.nil? || proxies.empty? || remote.nil?
      return remote unless trusted_proxy?(remote, proxies)

      if xff_values = headers.get?("X-Forwarded-For")
        candidates = [] of String
        xff_values.each do |header_val|
          header_val.split(',') do |part|
            ip = part.strip
            candidates << ip unless ip.empty?
          end
        end

        fallback_ip : String? = nil
        candidates.reverse_each do |ip|
          # Entries left of an unparsable hop cannot be attributed to a trusted proxy.
          break unless TrustedProxy.valid_ip?(ip)
          fallback_ip = ip
          return ip unless trusted_proxy?(ip, proxies)
        end

        return fallback_ip if fallback_ip
      end

      # Proxies that only append X-Forwarded-For pass a client-sent X-Real-IP through,
      # so it is consulted only when X-Forwarded-For yields nothing.
      if raw_real_ip = headers["X-Real-IP"]?
        candidate = raw_real_ip.strip
        return candidate if TrustedProxy.valid_ip?(candidate)
      end

      remote
    end

    private def trusted_proxy?(ip : String, proxies : Array(TrustedProxy)) : Bool
      proxies.any?(&.matches?(ip))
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
