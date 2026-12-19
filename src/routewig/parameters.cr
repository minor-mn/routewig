require "json"
require "http/headers"
require "http/formdata"

module Routewig
  struct UploadedFile
    getter name : String
    getter body : Bytes
    getter type : String

    def initialize(
      @name : String = "",
      @body : Bytes = Bytes.empty,
      @type : String = "application/octet-stream",
    )
    end

    def size : Int32
      @body.bytesize
    end

    def empty? : Bool
      @body.empty?
    end
  end

  class ParamSchema
    getter types : Array(String)
    getter format : String?
    getter? has_deprecated_nullable : Bool
    getter pattern : Regex?
    getter min_length : Int32?
    getter max_length : Int32?
    getter minimum : Float64?
    getter maximum : Float64?
    getter enum_values : Array(JSON::Any)?
    getter default_value : JSON::Any?
    getter required_fields : Array(String)
    getter properties : Hash(String, ParamSchema)?
    getter additional_properties : Bool?
    getter items : ParamSchema?

    def initialize(
      type : String? = nil,
      types : Array(String)? = nil,
      @format : String? = nil,
      @has_deprecated_nullable : Bool = false,
      @pattern : Regex? = nil,
      @min_length : Int32? = nil,
      @max_length : Int32? = nil,
      @minimum : Float64? = nil,
      @maximum : Float64? = nil,
      @enum_values : Array(JSON::Any)? = nil,
      @default_value : JSON::Any? = nil,
      @required_fields : Array(String) = [] of String,
      @properties : Hash(String, ParamSchema)? = nil,
      @additional_properties : Bool? = nil,
      @items : ParamSchema? = nil,
    )
      if types
        @types = types
      elsif type
        @types = [type]
      else
        @types = [] of String
      end
    end

    def type : String?
      @types.find { |t| t != "null" } || @types.first?
    end

    def nullable? : Bool
      @types.includes?("null")
    end

    def binary? : Bool
      @format == "binary" || @types.includes?("file")
    end

    def zero_value : JSON::Any?
      return nil if nullable?
      case @types.first?
      when "string"  then JSON::Any.new("")
      when "integer" then JSON::Any.new(0_i64)
      when "number"  then JSON::Any.new(0.0)
      when "boolean" then JSON::Any.new(false)
      when "array"   then JSON::Any.new([] of JSON::Any)
      when "object"  then JSON::Any.new({} of String => JSON::Any)
      else                nil
      end
    end
  end

  struct ParameterSpec
    getter name : String
    getter location : String
    getter? required : Bool
    getter schema : ParamSchema
    getter content_type : String?
    getter label : String

    def initialize(
      @name : String,
      @location : String,
      @required : Bool = false,
      @schema : ParamSchema = ParamSchema.new,
      @content_type : String? = nil,
    )
      @label = "#{@location} '#{@name}'"
    end
  end

  struct RequestBodySpec
    getter? required : Bool
    getter content_type : String?
    getter schema : ParamSchema?
    getter content_specs : Hash(String, ParamSchema?)

    def initialize(
      @required : Bool = false,
      @content_type : String? = nil,
      @schema : ParamSchema? = nil,
      content_specs : Hash(String, ParamSchema?)? = nil,
    )
      if content_specs
        @content_specs = content_specs
      elsif ct = @content_type
        @content_specs = {ct => @schema}
      else
        @content_specs = {} of String => ParamSchema?
      end
    end
  end

  module ParamValidator
    def self.parse_and_validate(entry : RouteEntry, req : Request) : Nil
      raw_query = req.context.request.query
      has_query = !raw_query.nil? && !raw_query.empty?

      input : Hash(String, JSON::Any)? = nil

      if body_spec = entry.request_body
        if parsed_body = parse_and_validate_body(body_spec, req)
          req.__routewig_set_permitted_body__(parsed_body)
          if obj = parsed_body.as_h?
            inp = (input ||= {} of String => JSON::Any)
            obj.each { |k, v| inp[k] = v }
          end
        end
      elsif !req.body.empty?
        raise BadRequestError.new("Unexpected request body")
      end

      unless entry.header_specs.empty?
        headers = req.headers
        entry.header_specs.each do |spec|
          if raw = headers[spec.name]?
            (input ||= {} of String => JSON::Any)[spec.name] = coerce_param_value(raw, spec)
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[spec.name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required header parameter: #{spec.name}")
          elsif !spec.schema.binary?
            if zero = spec.schema.zero_value
              (input ||= {} of String => JSON::Any)[spec.name] = zero
            end
          end
        end
      end

      unless entry.cookie_specs.empty?
        cookies = req.context.request.cookies
        entry.cookie_specs.each do |spec|
          if raw = cookies[spec.name]?.try(&.value)
            (input ||= {} of String => JSON::Any)[spec.name] = coerce_param_value(raw, spec)
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[spec.name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required cookie parameter: #{spec.name}")
          elsif !spec.schema.binary?
            if zero = spec.schema.zero_value
              (input ||= {} of String => JSON::Any)[spec.name] = zero
            end
          end
        end
      end

      query_specs = entry.query_specs
      if has_query
        query_params = req.query

        query_specs.each do |name, spec|
          if query_params.has_key?(name)
            if spec.schema.types.includes?("array") && spec.schema.types.reject("null").size == 1
              raw_list = query_params.fetch_all(name)
              item_schema = spec.schema.items || ParamSchema.new(type: "string")
              arr = raw_list.map { |v| coerce_string_or_json_value(v, item_schema, spec.label, false) }
              val = JSON::Any.new(arr)
              validate_constraints(val, spec.schema, spec.label)
              (input ||= {} of String => JSON::Any)[name] = val
            else
              raw = query_params[name]
              (input ||= {} of String => JSON::Any)[name] = coerce_param_value(raw, spec)
            end
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required query parameter: #{name}")
          elsif !spec.schema.binary?
            if zero = spec.schema.zero_value
              (input ||= {} of String => JSON::Any)[name] = zero
            end
          end
        end

        query_params.each do |k, _v|
          unless query_specs.has_key?(k)
            raise BadRequestError.new("Unknown query parameter: #{k}")
          end
        end
      elsif !query_specs.empty?
        query_specs.each do |name, spec|
          if default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required query parameter: #{name}")
          elsif !spec.schema.binary?
            if zero = spec.schema.zero_value
              (input ||= {} of String => JSON::Any)[name] = zero
            end
          end
        end
      end

      unless req.params.empty?
        path_specs = entry.path_specs
        inp = (input ||= {} of String => JSON::Any)
        req.params.each do |name, raw|
          if spec = path_specs[name]?
            inp[name] = coerce_param_value(raw, spec)
          else
            raise BadRequestError.new("Unknown path parameter: #{name}")
          end
        end
      end

      req.__routewig_set_input__(input) if input
    end

    private def self.parse_and_validate_body(
      body_spec : RequestBodySpec,
      req : Request,
    ) : JSON::Any?
      raw_ct_header = req.headers["Content-Type"]?
      req_media = raw_ct_header.try { |h| normalize_media_type(h) }

      matched = match_content_spec(body_spec, req_media)

      unless matched
        if req_media.nil? && req.body.empty?
          if body_spec.required?
            raise BadRequestError.new("Missing required request body")
          end
          return nil
        end
        raise BadRequestError.new("Unsupported Content-Type: #{req_media || "(none)"}")
      end

      matched_media, schema = matched
      base_matched = normalize_media_type(matched_media)

      if json_media_type?(base_matched)
        parse_json_body(body_spec, schema, req)
      elsif base_matched == "multipart/form-data"
        parse_multipart_body(body_spec, schema, req)
      else
        parse_binary_body(body_spec, base_matched, req_media, req)
        nil
      end
    end

    private def self.match_content_spec(
      body_spec : RequestBodySpec,
      req_media : String?,
    ) : Tuple(String, ParamSchema?)?
      specs = body_spec.content_specs
      return nil if specs.empty? || req_media.nil? || req_media.empty?

      specs.each do |pattern, schema|
        return {pattern, schema} if normalize_media_type(pattern) == req_media
      end

      req_type = req_media.split('/', 2)[0]
      specs.each do |pattern, schema|
        norm = normalize_media_type(pattern)
        if norm.ends_with?("/*") && norm[0...-2] == req_type
          return {pattern, schema}
        end
      end

      specs.each do |pattern, schema|
        return {pattern, schema} if normalize_media_type(pattern) == "*/*"
      end

      nil
    end

    private def self.parse_json_body(
      body_spec : RequestBodySpec,
      schema : ParamSchema?,
      req : Request,
    ) : JSON::Any?
      raw = req.body.strip
      if raw.empty?
        if body_spec.required?
          raise BadRequestError.new("Missing required request body")
        end
        return nil
      end

      parsed = begin
        JSON.parse(raw)
      rescue JSON::ParseException
        raise BadRequestError.new("Invalid JSON request body")
      end

      if schema
        validate_json_value(parsed, schema, "body")
      else
        parsed
      end
    end

    private def self.parse_multipart_body(
      body_spec : RequestBodySpec,
      schema : ParamSchema?,
      req : Request,
    ) : JSON::Any?
      body_io = req.context.request.body
      unless body_io
        if body_spec.required?
          raise BadRequestError.new("Missing required request body")
        end
        return nil
      end

      props = schema.try(&.properties)
      allow_extra = schema.try(&.additional_properties) == true

      fields = {} of String => JSON::Any
      array_fields = {} of String => Array(JSON::Any)
      files = {} of String => Array(UploadedFile)
      part_count = 0

      begin
        HTTP::FormData.parse(req.context.request) do |part|
          part_count += 1
          part_name = part.name
          prop_schema = props.try(&.[part_name]?)
          is_file_part = !part.filename.nil? || (prop_schema && binary_schema?(prop_schema))

          if is_file_part
            if props
              if prop_schema.nil?
                raise BadRequestError.new("Unknown multipart field: #{part_name}") unless allow_extra
              elsif !binary_schema?(prop_schema)
                raise BadRequestError.new("Expected non-file value for body.#{part_name}")
              end
            end

            buf = IO::Memory.new
            IO.copy(part.body, buf)
            owned = Bytes.new(buf.bytesize)
            owned.copy_from(buf.to_slice)
            part_ct = part.headers["Content-Type"]?.try { |h| normalize_media_type(h) } || "application/octet-stream"
            uploaded = UploadedFile.new(
              name: part.filename || "",
              body: owned,
              type: part_ct
            )
            (files[part_name] ||= [] of UploadedFile) << uploaded
          else
            raw_val = part.body.gets_to_end
            if props
              if prop_schema.nil?
                raise BadRequestError.new("Unknown multipart field: #{part_name}") unless allow_extra
                fields[part_name] = JSON::Any.new(raw_val)
              elsif prop_schema.types.includes?("array") && prop_schema.types.reject("null").size == 1
                item_schema = prop_schema.items || ParamSchema.new(type: "string")
                coerced = coerce_string_or_json_value(raw_val, item_schema, "body.#{part_name}[]", false)
                (array_fields[part_name] ||= [] of JSON::Any) << coerced
              else
                is_req = schema.try(&.required_fields.includes?(part_name)) == true
                fields[part_name] = coerce_string_or_json_value(raw_val, prop_schema, "body.#{part_name}", is_req)
              end
            else
              fields[part_name] = JSON::Any.new(raw_val)
            end
          end
        end
      rescue ex : BadRequestError | PayloadTooLargeError
        raise ex
      rescue HTTP::FormData::Error
        raise BadRequestError.new("Invalid multipart/form-data request body")
      end

      if part_count == 0
        if body_spec.required?
          raise BadRequestError.new("Missing required request body")
        end
        return nil
      end

      array_fields.each do |k, arr|
        val = JSON::Any.new(arr)
        if prop_schema = props.try(&.[k]?)
          validate_constraints(val, prop_schema, "body.#{k}")
        end
        fields[k] = val
      end

      req_fields = schema.try(&.required_fields) || [] of String

      if props
        props.each do |prop_name, prop_schema|
          next if fields.has_key?(prop_name) || files.has_key?(prop_name)
          if default_val = prop_schema.default_value
            fields[prop_name] = default_val
          elsif !req_fields.includes?(prop_name) && !binary_schema?(prop_schema)
            if zero = prop_schema.zero_value
              fields[prop_name] = zero
            end
          end
        end
      end

      req_fields.each do |req_field|
        unless fields.has_key?(req_field) || files.has_key?(req_field)
          raise BadRequestError.new("Missing required field: body.#{req_field}")
        end
      end

      req.__routewig_set_files__(files) unless files.empty?
      fields.empty? ? nil : JSON::Any.new(fields)
    end

    private def self.parse_binary_body(
      body_spec : RequestBodySpec,
      base_matched : String,
      req_media : String?,
      req : Request,
    ) : Nil
      body_io = req.context.request.body
      bytes = if body_io
                buf = IO::Memory.new
                IO.copy(body_io, buf)
                owned = Bytes.new(buf.bytesize)
                owned.copy_from(buf.to_slice)
                owned
              else
                Bytes.empty
              end

      if bytes.empty?
        if body_spec.required?
          raise BadRequestError.new("Missing required request body")
        end
        return
      end

      file_type = if req_media && !req_media.empty?
                    req_media
                  elsif !base_matched.includes?('*')
                    base_matched
                  else
                    "application/octet-stream"
                  end

      file_name = extract_disposition_filename(req.headers["Content-Disposition"]?) || ""
      req.__routewig_set_body_file__(UploadedFile.new(name: file_name, body: bytes, type: file_type))
    end

    private def self.extract_disposition_filename(header : String?) : String?
      return nil unless header
      if m = header.match(/filename="([^"]*)"/i)
        m[1]
      elsif m = header.match(/filename=([^;\s]+)/i)
        m[1]
      end
    end

    private def self.binary_schema?(schema : ParamSchema) : Bool
      return true if schema.binary?
      if schema.type == "array"
        if items = schema.items
          return true if items.binary?
        end
      end
      false
    end

    private def self.normalize_media_type(media_type : String) : String
      media_type.split(';', 2)[0].strip.downcase
    end

    private def self.json_media_type?(media_type : String) : Bool
      base = normalize_media_type(media_type)
      base == "application/json" || base.ends_with?("+json")
    end

    private def self.coerce_param_value(raw : String, spec : ParameterSpec) : JSON::Any
      if (ct = spec.content_type) && json_media_type?(ct)
        if raw.empty?
          return JSON::Any.new(nil) if spec.schema.nullable?
          if spec.required?
            raise BadRequestError.new("Empty value not allowed for required #{spec.label}")
          end
        end
        parsed = begin
          JSON.parse(raw)
        rescue JSON::ParseException
          raise BadRequestError.new("Invalid JSON for #{spec.label}")
        end
        return validate_json_value(parsed, spec.schema, spec.label)
      end

      coerce_string_or_json_value(raw, spec.schema, spec.label, spec.required?)
    end

    private def self.coerce_string_or_json_value(
      raw : String,
      schema : ParamSchema,
      label : String,
      required : Bool = false,
    ) : JSON::Any
      if raw.empty?
        if schema.nullable?
          return JSON::Any.new(nil)
        elsif required
          raise BadRequestError.new("Empty value not allowed for required #{label}")
        end
      end

      non_null_types = schema.types.reject("null")

      if non_null_types.size == 1 && non_null_types[0] == "object"
        parsed = begin
          JSON.parse(raw)
        rescue JSON::ParseException
          raise BadRequestError.new("Invalid JSON object for #{label}")
        end
        return validate_json_value(parsed, schema, label)
      end

      coerce_string_value(raw, schema, label)
    end

    private def self.coerce_string_value(raw : String, schema : ParamSchema, label : String) : JSON::Any
      non_null_types = schema.types.reject("null")

      val = if non_null_types.empty?
              if schema.nullable?
                raise BadRequestError.new("Expected null for #{label}")
              end
              JSON::Any.new(raw)
            elsif non_null_types.size == 1
              coerce_single_string_type(raw, non_null_types[0], schema, label)
            else
              coerce_union_string_type(raw, non_null_types, schema, label)
            end

      validate_constraints(val, schema, label)
      val
    end

    private def self.coerce_single_string_type(
      raw : String,
      type : String,
      schema : ParamSchema,
      label : String,
    ) : JSON::Any
      case type
      when "integer"
        unless raw.matches?(/\A[+-]?\d+\z/)
          raise BadRequestError.new("Invalid integer for #{label}")
        end
        num = raw.to_i64? || raise BadRequestError.new("Integer out of range for #{label}")
        JSON::Any.new(num)
      when "number"
        num = raw.to_f64? || raise BadRequestError.new("Invalid number for #{label}")
        raise BadRequestError.new("Invalid number for #{label}") if num.nan? || num.infinite?
        JSON::Any.new(num)
      when "boolean"
        case raw.downcase
        when "true", "1"
          JSON::Any.new(true)
        when "false", "0"
          JSON::Any.new(false)
        else
          raise BadRequestError.new("Invalid boolean for #{label}")
        end
      when "object"
        parsed = begin
          JSON.parse(raw)
        rescue JSON::ParseException
          raise BadRequestError.new("Invalid JSON object for #{label}")
        end
        validate_json_value(parsed, schema, label)
      else
        JSON::Any.new(raw)
      end
    end

    private def self.coerce_union_string_type(
      raw : String,
      types : Array(String),
      schema : ParamSchema,
      label : String,
    ) : JSON::Any
      if types.includes?("integer") && raw.matches?(/\A[+-]?\d+\z/)
        if num = raw.to_i64?
          return JSON::Any.new(num)
        end
      end

      if types.includes?("number")
        if (num = raw.to_f64?) && !num.nan? && !num.infinite?
          return JSON::Any.new(num)
        end
      end

      if types.includes?("boolean")
        case raw.downcase
        when "true", "1"  then return JSON::Any.new(true)
        when "false", "0" then return JSON::Any.new(false)
        end
      end

      if types.includes?("object")
        begin
          parsed = JSON.parse(raw)
          if obj = parsed.as_h?
            return validate_json_object(obj, schema, label)
          end
        rescue JSON::ParseException
        end
      end

      if types.includes?("string")
        return JSON::Any.new(raw)
      end

      raise BadRequestError.new("Expected #{schema.types.join(" | ")} for #{label}")
    end

    private def self.validate_json_value(
      value : JSON::Any,
      schema : ParamSchema,
      label : String,
    ) : JSON::Any
      if value.raw.nil?
        return value if schema.nullable?
        raise BadRequestError.new("Null value not allowed for #{label}")
      end

      types = schema.types
      raw = value.raw
      result = case raw
               when String
                 unless types.includes?("string")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 value
               when Int64
                 unless types.includes?("integer") || types.includes?("number")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 value
               when Float64
                 unless types.includes?("number")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 value
               when Bool
                 unless types.includes?("boolean")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 value
               when Array(JSON::Any)
                 unless types.includes?("array")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 if item_schema = schema.items
                   mapped = raw.map_with_index do |item, idx|
                     validate_json_value(item, item_schema, "#{label}[#{idx}]")
                   end
                   JSON::Any.new(mapped)
                 else
                   value
                 end
               when Hash(String, JSON::Any)
                 unless types.includes?("object")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 validate_json_object(raw, schema, label)
               else
                 raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
               end

      validate_constraints(result, schema, label)
      result
    end

    private def self.validate_json_object(
      obj : Hash(String, JSON::Any),
      schema : ParamSchema,
      label : String,
    ) : JSON::Any
      props = schema.properties
      allow_extra = schema.additional_properties == true
      filtered = {} of String => JSON::Any

      if props
        req_fields = schema.required_fields

        props.each do |prop_name, prop_schema|
          if obj.has_key?(prop_name)
            filtered[prop_name] = validate_json_value(obj[prop_name], prop_schema, "#{label}.#{prop_name}")
          elsif default_val = prop_schema.default_value
            filtered[prop_name] = default_val
          elsif !req_fields.includes?(prop_name)
            if zero = prop_schema.zero_value
              filtered[prop_name] = zero
            end
          end
        end

        req_fields.each do |req_field|
          unless filtered.has_key?(req_field) || obj.has_key?(req_field)
            raise BadRequestError.new("Missing required field: #{label}.#{req_field}")
          end
        end

        obj.each do |k, v|
          next if props.has_key?(k)
          unless allow_extra
            raise BadRequestError.new("Unknown field: #{label}.#{k}")
          end
          filtered[k] = v
        end
      else
        schema.required_fields.each do |req_field|
          unless obj.has_key?(req_field)
            raise BadRequestError.new("Missing required field: #{label}.#{req_field}")
          end
        end
        obj.each { |k, v| filtered[k] = v }
      end

      JSON::Any.new(filtered)
    end

    private def self.validate_constraints(value : JSON::Any, schema : ParamSchema, label : String) : Nil
      raw = value.raw

      if raw.is_a?(String)
        if (min_len = schema.min_length) && raw.size < min_len
          raise BadRequestError.new("#{label} is shorter than minimum length #{min_len}")
        end
        if (max_len = schema.max_length) && raw.size > max_len
          raise BadRequestError.new("#{label} exceeds maximum length #{max_len}")
        end
        if (pat = schema.pattern) && (!raw.valid_encoding? || !pat.matches?(raw))
          raise BadRequestError.new("#{label} does not match pattern")
        end
      end

      if raw.is_a?(Int64) || raw.is_a?(Float64)
        num = raw.to_f64
        if (min = schema.minimum) && num < min
          raise BadRequestError.new("#{label} is less than minimum #{min}")
        end
        if (max = schema.maximum) && num > max
          raise BadRequestError.new("#{label} exceeds maximum #{max}")
        end
      end

      if allowed = schema.enum_values
        unless allowed.includes?(value)
          raise BadRequestError.new("#{label} is not an allowed enum value")
        end
      end
    end
  end
end
