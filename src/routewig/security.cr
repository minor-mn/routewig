require "base64"

module Routewig
  class UnauthorizedError < Exception
    getter www_authenticate : String?

    def initialize(message : String = "unauthorized", @www_authenticate : String? = nil)
      super(message)
    end
  end

  abstract class AuthBox
  end

  class TypedAuthBox(T) < AuthBox
    getter value : T

    def initialize(@value : T)
    end
  end

  struct SecurityScheme
    getter name : String
    getter type : String
    getter scheme : String?
    getter bearer_format : String?
    getter in_location : String?
    getter param_name : String?

    def initialize(
      @name : String,
      @type : String,
      @scheme : String? = nil,
      @bearer_format : String? = nil,
      @in_location : String? = nil,
      @param_name : String? = nil,
    )
    end

    def extract_credential(req : Request) : String?
      case @type
      when "http"
        extract_http_credential(req)
      when "apiKey"
        extract_api_key_credential(req)
      when "oauth2", "openIdConnect"
        extract_bearer_token(req.headers)
      else
        nil
      end
    end

    def www_authenticate_header : String?
      case @type
      when "http"
        case @scheme
        when "bearer"
          "Bearer"
        when "basic"
          "Basic"
        else
          nil
        end
      when "oauth2", "openIdConnect"
        "Bearer"
      else
        nil
      end
    end

    private def extract_http_credential(req : Request) : String?
      case @scheme
      when "bearer"
        extract_bearer_token(req.headers)
      when "basic"
        extract_basic_credential(req.headers)
      else
        nil
      end
    end

    private def extract_api_key_credential(req : Request) : String?
      key_name = @param_name
      return nil unless key_name

      val = case @in_location
            when "header"
              req.headers[key_name]?
            when "query"
              req.query[key_name]?
            when "cookie"
              req.context.request.cookies[key_name]?.try(&.value)
            else
              nil
            end
      return nil unless val && val.valid_encoding?
      trimmed = val.strip
      trimmed.empty? ? nil : trimmed
    end

    private def extract_bearer_token(headers : HTTP::Headers) : String?
      raw = headers["Authorization"]?
      return nil unless raw && raw.valid_encoding?
      if m = raw.strip.match(/\ABearer\s+(\S+)\z/i)
        m[1]
      end
    end

    private def extract_basic_credential(headers : HTTP::Headers) : String?
      raw = headers["Authorization"]?
      return nil unless raw && raw.valid_encoding?
      if m = raw.strip.match(/\ABasic\s+(\S+)\z/i)
        Base64.decode_string(m[1])
      end
    rescue Base64::Error
      nil
    end
  end
end
