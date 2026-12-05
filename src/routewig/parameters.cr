require "json"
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

  enum UnknownParamPolicy
    Allow
    Strip
    Reject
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
    def self.parse_and_validate(
      entry : RouteEntry,
      req : Request,
      policy : UnknownParamPolicy = UnknownParamPolicy::Allow,
      strict : Bool = false,
    ) : Nil
      effective_policy = strict ? UnknownParamPolicy::Reject : policy
      raw_query = req.context.request.query
      has_query = !raw_query.nil? && !raw_query.empty?

      if !strict && entry.request_body.nil? && entry.parameters.empty? && req.params.empty? && !has_query
        return
      end

      input : Hash(String, JSON::Any)? = nil

      if body_spec = entry.request_body
        if parsed_body = parse_and_validate_body(body_spec, req, effective_policy, strict)
          req.__routewig_set_permitted_body__(parsed_body)
          if obj = parsed_body.as_h?
            inp = (input ||= {} of String => JSON::Any)
            obj.each { |k, v| inp[k] = v }
          end
        end
      elsif strict
        if !req.body.empty?
          raise BadRequestError.new("Unexpected request body")
        end
      end

      unless entry.header_specs.empty?
        headers = req.headers
        entry.header_specs.each do |spec|
          if raw = headers[spec.name]?
            (input ||= {} of String => JSON::Any)[spec.name] = coerce_param_value(raw, spec, effective_policy, strict)
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[spec.name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required header parameter: #{spec.name}")
          elsif strict && !spec.schema.binary?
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
            (input ||= {} of String => JSON::Any)[spec.name] = coerce_param_value(raw, spec, effective_policy, strict)
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[spec.name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required cookie parameter: #{spec.name}")
          elsif strict && !spec.schema.binary?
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
              arr = raw_list.map { |v| coerce_string_or_json_value(v, item_schema, effective_policy, spec.label, false, strict) }
              val = JSON::Any.new(arr)
              validate_constraints(val, spec.schema, spec.label)
              (input ||= {} of String => JSON::Any)[name] = val
            else
              raw = query_params[name]
              (input ||= {} of String => JSON::Any)[name] = coerce_param_value(raw, spec, effective_policy, strict)
            end
          elsif default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required query parameter: #{name}")
          elsif strict && !spec.schema.binary?
            if zero = spec.schema.zero_value
              (input ||= {} of String => JSON::Any)[name] = zero
            end
          end
        end

        query_params.each do |k, v|
          next if query_specs.has_key?(k)
          case effective_policy
          when UnknownParamPolicy::Reject
            raise BadRequestError.new("Unknown query parameter: #{k}")
          when UnknownParamPolicy::Strip
          when UnknownParamPolicy::Allow
            inp = (input ||= {} of String => JSON::Any)
            inp[k] = JSON::Any.new(v) unless inp.has_key?(k)
          end
        end
      elsif !query_specs.empty?
        query_specs.each do |name, spec|
          if default_val = spec.schema.default_value
            (input ||= {} of String => JSON::Any)[name] = default_val
          elsif spec.required?
            raise BadRequestError.new("Missing required query parameter: #{name}")
          elsif strict && !spec.schema.binary?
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
            inp[name] = coerce_param_value(raw, spec, effective_policy, strict)
          elsif strict
            raise BadRequestError.new("Unknown path parameter: #{name}")
          else
            inp[name] = JSON::Any.new(raw)
          end
        end
      end

      req.__routewig_set_input__(input) if input
    end

    private def self.parse_and_validate_body(
      body_spec : RequestBodySpec,
      req : Request,
      policy : UnknownParamPolicy,
      strict : Bool,
    ) : JSON::Any?
      raw_ct_header = req.headers["Content-Type"]?
      req_media = raw_ct_header.try { |h| normalize_media_type(h) }

      matched = match_content_spec(body_spec, req_media, strict)

      unless matched
        if strict
          if req_media.nil? && req.body.empty?
            if body_spec.required?
              raise BadRequestError.new("Missing required request body")
            end
            return nil
          end
          raise BadRequestError.new("Unsupported Content-Type: #{req_media || "(none)"}")
        end
        return nil
      end

      matched_media, schema = matched
      base_matched = normalize_media_type(matched_media)

      if json_media_type?(base_matched)
        parse_json_body(body_spec, schema, req, policy, strict)
      elsif base_matched == "multipart/form-data"
        parse_multipart_body(body_spec, schema, req, policy, strict)
      else
        parse_binary_body(body_spec, base_matched, req_media, req)
        nil
      end
    end

    private def self.match_content_spec(
      body_spec : RequestBodySpec,
      req_media : String?,
      strict : Bool,
    ) : Tuple(String, ParamSchema?)?
      specs = body_spec.content_specs
      return nil if specs.empty?

      if req_media && !req_media.empty?
        # 1. Exact match
        specs.each do |pattern, schema|
          return {pattern, schema} if normalize_media_type(pattern) == req_media
        end

        # 2. Type wildcard match (e.g. image/*)
        req_type = req_media.split('/', 2)[0]
        specs.each do |pattern, schema|
          norm = normalize_media_type(pattern)
          if norm.ends_with?("/*") && norm[0...-2] == req_type
            return {pattern, schema}
          end
        end

        # 3. Universal wildcard match (*/*)
        specs.each do |pattern, schema|
          return {pattern, schema} if normalize_media_type(pattern) == "*/*"
        end

        return nil
      end

      # No Content-Type header on request
      if !strict
        if (ct = body_spec.content_type) && json_media_type?(ct)
          return {ct, body_spec.schema}
        end
      end

      nil
    end

    private def self.parse_json_body(
      body_spec : RequestBodySpec,
      schema : ParamSchema?,
      req : Request,
      policy : UnknownParamPolicy,
      strict : Bool,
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
        validate_json_value(parsed, schema, policy, "body", strict)
      else
        parsed
      end
    end

    private def self.parse_multipart_body(
      body_spec : RequestBodySpec,
      schema : ParamSchema?,
      req : Request,
      policy : UnknownParamPolicy,
      strict : Bool,
    ) : JSON::Any?
      body_io = req.context.request.body
      unless body_io
        if body_spec.required?
          raise BadRequestError.new("Missing required request body")
        end
        return nil
      end

      props = schema.try(&.properties)
      effective_policy = case schema.try(&.additional_properties)
                         when false
                           UnknownParamPolicy::Reject
                         when true
                           UnknownParamPolicy::Allow
                         else
                           policy
                         end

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
                case effective_policy
                when UnknownParamPolicy::Reject
                  raise BadRequestError.new("Unknown multipart field: #{part_name}")
                when UnknownParamPolicy::Strip
                  part.body.skip_to_end
                  next
                when UnknownParamPolicy::Allow
                  # fall through and store file
                end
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
                case effective_policy
                when UnknownParamPolicy::Reject
                  raise BadRequestError.new("Unknown multipart field: #{part_name}")
                when UnknownParamPolicy::Strip
                  next
                when UnknownParamPolicy::Allow
                  fields[part_name] = JSON::Any.new(raw_val)
                end
              elsif prop_schema.types.includes?("array") && prop_schema.types.reject("null").size == 1
                item_schema = prop_schema.items || ParamSchema.new(type: "string")
                coerced = coerce_string_or_json_value(raw_val, item_schema, policy, "body.#{part_name}[]", false, strict)
                (array_fields[part_name] ||= [] of JSON::Any) << coerced
              else
                is_req = schema.try(&.required_fields.includes?(part_name)) == true
                fields[part_name] = coerce_string_or_json_value(raw_val, prop_schema, policy, "body.#{part_name}", is_req, strict)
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
          elsif strict && !req_fields.includes?(prop_name) && !binary_schema?(prop_schema)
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

    private def self.coerce_param_value(
      raw : String,
      spec : ParameterSpec,
      policy : UnknownParamPolicy,
      strict : Bool = false,
    ) : JSON::Any
      if (ct = spec.content_type) && json_media_type?(ct)
        if raw.empty?
          return JSON::Any.new(nil) if spec.schema.nullable?
          if strict && spec.required?
            raise BadRequestError.new("Empty value not allowed for required #{spec.label}")
          end
        end
        parsed = begin
          JSON.parse(raw)
        rescue JSON::ParseException
          raise BadRequestError.new("Invalid JSON for #{spec.label}")
        end
        return validate_json_value(parsed, spec.schema, policy, spec.label, strict)
      end

      coerce_string_or_json_value(raw, spec.schema, policy, spec.label, spec.required?, strict)
    end

    private def self.coerce_string_or_json_value(
      raw : String,
      schema : ParamSchema,
      policy : UnknownParamPolicy,
      label : String,
      required : Bool = false,
      strict : Bool = false,
    ) : JSON::Any
      if raw.empty?
        if schema.nullable?
          return JSON::Any.new(nil)
        elsif strict && required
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
        return validate_json_value(parsed, schema, policy, label, strict)
      end

      coerce_string_value(raw, schema, label, policy, strict)
    end

    private def self.coerce_string_value(
      raw : String,
      schema : ParamSchema,
      label : String,
      policy : UnknownParamPolicy = UnknownParamPolicy::Allow,
      strict : Bool = false,
    ) : JSON::Any
      non_null_types = schema.types.reject("null")

      val = if non_null_types.empty?
              if schema.nullable?
                raise BadRequestError.new("Expected null for #{label}")
              end
              JSON::Any.new(raw)
            elsif non_null_types.size == 1
              coerce_single_string_type(raw, non_null_types[0], schema, label, policy, strict)
            else
              coerce_union_string_type(raw, non_null_types, schema, label, policy, strict)
            end

      validate_constraints(val, schema, label)
      val
    end

    private def self.coerce_single_string_type(
      raw : String,
      type : String,
      schema : ParamSchema,
      label : String,
      policy : UnknownParamPolicy,
      strict : Bool,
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
        validate_json_value(parsed, schema, policy, label, strict)
      else
        JSON::Any.new(raw)
      end
    end

    private def self.coerce_union_string_type(
      raw : String,
      types : Array(String),
      schema : ParamSchema,
      label : String,
      policy : UnknownParamPolicy,
      strict : Bool,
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
            return validate_json_object(obj, schema, policy, label, strict)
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
      policy : UnknownParamPolicy,
      label : String,
      strict : Bool = false,
    ) : JSON::Any
      if value.raw.nil?
        return value if schema.nullable? || schema.types.empty?
        raise BadRequestError.new("Null value not allowed for #{label}")
      end

      types = schema.types
      if types.empty?
        validate_constraints(value, schema, label)
        return value
      end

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
                     validate_json_value(item, item_schema, policy, "#{label}[#{idx}]", strict)
                   end
                   JSON::Any.new(mapped)
                 else
                   value
                 end
               when Hash(String, JSON::Any)
                 unless types.includes?("object")
                   raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
                 end
                 validate_json_object(raw, schema, policy, label, strict)
               else
                 raise BadRequestError.new("Expected #{types.join(" | ")} for #{label}")
               end

      validate_constraints(result, schema, label)
      result
    end

    private def self.validate_json_object(
      obj : Hash(String, JSON::Any),
      schema : ParamSchema,
      policy : UnknownParamPolicy,
      label : String,
      strict : Bool = false,
    ) : JSON::Any
      props = schema.properties

      effective_policy = case schema.additional_properties
                         when false
                           UnknownParamPolicy::Reject
                         when true
                           UnknownParamPolicy::Allow
                         else
                           policy
                         end

      filtered = {} of String => JSON::Any

      if props
        req_fields = schema.required_fields

        props.each do |prop_name, prop_schema|
          if obj.has_key?(prop_name)
            filtered[prop_name] = validate_json_value(obj[prop_name], prop_schema, policy, "#{label}.#{prop_name}", strict)
          elsif default_val = prop_schema.default_value
            filtered[prop_name] = default_val
          elsif strict && !req_fields.includes?(prop_name)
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
          case effective_policy
          when UnknownParamPolicy::Reject
            raise BadRequestError.new("Unknown field: #{label}.#{k}")
          when UnknownParamPolicy::Strip
          when UnknownParamPolicy::Allow
            filtered[k] = v
          end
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
        if (pat = schema.pattern) && !pat.matches?(raw)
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
