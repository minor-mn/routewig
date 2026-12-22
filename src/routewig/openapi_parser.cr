require "json"
require "libyaml"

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
    # Query parameter names used by `apiKey` (`in: query`) schemes of this route.
    getter security_query_keys : Array(String)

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
      @security_query_keys : Array(String) = [] of String,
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

    def self.parse_file(file_path : String, base_path : String = "") : Array(RouteEntry)
      parse_file_with_warnings(file_path, base_path).routes
    end

    def self.parse_yaml(yaml_content : String, base_path : String = "") : Array(RouteEntry)
      parse_yaml_with_warnings(yaml_content, base_path).routes
    end

    def self.parse_file_with_warnings(file_path : String, base_path : String = "") : ParseResult
      unless File.exists?(file_path) && File.file?(file_path)
        raise OpenApiParseError.new("OpenAPI file not found: #{file_path}")
      end
      parse_yaml_with_warnings(File.read(file_path), base_path)
    rescue ex : IO::Error
      raise OpenApiParseError.new("Failed to read OpenAPI file: #{ex.message}")
    end

    def self.parse_yaml_with_warnings(yaml_content : String, base_path : String = "") : ParseResult
      warnings = [] of String
      if yaml_content.strip.empty?
        raise OpenApiParseError.new("OpenAPI YAML is empty")
      end

      doc = Libyaml.to_json_any(yaml_content)
      root = doc.as_h?
      unless root
        raise OpenApiParseError.new("OpenAPI YAML root must be a mapping")
      end

      validate_openapi_version!(root["openapi"]?)

      paths_node = root["paths"]?.try(&.as_h?)
      unless paths_node
        raise OpenApiParseError.new("OpenAPI YAML has no valid 'paths' mapping")
      end

      security_schemes = extract_security_schemes(root)
      global_security = extract_security(root["security"]?, "top level")
      default_responses = extract_responses(root["x-default-responses"]?, root)

      normalized_base = normalize_base_path(base_path)
      routes = [] of RouteEntry
      declared_operations = {} of String => String

      paths_node.each do |path_str, path_item|
        path_map = path_item.as_h?
        next unless path_map

        full_path = join_paths(normalized_base, path_str)
        path_level_params = extract_parameters(path_map["parameters"]?, root, warnings)

        HTTP_METHODS.each do |http_method|
          op_node = path_map[http_method]?.try(&.as_h?)
          next unless op_node

          if declared_id = op_node["operationId"]?.try(&.as_s?)
            op_label = "#{http_method.upcase} #{full_path}"
            if previous = declared_operations[declared_id]?
              raise OpenApiParseError.new("Duplicate operationId '#{declared_id}' on #{previous} and #{op_label} (use x-handler to share a handler)")
            end
            declared_operations[declared_id] = op_label
          end

          op_id = op_node["x-handler"]?.try(&.as_s?) ||
                  op_node["operationId"]?.try(&.as_s?) ||
                  default_operation_id(http_method, full_path)

          controller_name = op_node["x-controller"]?.try(&.as_s?)
          tags = extract_tags(op_node["tags"]?)

          op_params = extract_parameters(op_node["parameters"]?, root, warnings)
          merged_params = merge_parameters(path_level_params, op_params)
          patterns = {} of String => Regex
          merged_params.each do |p|
            if p.location == "path" && (pat = p.schema.pattern)
              patterns[p.name] = pat
            end
          end

          request_body = extract_request_body(op_node["requestBody"]?, root, warnings)

          has_max_body, max_body_val = extract_max_body_size(op_node, warnings)
          responses = extract_responses(op_node["responses"]?, root)
          op_security = if op_node.has_key?("security")
                          extract_security(op_node["security"]?, "#{http_method.upcase} #{full_path}")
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
            request_body: request_body,
            security_query_keys: security_query_keys(op_security, security_schemes)
          )

          validate_strict_route!(routes.last)
        end
      end

      ParseResult.new(routes, warnings, security_schemes, default_responses)
    rescue ex : Libyaml::Error
      raise OpenApiParseError.new("Invalid OpenAPI YAML: #{ex.message}")
    end

    private def self.validate_openapi_version!(node : JSON::Any?) : Nil
      return unless node
      version = node.raw.to_s
      unless version.matches?(/\A3\.1(\.\d+)?\z/)
        raise OpenApiParseError.new("Unsupported OpenAPI version '#{version}' (expected 3.1.x)")
      end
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

    private def self.extract_tags(node : JSON::Any?) : Array(String)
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
      params_node : JSON::Any?,
      root : Hash(String, JSON::Any),
      warnings : Array(String),
    ) : Array(ParameterSpec)
      params = [] of ParameterSpec
      return params unless params_node
      arr = params_node.as_a?
      return params unless arr

      arr.each do |param_any|
        param_map = resolve_local_ref(param_any, root)
        unless param_map
          raise OpenApiParseError.new("Unresolvable parameter definition: #{param_any.to_json}")
        end

        location = param_map["in"]?.try(&.as_s?).try(&.strip.downcase)
        next unless location && (location == "path" || location == "query" || location == "header" || location == "cookie")

        name = param_map["name"]?.try(&.as_s?)
        next unless name

        required = location == "path" || (param_map["required"]?.try(&.as_bool?) == true)
        x_pattern = param_map["x-pattern"]?.try(&.as_s?)
        param_content_type : String? = nil

        schema = if raw_schema = param_map["schema"]?
                   parse_param_schema(raw_schema, root, warnings, name, x_pattern)
                 elsif content_map = param_map["content"]?.try(&.as_h?)
                   extracted_schema : ParamSchema? = nil
                   content_map.each do |media, raw_media_spec|
                     media_map = resolve_local_ref(raw_media_spec, root)
                     param_content_type = media
                     extracted_schema = parse_param_schema(
                       media_map.try { |m| m["schema"]? },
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
      body_node : JSON::Any?,
      root : Hash(String, JSON::Any),
      warnings : Array(String),
    ) : RequestBodySpec?
      return nil unless body_node
      body_map = resolve_local_ref(body_node, root)
      unless body_map
        raise OpenApiParseError.new("Unresolvable requestBody definition: #{body_node.to_json}")
      end

      required = body_map["required"]?.try(&.as_bool?) == true
      content_map = body_map["content"]?.try(&.as_h?)
      return RequestBodySpec.new(required: required) unless content_map

      content_specs = {} of String => ParamSchema?
      first_media : String? = nil
      first_schema : ParamSchema? = nil

      content_map.each do |media, raw_media_spec|
        media_map = resolve_local_ref(raw_media_spec, root)
        schema = media_map.try { |m| m["schema"]? }.try do |s|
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

    # Assertions enforced at request time (see `ParamValidator.validate_constraints`).
    SUPPORTED_CONSTRAINTS = %w[
      type enum const pattern minLength maxLength
      minimum maximum exclusiveMinimum exclusiveMaximum multipleOf
      items minItems maxItems uniqueItems
      properties required additionalProperties
    ]

    # Assertions Routewig cannot enforce. Rejected at startup instead of being silently ignored.
    UNSUPPORTED_CONSTRAINTS = %w[
      allOf anyOf oneOf not if then else
      dependentRequired dependentSchemas patternProperties propertyNames
      minProperties maxProperties unevaluatedProperties
      prefixItems contains minContains maxContains unevaluatedItems
    ]

    private def self.reject_unenforceable_keywords!(
      schema_node : JSON::Any,
      schema_map : Hash(String, JSON::Any),
      label : String,
    ) : Nil
      UNSUPPORTED_CONSTRAINTS.each do |keyword|
        if schema_map.has_key?(keyword)
          raise OpenApiParseError.new("Strict mode: unsupported schema keyword '#{keyword}' for '#{label}'")
        end
      end

      node_map = schema_node.as_h?
      return unless node_map && node_map.has_key?("$ref")
      (SUPPORTED_CONSTRAINTS + UNSUPPORTED_CONSTRAINTS + ["nullable"]).each do |keyword|
        if node_map.has_key?(keyword)
          raise OpenApiParseError.new("Strict mode: schema keyword '#{keyword}' next to '$ref' is not supported for '#{label}'")
        end
      end
    end

    private def self.parse_param_schema(
      schema_node : JSON::Any?,
      root : Hash(String, JSON::Any),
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

      reject_unenforceable_keywords!(schema_node, schema_map, label)

      types = [] of String
      has_deprecated_nullable = schema_map.has_key?("nullable")

      if raw_type = schema_map["type"]?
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

      format_str = schema_map["format"]?.try(&.as_s?)
      pattern_str = x_pattern || schema_map["pattern"]?.try(&.as_s?)
      pattern = pattern_str.try { |p| compile_param_pattern(p, label, warnings) }
      if pattern.nil? && schema_map.has_key?("pattern")
        raise OpenApiParseError.new("Strict mode: 'pattern' must be a string for '#{label}'")
      end

      min_length = count_constraint(schema_map, "minLength", label)
      max_length = count_constraint(schema_map, "maxLength", label)
      min_items = count_constraint(schema_map, "minItems", label)
      max_items = count_constraint(schema_map, "maxItems", label)
      minimum = number_constraint(schema_map, "minimum", label)
      maximum = number_constraint(schema_map, "maximum", label)
      exclusive_minimum = number_constraint(schema_map, "exclusiveMinimum", label)
      exclusive_maximum = number_constraint(schema_map, "exclusiveMaximum", label)
      multiple_of = number_constraint(schema_map, "multipleOf", label)
      if multiple_of && multiple_of <= 0
        raise OpenApiParseError.new("Strict mode: 'multipleOf' must be greater than 0 for '#{label}'")
      end

      unique_items = false
      if raw_unique = schema_map["uniqueItems"]?
        flag = raw_unique.as_bool?
        raise OpenApiParseError.new("Strict mode: 'uniqueItems' must be a boolean for '#{label}'") if flag.nil?
        unique_items = flag
      end

      enum_values : Array(JSON::Any)? = schema_map["enum"]?.try(&.as_a?)
      if enum_values.nil? && schema_map.has_key?("enum")
        raise OpenApiParseError.new("Strict mode: 'enum' must be an array for '#{label}'")
      end
      const_value : JSON::Any? = schema_map["const"]?
      default_value : JSON::Any? = schema_map["const"]? || schema_map["default"]?

      required_fields = [] of String
      if raw_req = schema_map["required"]?.try(&.as_a?)
        raw_req.each do |r|
          if s = r.as_s?
            required_fields << s
          end
        end
      end

      properties : Hash(String, ParamSchema)? = nil
      if raw_props = schema_map["properties"]?.try(&.as_h?)
        props_map = {} of String => ParamSchema
        raw_props.each do |key, raw_prop|
          props_map[key] = parse_param_schema(raw_prop, root, warnings, "#{label}.#{key}", nil, depth + 1)
        end
        properties = props_map
        types << "object" if types.empty?
      end

      additional_properties : Bool? = nil
      additional_schema : ParamSchema? = nil
      if raw_add = schema_map["additionalProperties"]?
        b = raw_add.as_bool?
        if !b.nil?
          additional_properties = b
        elsif add_map = raw_add.as_h?
          additional_properties = true
          unless add_map.empty?
            additional_schema = parse_param_schema(raw_add, root, warnings, "#{label}.*", nil, depth + 1)
          end
        else
          raise OpenApiParseError.new("Strict mode: 'additionalProperties' must be a boolean or a schema for '#{label}'")
        end
      end

      items : ParamSchema? = nil
      if raw_items = schema_map["items"]?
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
        items: items,
        const_value: const_value,
        exclusive_minimum: exclusive_minimum,
        exclusive_maximum: exclusive_maximum,
        multiple_of: multiple_of,
        min_items: min_items,
        max_items: max_items,
        unique_items: unique_items,
        additional_schema: additional_schema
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
        if additional = schema.additional_schema
          validate_strict_schema!(additional, "#{label}.*")
        end
      end
    end

    private def self.compile_param_pattern(pattern_str : String, label : String, warnings : Array(String)) : Regex?
      if regex = safe_compile_regex(pattern_str)
        regex
      else
        raise OpenApiParseError.new("Invalid regex pattern for '#{label}': #{pattern_str}")
      end
    end

    private def self.count_constraint(schema_map : Hash(String, JSON::Any), key : String, label : String) : Int32?
      return nil unless schema_map.has_key?(key)
      num = schema_map[key].as_i64?
      if num.nil? || num < 0
        raise OpenApiParseError.new("Strict mode: '#{key}' must be a non-negative integer for '#{label}'")
      end
      num > Int32::MAX ? Int32::MAX : num.to_i32
    end

    private def self.number_constraint(schema_map : Hash(String, JSON::Any), key : String, label : String) : Float64?
      return nil unless schema_map.has_key?(key)
      json_number_to_f64(schema_map[key]) ||
        raise OpenApiParseError.new("Strict mode: '#{key}' must be a number for '#{label}'")
    end

    private def self.json_number_to_f64(node : JSON::Any?) : Float64?
      return nil unless node
      case raw = node.raw
      when Int64   then raw.to_f64
      when Float64 then raw
      else              nil
      end
    end

    private def self.safe_compile_regex(pattern : String) : Regex?
      Regex.new("\\A(?:#{pattern})\\z")
    rescue ArgumentError
      nil
    end

    private def self.extract_max_body_size(op_node : Hash(String, JSON::Any), warnings : Array(String)) : Tuple(Bool, Int64?)
      return {false, nil} unless op_node.has_key?("x-max-body-size")

      val = op_node["x-max-body-size"]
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
      responses_node : JSON::Any?,
      root : Hash(String, JSON::Any),
    ) : Hash(String, ResponseSpec)
      result = {} of String => ResponseSpec
      return result unless responses_node
      resp_map = responses_node.as_h?
      return result unless resp_map

      resp_map.each do |status_key, raw_spec|
        spec_map = resolve_local_ref(raw_spec, root)
        next unless spec_map

        content_type : String? = nil
        default_body : String? = nil
        if content_map = spec_map["content"]?.try(&.as_h?)
          content_map.each do |media, raw_media_spec|
            content_type = media
            default_body = extract_default_body(media, raw_media_spec, root)
            break
          end
        end

        default_headers = {} of String => String
        if headers_map = spec_map["headers"]?.try(&.as_h?)
          headers_map.each do |header_name, raw_header|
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
      raw_media_spec : JSON::Any,
      root : Hash(String, JSON::Any),
    ) : String?
      media_map = resolve_local_ref(raw_media_spec, root)
      return nil unless media_map

      raw_schema = media_map["schema"]?
      return nil unless raw_schema

      schema_map = resolve_local_ref(raw_schema, root)
      return nil unless schema_map

      is_json = json_media_type?(media_type)

      if raw_val = schema_map["const"]? || schema_map["default"]?
        return is_json ? raw_val.to_json : scalar_to_s(raw_val)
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
      schema_map : Hash(String, JSON::Any),
      root : Hash(String, JSON::Any),
      depth : Int32 = 0,
    ) : String?
      return nil if depth > 8
      props = schema_map["properties"]?.try(&.as_h?)
      return nil unless props

      entries = {} of String => JSON::Any
      props.each do |key, raw_prop|
        prop_map = resolve_local_ref(raw_prop, root)
        next unless prop_map

        if val = prop_map["const"]? || prop_map["default"]?
          entries[key] = val
        end
      end
      return nil if entries.empty?

      entries.to_json
    end

    private def self.extract_header_default(header_map : Hash(String, JSON::Any)) : String?
      if schema_map = header_map["schema"]?.try(&.as_h?)
        if val = scalar_to_s(schema_map["const"]?)
          return val
        end
        if val = scalar_to_s(schema_map["default"]?)
          return val
        end
      end
      scalar_to_s(header_map["x-default"]?)
    end

    private def self.scalar_to_s(node : JSON::Any?) : String?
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
      node : JSON::Any,
      root : Hash(String, JSON::Any),
      depth : Int32 = 0,
    ) : Hash(String, JSON::Any)?
      return nil if depth > 8
      map = node.as_h?
      return nil unless map

      ref = map["$ref"]?.try(&.as_s?)
      return map unless ref
      return nil unless ref.starts_with?("#/")

      parts = ref[2..].split('/').map { |p| p.gsub("~1", "/").gsub("~0", "~") }
      current : JSON::Any? = JSON::Any.new(root)
      parts.each do |part|
        cur_map = current.try(&.as_h?)
        return nil unless cur_map
        current = cur_map[part]?
      end
      return nil unless current

      resolve_local_ref(current, root, depth + 1)
    end

    private def self.extract_security_schemes(root : Hash(String, JSON::Any)) : Hash(String, SecurityScheme)
      schemes = {} of String => SecurityScheme
      components = root["components"]?.try(&.as_h?)
      return schemes unless components

      raw_schemes = components["securitySchemes"]?.try(&.as_h?)
      return schemes unless raw_schemes

      raw_schemes.each do |name, raw_def|
        def_map = resolve_local_ref(raw_def, root)
        next unless def_map

        type = def_map["type"]?.try(&.as_s?)
        next unless type

        scheme = def_map["scheme"]?.try(&.as_s?).try(&.strip.downcase)
        bearer_format = def_map["bearerFormat"]?.try(&.as_s?)
        in_location = def_map["in"]?.try(&.as_s?).try(&.strip.downcase)
        param_name = def_map["name"]?.try(&.as_s?)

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

    private def self.security_query_keys(
      security : Array(Hash(String, Array(String))),
      schemes : Hash(String, SecurityScheme),
    ) : Array(String)
      keys = [] of String
      security.each do |group|
        group.each_key do |scheme_name|
          scheme = schemes[scheme_name]?
          next unless scheme && scheme.type == "apiKey" && scheme.in_location == "query"
          if key = scheme.param_name
            keys << key unless keys.includes?(key)
          end
        end
      end
      keys
    end

    # Malformed `security` must never degrade to "no authentication", so every shape error raises.
    private def self.extract_security(node : JSON::Any?, label : String) : Array(Hash(String, Array(String)))
      reqs = [] of Hash(String, Array(String))
      return reqs unless node
      arr = node.as_a?
      raise OpenApiParseError.new("'security' must be an array (#{label})") unless arr

      arr.each do |item|
        map = item.as_h?
        raise OpenApiParseError.new("'security' entries must be mappings like '{ schemeName: [] }' (#{label})") unless map

        group = {} of String => Array(String)
        map.each do |scheme_name, raw_scopes|
          scope_arr = raw_scopes.as_a?
          raise OpenApiParseError.new("Scopes of security scheme '#{scheme_name}' must be an array (#{label})") unless scope_arr
          group[scheme_name] = scope_arr.map do |s|
            s.as_s? || raise OpenApiParseError.new("Scopes of security scheme '#{scheme_name}' must be strings (#{label})")
          end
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
