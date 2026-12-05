require "yaml"
require "json"

module Routewig
  class OpenApiParseError < Exception
  end

  struct ResponseSpec
    getter content_type : String?
    getter default_headers : Hash(String, String)
    getter default_body : String?

    def initialize(
      @content_type : String? = nil,
      @default_headers : Hash(String, String) = {} of String => String,
      @default_body : String? = nil,
    )
    end
  end

  struct RouteEntry
    getter method : String
    getter path : String
    getter operation_id : String
    getter controller_name : String?
    getter tags : Array(String)
    getter param_patterns : Hash(String, Regex)
    getter max_body_size : Int64?
    getter? has_max_body_size : Bool
    getter responses : Hash(String, ResponseSpec)
    getter security : Array(Hash(String, Array(String)))
    getter parameters : Array(ParameterSpec)
    getter path_specs : Hash(String, ParameterSpec)
    getter query_specs : Hash(String, ParameterSpec)
    getter header_specs : Array(ParameterSpec)
    getter cookie_specs : Array(ParameterSpec)
    getter request_body : RequestBodySpec?

    def initialize(
      @method : String,
      @path : String,
      @operation_id : String,
      @controller_name : String? = nil,
      @tags : Array(String) = [] of String,
      @param_patterns : Hash(String, Regex) = {} of String => Regex,
      @max_body_size : Int64? = nil,
      @has_max_body_size : Bool = false,
      @responses : Hash(String, ResponseSpec) = {} of String => ResponseSpec,
      @security : Array(Hash(String, Array(String))) = [] of Hash(String, Array(String)),
      @parameters : Array(ParameterSpec) = [] of ParameterSpec,
      @request_body : RequestBodySpec? = nil,
    )
      @path_specs = {} of String => ParameterSpec
      @query_specs = {} of String => ParameterSpec
      @header_specs = [] of ParameterSpec
      @cookie_specs = [] of ParameterSpec

      @parameters.each do |spec|
        case spec.location
        when "path"
          @path_specs[spec.name] = spec
        when "query"
          @query_specs[spec.name] = spec
        when "header"
          @header_specs << spec
        when "cookie"
          @cookie_specs << spec
        end
      end
    end

    def response_spec_for(status : Int32) : ResponseSpec?
      OpenApiParser.lookup_response_spec(@responses, status)
    end
  end

  struct ParseResult
    getter routes : Array(RouteEntry)
    getter warnings : Array(String)
    getter security_schemes : Hash(String, SecurityScheme)
    getter default_responses : Hash(String, ResponseSpec)

    def initialize(
      @routes : Array(RouteEntry) = [] of RouteEntry,
      @warnings : Array(String) = [] of String,
      @security_schemes : Hash(String, SecurityScheme) = {} of String => SecurityScheme,
      @default_responses : Hash(String, ResponseSpec) = {} of String => ResponseSpec,
    )
    end
  end

  module OpenApiParser
    HTTP_METHODS = %w[get post put patch delete head options]

    def self.parse_file(file_path : String, base_path : String = "", strict : Bool = false) : Array(RouteEntry)
      parse_file_with_warnings(file_path, base_path, strict).routes
    end

    def self.parse_yaml(yaml_content : String, base_path : String = "", strict : Bool = false) : Array(RouteEntry)
      parse_yaml_with_warnings(yaml_content, base_path, strict).routes
    end

    def self.parse_file_with_warnings(file_path : String, base_path : String = "", strict : Bool = false) : ParseResult
      unless File.exists?(file_path) && File.file?(file_path)
        msg = "OpenAPI file not found: #{file_path}"
        raise OpenApiParseError.new(msg) if strict
        return ParseResult.new(warnings: [msg])
      end
      parse_yaml_with_warnings(File.read(file_path), base_path, strict)
    rescue ex : IO::Error
      raise OpenApiParseError.new("Failed to read OpenAPI file: #{ex.message}") if strict
      ParseResult.new(warnings: ["Failed to read OpenAPI file: #{ex.message}"])
    end

    def self.parse_yaml_with_warnings(yaml_content : String, base_path : String = "", strict : Bool = false) : ParseResult
      warnings = [] of String
      if yaml_content.strip.empty?
        msg = "OpenAPI YAML is empty"
        raise OpenApiParseError.new(msg) if strict
        return ParseResult.new(warnings: [msg])
      end

      doc = YAML.parse(yaml_content)
      root = doc.as_h?
      unless root
        msg = "OpenAPI YAML root must be a mapping"
        raise OpenApiParseError.new(msg) if strict
        return ParseResult.new(warnings: [msg])
      end

      paths_node = root[YAML::Any.new("paths")]?.try(&.as_h?)
      unless paths_node
        msg = "OpenAPI YAML has no valid 'paths' mapping"
        raise OpenApiParseError.new(msg) if strict
        return ParseResult.new(warnings: [msg])
      end

      security_schemes = extract_security_schemes(root)
      global_security = extract_security(root[YAML::Any.new("security")]?)
      default_responses = extract_responses(root[YAML::Any.new("x-default-responses")]?, root)

      normalized_base = normalize_base_path(base_path)
      routes = [] of RouteEntry

      paths_node.each do |raw_path, path_item|
        path_str = raw_path.as_s?
        next unless path_str
        path_map = path_item.as_h?
        next unless path_map

        full_path = join_paths(normalized_base, path_str)
        path_level_params = extract_parameters(path_map[YAML::Any.new("parameters")]?, root, warnings)

        HTTP_METHODS.each do |http_method|
          op_node = path_map[YAML::Any.new(http_method)]?.try(&.as_h?)
          next unless op_node

          op_id = op_node[YAML::Any.new("x-handler")]?.try(&.as_s?) ||
                  op_node[YAML::Any.new("operationId")]?.try(&.as_s?) ||
                  default_operation_id(http_method, full_path)

          controller_name = op_node[YAML::Any.new("x-controller")]?.try(&.as_s?)
          tags = extract_tags(op_node[YAML::Any.new("tags")]?)

          op_params = extract_parameters(op_node[YAML::Any.new("parameters")]?, root, warnings)
          merged_params = merge_parameters(path_level_params, op_params)
          patterns = {} of String => Regex
          merged_params.each do |p|
            if p.location == "path" && (pat = p.schema.pattern)
              patterns[p.name] = pat
            end
          end

          request_body = extract_request_body(op_node[YAML::Any.new("requestBody")]?, root, warnings)

          has_max_body, max_body_val = extract_max_body_size(op_node, warnings)
          responses = extract_responses(op_node[YAML::Any.new("responses")]?, root)
          op_security = if op_node.has_key?(YAML::Any.new("security"))
                          extract_security(op_node[YAML::Any.new("security")]?)
                        else
                          global_security
                        end

          routes << RouteEntry.new(
            method: http_method.upcase,
            path: full_path,
            operation_id: op_id,
            controller_name: controller_name,
            tags: tags,
            param_patterns: patterns,
            max_body_size: max_body_val,
            has_max_body_size: has_max_body,
            responses: responses,
            security: op_security,
            parameters: merged_params,
            request_body: request_body
          )

          if strict
            validate_strict_route!(routes.last)
          end
        end
      end

      ParseResult.new(routes, warnings, security_schemes, default_responses)
    rescue ex : YAML::ParseException
      raise OpenApiParseError.new("Invalid OpenAPI YAML: #{ex.message}") if strict
      ParseResult.new(warnings: ["Invalid OpenAPI YAML: #{ex.message}"])
    end

    def self.lookup_response_spec(responses : Hash(String, ResponseSpec), status : Int32) : ResponseSpec?
      return nil if responses.empty?
      responses[status.to_s]? ||
        responses["#{status // 100}XX"]? ||
        responses["#{status // 100}xx"]? ||
        responses["default"]?
    end

    def self.normalize_base_path(base_path : String) : String
      trimmed = base_path.strip
      return "" if trimmed.empty? || trimmed == "/"
      trimmed = "/#{trimmed}" unless trimmed.starts_with?("/")
      trimmed.rstrip("/")
    end

    def self.join_paths(base : String, path : String) : String
      p = path.strip
      p = "/#{p}" unless p.starts_with?("/")
      return p if base.empty?
      return base if p == "/"
      "#{base}#{p}"
    end

    private def self.extract_tags(node : YAML::Any?) : Array(String)
      tags = [] of String
      return tags unless node
      if arr = node.as_a?
        arr.each do |item|
          if s = item.as_s?
            tags << s
          end
        end
      end
      tags
    end

    private def self.merge_parameters(
      base : Array(ParameterSpec),
      overrides : Array(ParameterSpec),
    ) : Array(ParameterSpec)
      return base.dup if overrides.empty?
      return overrides.dup if base.empty?

      result = base.dup
      overrides.each do |ov|
        idx = result.index { |p| p.name == ov.name && p.location == ov.location }
        if idx
          result[idx] = ov
        else
          result << ov
        end
      end
      result
    end

    private def self.extract_parameters(
      params_node : YAML::Any?,
      root : Hash(YAML::Any, YAML::Any),
      warnings : Array(String),
    ) : Array(ParameterSpec)
      params = [] of ParameterSpec
      return params unless params_node
      arr = params_node.as_a?
      return params unless arr

      arr.each do |param_any|
        param_map = resolve_local_ref(param_any, root)
        next unless param_map

        location = param_map[YAML::Any.new("in")]?.try(&.as_s?).try(&.strip.downcase)
        next unless location && (location == "path" || location == "query" || location == "header" || location == "cookie")

        name = param_map[YAML::Any.new("name")]?.try(&.as_s?)
        next unless name

        required = location == "path" || (param_map[YAML::Any.new("required")]?.try(&.as_bool?) == true)
        x_pattern = param_map[YAML::Any.new("x-pattern")]?.try(&.as_s?)
        param_content_type : String? = nil

        schema = if raw_schema = param_map[YAML::Any.new("schema")]?
                   parse_param_schema(raw_schema, root, warnings, name, x_pattern)
                 elsif content_map = param_map[YAML::Any.new("content")]?.try(&.as_h?)
                   extracted_schema : ParamSchema? = nil
                   content_map.each do |raw_media, raw_media_spec|
                     media = raw_media.as_s?
                     next unless media
                     media_map = resolve_local_ref(raw_media_spec, root)
                     param_content_type = media
                     extracted_schema = parse_param_schema(
                       media_map.try { |m| m[YAML::Any.new("schema")]? },
                       root,
                       warnings,
                       name,
                       x_pattern
                     )
                     break if json_media_type?(media)
                   end
                   extracted_schema || parse_param_schema(nil, root, warnings, name, x_pattern)
                 else
                   parse_param_schema(nil, root, warnings, name, x_pattern)
                 end

        params << ParameterSpec.new(
          name: name,
          location: location,
          required: required,
          schema: schema,
          content_type: param_content_type
        )
      end

      params
    end

    private def self.extract_request_body(
      body_node : YAML::Any?,
      root : Hash(YAML::Any, YAML::Any),
      warnings : Array(String),
    ) : RequestBodySpec?
      return nil unless body_node
      body_map = resolve_local_ref(body_node, root)
      return nil unless body_map

      required = body_map[YAML::Any.new("required")]?.try(&.as_bool?) == true
      content_map = body_map[YAML::Any.new("content")]?.try(&.as_h?)
      return RequestBodySpec.new(required: required) unless content_map

      content_specs = {} of String => ParamSchema?
      first_media : String? = nil
      first_schema : ParamSchema? = nil

      content_map.each do |raw_media, raw_media_spec|
        media = raw_media.as_s?
        next unless media
        media_map = resolve_local_ref(raw_media_spec, root)
        schema = media_map.try { |m| m[YAML::Any.new("schema")]? }.try do |s|
          parse_param_schema(s, root, warnings, "requestBody", nil)
        end
        content_specs[media] = schema
        if first_media.nil?
          first_media = media
          first_schema = schema
        end
      end

      RequestBodySpec.new(
        required: required,
        content_type: first_media,
        schema: first_schema,
        content_specs: content_specs
      )
    end

    private def self.parse_param_schema(
      schema_node : YAML::Any?,
      root : Hash(YAML::Any, YAML::Any),
      warnings : Array(String),
      label : String,
      x_pattern : String?,
      depth : Int32 = 0,
    ) : ParamSchema
      if depth > 8 || schema_node.nil?
        pat = x_pattern.try { |p| compile_param_pattern(p, label, warnings) }
        return ParamSchema.new(pattern: pat)
      end

      schema_map = resolve_local_ref(schema_node, root)
      unless schema_map
        pat = x_pattern.try { |p| compile_param_pattern(p, label, warnings) }
        return ParamSchema.new(pattern: pat)
      end

      types = [] of String
      has_deprecated_nullable = schema_map.has_key?(YAML::Any.new("nullable"))

      if raw_type = schema_map[YAML::Any.new("type")]?
        if s = raw_type.as_s?
          types << s
        elsif arr = raw_type.as_a?
          arr.each do |t|
            if ts = t.as_s?
              types << ts unless types.includes?(ts)
            end
          end
        end
      end

      format_str = schema_map[YAML::Any.new("format")]?.try(&.as_s?)
      pattern_str = x_pattern || schema_map[YAML::Any.new("pattern")]?.try(&.as_s?)
      pattern = pattern_str.try { |p| compile_param_pattern(p, label, warnings) }

      min_length = schema_map[YAML::Any.new("minLength")]?.try(&.as_i?)
      max_length = schema_map[YAML::Any.new("maxLength")]?.try(&.as_i?)
      minimum = yaml_number_to_f64(schema_map[YAML::Any.new("minimum")]?)
      maximum = yaml_number_to_f64(schema_map[YAML::Any.new("maximum")]?)

      enum_values : Array(JSON::Any)? = nil
      if raw_enum = schema_map[YAML::Any.new("enum")]?.try(&.as_a?)
        enum_values = raw_enum.map { |v| yaml_any_to_json_any(v) }
      end

      default_value : JSON::Any? = nil
      if raw_default = schema_map[YAML::Any.new("const")]? || schema_map[YAML::Any.new("default")]?
        default_value = yaml_any_to_json_any(raw_default)
      end

      required_fields = [] of String
      if raw_req = schema_map[YAML::Any.new("required")]?.try(&.as_a?)
        raw_req.each do |r|
          if s = r.as_s?
            required_fields << s
          end
        end
      end

      properties : Hash(String, ParamSchema)? = nil
      if raw_props = schema_map[YAML::Any.new("properties")]?.try(&.as_h?)
        props_map = {} of String => ParamSchema
        raw_props.each do |raw_key, raw_prop|
          if key = raw_key.as_s?
            props_map[key] = parse_param_schema(raw_prop, root, warnings, "#{label}.#{key}", nil, depth + 1)
          end
        end
        properties = props_map
        types << "object" if types.empty?
      end

      additional_properties : Bool? = nil
      if raw_add = schema_map[YAML::Any.new("additionalProperties")]?
        b = raw_add.as_bool?
        additional_properties = b unless b.nil?
      end

      items : ParamSchema? = nil
      if raw_items = schema_map[YAML::Any.new("items")]?
        items = parse_param_schema(raw_items, root, warnings, "#{label}[]", nil, depth + 1)
      end

      ParamSchema.new(
        types: types,
        format: format_str,
        has_deprecated_nullable: has_deprecated_nullable,
        pattern: pattern,
        min_length: min_length,
        max_length: max_length,
        minimum: minimum,
        maximum: maximum,
        enum_values: enum_values,
        default_value: default_value,
        required_fields: required_fields,
        properties: properties,
        additional_properties: additional_properties,
        items: items
      )
    end

    STRICT_ALLOWED_TYPES = {"string", "integer", "number", "boolean", "array", "object", "null", "file"}

    private def self.validate_strict_route!(entry : RouteEntry) : Nil
      route_label = "#{entry.method} #{entry.path}"

      entry.path.scan(/\{([^}]+)\}/) do |m|
        param_name = m[1]
        unless entry.path_specs.has_key?(param_name)
          raise OpenApiParseError.new("Strict mode: missing path parameter definition '#{param_name}' for #{route_label}")
        end
      end

      entry.parameters.each do |spec|
        validate_strict_schema!(spec.schema, "#{spec.label} on #{route_label}")
      end

      if body = entry.request_body
        if body.content_specs.empty?
          raise OpenApiParseError.new("Strict mode: requestBody has no content definition for #{route_label}")
        end

        body.content_specs.each do |media_type, schema|
          base_ct = media_type.split(';', 2)[0].strip.downcase
          requires_schema = json_media_type?(media_type) ||
                            base_ct == "multipart/form-data" ||
                            base_ct == "application/x-www-form-urlencoded"
          if schema
            validate_strict_schema!(schema, "requestBody(#{media_type}) on #{route_label}")
          elsif requires_schema
            raise OpenApiParseError.new("Strict mode: missing schema for requestBody '#{media_type}' on #{route_label}")
          end
        end
      end
    end

    private def self.validate_strict_schema!(schema : ParamSchema, label : String) : Nil
      if schema.has_deprecated_nullable?
        raise OpenApiParseError.new("Strict mode: OpenAPI 3.0 'nullable' keyword is not supported (use type: [..., \"null\"]) for #{label}")
      end

      if schema.types.empty?
        raise OpenApiParseError.new("Strict mode: missing 'type' in schema for #{label}")
      end

      schema.types.each do |t|
        unless STRICT_ALLOWED_TYPES.includes?(t)
          raise OpenApiParseError.new("Strict mode: unsupported schema type '#{t}' for #{label}")
        end
      end

      if schema.types.includes?("array")
        items = schema.items
        unless items
          raise OpenApiParseError.new("Strict mode: missing 'items' in array schema for #{label}")
        end
        validate_strict_schema!(items, "#{label}[]")
      end

      if schema.types.includes?("object")
        if props = schema.properties
          props.each do |prop_name, prop_schema|
            validate_strict_schema!(prop_schema, "#{label}.#{prop_name}")
          end
        end
      end
    end

    private def self.compile_param_pattern(pattern_str : String, label : String, warnings : Array(String)) : Regex?
      if regex = safe_compile_regex(pattern_str)
        regex
      else
        warnings << "Invalid regex pattern for parameter '#{label}': #{pattern_str}"
        nil
      end
    end

    private def self.yaml_number_to_f64(node : YAML::Any?) : Float64?
      return nil unless node
      case raw = node.raw
      when Int64   then raw.to_f64
      when Float64 then raw
      else              nil
      end
    end

    private def self.yaml_any_to_json_any(node : YAML::Any) : JSON::Any
      JSON.parse(yaml_any_to_json(node))
    end

    private def self.safe_compile_regex(pattern : String) : Regex?
      Regex.new("\\A(?:#{pattern})\\z")
    rescue ArgumentError
      nil
    end

    private def self.extract_max_body_size(op_node : Hash(YAML::Any, YAML::Any), warnings : Array(String)) : Tuple(Bool, Int64?)
      key = YAML::Any.new("x-max-body-size")
      return {false, nil} unless op_node.has_key?(key)

      val = op_node[key]
      return {true, nil} if val.raw.nil?

      if num = val.as_i64?
        return num >= 0 ? {true, num} : {false, nil}
      end

      if str = val.as_s?
        trimmed = str.strip.downcase
        return {true, nil} if trimmed == "unlimited" || trimmed == "none" || trimmed == "null"
        if parsed = parse_size_string(trimmed)
          return {true, parsed}
        end
        warnings << "Invalid x-max-body-size value: #{str}"
        return {false, nil}
      end

      warnings << "Invalid x-max-body-size type"
      {false, nil}
    end

    private def self.parse_size_string(s : String) : Int64?
      if m = s.match(/\A(\d+)\s*(b|kb|k|kib|mb|m|mib|gb|g|gib)?\z/)
        num = m[1].to_i64
        unit = m[2]?
        multiplier = case unit
                     when nil, "b"  then 1_i64
                     when "kb", "k" then 1000_i64
                     when "kib"     then 1024_i64
                     when "mb", "m" then 1000_i64 * 1000_i64
                     when "mib"     then 1024_i64 * 1024_i64
                     when "gb", "g" then 1000_i64 * 1000_i64 * 1000_i64
                     when "gib"     then 1024_i64 * 1024_i64 * 1024_i64
                     else                return nil
                     end
        num * multiplier
      end
    rescue OverflowError
      nil
    end

    private def self.extract_responses(
      responses_node : YAML::Any?,
      root : Hash(YAML::Any, YAML::Any),
    ) : Hash(String, ResponseSpec)
      result = {} of String => ResponseSpec
      return result unless responses_node
      resp_map = responses_node.as_h?
      return result unless resp_map

      resp_map.each do |raw_status, raw_spec|
        status_key = raw_status.as_s? || raw_status.as_i?.try(&.to_s)
        next unless status_key

        spec_map = resolve_local_ref(raw_spec, root)
        next unless spec_map

        content_type : String? = nil
        default_body : String? = nil
        if content_map = spec_map[YAML::Any.new("content")]?.try(&.as_h?)
          content_map.each do |raw_media, raw_media_spec|
            if media = raw_media.as_s?
              content_type = media
              default_body = extract_default_body(media, raw_media_spec, root)
              break
            end
          end
        end

        default_headers = {} of String => String
        if headers_map = spec_map[YAML::Any.new("headers")]?.try(&.as_h?)
          headers_map.each do |raw_name, raw_header|
            header_name = raw_name.as_s?
            next unless header_name
            header_map = resolve_local_ref(raw_header, root)
            next unless header_map

            if val = extract_header_default(header_map)
              default_headers[header_name] = val
            end
          end
        end

        if content_type || !default_headers.empty? || default_body
          result[status_key] = ResponseSpec.new(
            content_type: content_type,
            default_headers: default_headers,
            default_body: default_body
          )
        end
      end

      result
    end

    private def self.extract_default_body(
      media_type : String,
      raw_media_spec : YAML::Any,
      root : Hash(YAML::Any, YAML::Any),
    ) : String?
      media_map = resolve_local_ref(raw_media_spec, root)
      return nil unless media_map

      raw_schema = media_map[YAML::Any.new("schema")]?
      return nil unless raw_schema

      schema_map = resolve_local_ref(raw_schema, root)
      return nil unless schema_map

      is_json = json_media_type?(media_type)

      if raw_val = schema_map[YAML::Any.new("const")]? || schema_map[YAML::Any.new("default")]?
        return is_json ? yaml_any_to_json(raw_val) : yaml_scalar_to_s(raw_val)
      end

      if is_json
        if props_default = extract_object_properties_default(schema_map, root)
          return props_default
        end
      end

      nil
    end

    private def self.json_media_type?(media_type : String) : Bool
      base = media_type.split(';', 2)[0].strip.downcase
      base == "application/json" || base.ends_with?("+json")
    end

    private def self.extract_object_properties_default(
      schema_map : Hash(YAML::Any, YAML::Any),
      root : Hash(YAML::Any, YAML::Any),
      depth : Int32 = 0,
    ) : String?
      return nil if depth > 8
      props = schema_map[YAML::Any.new("properties")]?.try(&.as_h?)
      return nil unless props

      entries = [] of {String, YAML::Any}
      props.each do |raw_key, raw_prop|
        key = raw_key.as_s?
        next unless key
        prop_map = resolve_local_ref(raw_prop, root)
        next unless prop_map

        if val = prop_map[YAML::Any.new("const")]? || prop_map[YAML::Any.new("default")]?
          entries << {key, val}
        end
      end
      return nil if entries.empty?

      JSON.build do |json|
        json.object do
          entries.each do |key, val|
            json.field key do
              write_yaml_any_to_json(val, json)
            end
          end
        end
      end
    end

    private def self.yaml_any_to_json(node : YAML::Any) : String
      JSON.build do |json|
        write_yaml_any_to_json(node, json)
      end
    end

    private def self.write_yaml_any_to_json(node : YAML::Any, json : JSON::Builder) : Nil
      raw = node.raw
      case raw
      when Nil
        json.null
      when Bool
        json.bool(raw)
      when Int64
        json.number(raw)
      when Float64
        json.number(raw)
      when String
        json.string(raw)
      when Array(YAML::Any)
        json.array do
          raw.each { |item| write_yaml_any_to_json(item, json) }
        end
      when Hash(YAML::Any, YAML::Any)
        json.object do
          raw.each do |k, v|
            key_str = k.as_s? || k.raw.to_s
            json.field key_str do
              write_yaml_any_to_json(v, json)
            end
          end
        end
      else
        json.string(raw.to_s)
      end
    end

    private def self.extract_header_default(header_map : Hash(YAML::Any, YAML::Any)) : String?
      if schema_map = header_map[YAML::Any.new("schema")]?.try(&.as_h?)
        if val = yaml_scalar_to_s(schema_map[YAML::Any.new("const")]?)
          return val
        end
        if val = yaml_scalar_to_s(schema_map[YAML::Any.new("default")]?)
          return val
        end
      end
      yaml_scalar_to_s(header_map[YAML::Any.new("x-default")]?)
    end

    private def self.yaml_scalar_to_s(node : YAML::Any?) : String?
      return nil unless node
      raw = node.raw
      case raw
      when String
        raw
      when Int64, Float64, Bool
        raw.to_s
      else
        nil
      end
    end

    private def self.resolve_local_ref(
      node : YAML::Any,
      root : Hash(YAML::Any, YAML::Any),
      depth : Int32 = 0,
    ) : Hash(YAML::Any, YAML::Any)?
      return nil if depth > 8
      map = node.as_h?
      return nil unless map

      ref = map[YAML::Any.new("$ref")]?.try(&.as_s?)
      return map unless ref
      return nil unless ref.starts_with?("#/")

      parts = ref[2..].split('/').map { |p| p.gsub("~1", "/").gsub("~0", "~") }
      current : YAML::Any? = YAML::Any.new(root)
      parts.each do |part|
        cur_map = current.try(&.as_h?)
        return nil unless cur_map
        current = cur_map[YAML::Any.new(part)]?
      end
      return nil unless current

      resolve_local_ref(current, root, depth + 1)
    end

    private def self.extract_security_schemes(root : Hash(YAML::Any, YAML::Any)) : Hash(String, SecurityScheme)
      schemes = {} of String => SecurityScheme
      components = root[YAML::Any.new("components")]?.try(&.as_h?)
      return schemes unless components

      raw_schemes = components[YAML::Any.new("securitySchemes")]?.try(&.as_h?)
      return schemes unless raw_schemes

      raw_schemes.each do |raw_name, raw_def|
        name = raw_name.as_s?
        next unless name
        def_map = resolve_local_ref(raw_def, root)
        next unless def_map

        type = def_map[YAML::Any.new("type")]?.try(&.as_s?)
        next unless type

        scheme = def_map[YAML::Any.new("scheme")]?.try(&.as_s?).try(&.strip.downcase)
        bearer_format = def_map[YAML::Any.new("bearerFormat")]?.try(&.as_s?)
        in_location = def_map[YAML::Any.new("in")]?.try(&.as_s?).try(&.strip.downcase)
        param_name = def_map[YAML::Any.new("name")]?.try(&.as_s?)

        schemes[name] = SecurityScheme.new(
          name: name,
          type: type,
          scheme: scheme,
          bearer_format: bearer_format,
          in_location: in_location,
          param_name: param_name
        )
      end

      schemes
    end

    private def self.extract_security(node : YAML::Any?) : Array(Hash(String, Array(String)))
      reqs = [] of Hash(String, Array(String))
      return reqs unless node
      arr = node.as_a?
      return reqs unless arr

      arr.each do |item|
        map = item.as_h?
        next unless map

        group = {} of String => Array(String)
        map.each do |raw_scheme, raw_scopes|
          scheme_name = raw_scheme.as_s?
          next unless scheme_name
          scopes = [] of String
          if scope_arr = raw_scopes.as_a?
            scope_arr.each do |s|
              if str = s.as_s?
                scopes << str
              end
            end
          end
          group[scheme_name] = scopes
        end
        reqs << group
      end

      reqs
    end

    private def self.default_operation_id(method : String, path : String) : String
      parts = path.split('/').reject(&.empty?).map do |seg|
        if seg.starts_with?("{") && seg.ends_with?("}")
          "by_#{seg[1..-2]}"
        else
          seg.gsub(/[^A-Za-z0-9_]/, "_")
        end
      end
      ([method.downcase] + parts).join("_")
    end
  end
end
