require "json"

module Routewig
  # YAML に未定義の入力パラメータ（クエリ / JSON ボディ）の扱いポリシー。
  # Rails の Strong Parameters と同様にルータ単位で切り替えられる。
  enum UnknownParamPolicy
    # 未定義パラメータもそのまま通す（デフォルト・後方互換）。
    Allow
    # Rails Strong Parameters 方式：YAML で定義されたパラメータだけを残し、未定義は落とす。
    Strip
    # 厳格方式：未定義パラメータが含まれていたら 400 Bad Request にする。
    Reject
  end

  # OpenAPI 3 の `schema`（パラメータ・リクエストボディ共通）を表すクラス。
  class ParamSchema
    getter type : String?
    getter? nullable : Bool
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
      @type : String? = nil,
      @nullable : Bool = false,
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
      @items : ParamSchema? = nil
    )
    end
  end

  # OpenAPI 3 の `parameters` の 1 項目（path / query / header / cookie）。
  struct ParameterSpec
    getter name : String
    getter location : String
    getter? required : Bool
    getter schema : ParamSchema

    def initialize(
      @name : String,
      @location : String,
      @required : Bool = false,
      @schema : ParamSchema = ParamSchema.new
    )
    end
  end

  # OpenAPI 3 の `requestBody`（JSON ボディ）定義。
  struct RequestBodySpec
    getter? required : Bool
    getter content_type : String?
    getter schema : ParamSchema?

    def initialize(
      @required : Bool = false,
      @content_type : String? = nil,
      @schema : ParamSchema? = nil
    )
    end
  end

  # OpenAPI の `parameters` / `requestBody` 定義に沿ってリクエストをパース・検証・フィルタリングする。
  module ParamValidator
    def self.parse_and_validate(
      entry : RouteEntry,
      req : Request,
      policy : UnknownParamPolicy = UnknownParamPolicy::Allow
    ) : Nil
      input = {} of String => JSON::Any

      path_specs = {} of String => ParameterSpec
      query_specs = {} of String => ParameterSpec
      header_specs = [] of ParameterSpec
      cookie_specs = [] of ParameterSpec

      entry.parameters.each do |spec|
        case spec.location
        when "path"
          path_specs[spec.name] = spec
        when "query"
          query_specs[spec.name] = spec
        when "header"
          header_specs << spec
        when "cookie"
          cookie_specs << spec
        end
      end

      # 1. Request Body (JSON) — パスパラメータより先に処理し、パスパラメータがボディで上書きされないようにする
      if body_spec = entry.request_body
        if parsed_body = parse_and_validate_body(body_spec, req, policy)
          req.__routewig_set_permitted_body__(parsed_body)
          if obj = parsed_body.as_h?
            obj.each { |k, v| input[k] = v }
          end
        end
      end

      # 2. Header / Cookie（定義済みのものだけ検証・取り込み。標準ヘッダ等は Reject 対象にしない）
      header_specs.each do |spec|
        if raw = req.headers[spec.name]?
          input[spec.name] = coerce_string_value(raw, spec.schema, "header '#{spec.name}'")
        elsif default_val = spec.schema.default_value
          input[spec.name] = default_val
        elsif spec.required?
          raise BadRequestError.new("Missing required header parameter: #{spec.name}")
        end
      end

      cookie_specs.each do |spec|
        if raw = req.context.request.cookies[spec.name]?.try(&.value)
          input[spec.name] = coerce_string_value(raw, spec.schema, "cookie '#{spec.name}'")
        elsif default_val = spec.schema.default_value
          input[spec.name] = default_val
        elsif spec.required?
          raise BadRequestError.new("Missing required cookie parameter: #{spec.name}")
        end
      end

      # 3. Query パラメータ
      query_params = req.query
      seen_query_keys = Set(String).new

      query_specs.each do |name, spec|
        seen_query_keys << name
        if query_params.has_key?(name)
          if spec.schema.type == "array"
            raw_list = query_params.fetch_all(name)
            item_schema = spec.schema.items || ParamSchema.new(type: "string")
            arr = raw_list.map { |v| coerce_string_value(v, item_schema, "query '#{name}'") }
            val = JSON::Any.new(arr)
            validate_constraints(val, spec.schema, "query '#{name}'")
            input[name] = val
          else
            raw = query_params[name]
            input[name] = coerce_string_value(raw, spec.schema, "query '#{name}'")
          end
        elsif default_val = spec.schema.default_value
          input[name] = default_val
        elsif spec.required?
          raise BadRequestError.new("Missing required query parameter: #{name}")
        end
      end

      query_params.each do |k, v|
        next if seen_query_keys.includes?(k)
        case policy
        when UnknownParamPolicy::Reject
          raise BadRequestError.new("Unknown query parameter: #{k}")
        when UnknownParamPolicy::Strip
          # Strong Parameters: 未定義クエリは落とす
        when UnknownParamPolicy::Allow
          input[k] = JSON::Any.new(v) unless input.has_key?(k)
        end
      end

      # 4. Path パラメータ（最優先で input に格納）
      req.params.each do |name, raw|
        if spec = path_specs[name]?
          input[name] = coerce_string_value(raw, spec.schema, "path '#{name}'")
        else
          input[name] = JSON::Any.new(raw)
        end
      end

      req.__routewig_set_input__(input)
    end

    private def self.parse_and_validate_body(
      body_spec : RequestBodySpec,
      req : Request,
      policy : UnknownParamPolicy
    ) : JSON::Any?
      ct = body_spec.content_type
      return nil unless ct && json_media_type?(ct)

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

      if schema = body_spec.schema
        validate_json_value(parsed, schema, policy, "body")
      else
        parsed
      end
    end

    private def self.json_media_type?(media_type : String) : Bool
      base = media_type.split(';', 2)[0].strip.downcase
      base == "application/json" || base.ends_with?("+json")
    end

    private def self.coerce_string_value(raw : String, schema : ParamSchema, label : String) : JSON::Any
      val = case schema.type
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
            else
              JSON::Any.new(raw)
            end

      validate_constraints(val, schema, label)
      val
    end

    private def self.validate_json_value(
      value : JSON::Any,
      schema : ParamSchema,
      policy : UnknownParamPolicy,
      label : String
    ) : JSON::Any
      if value.raw.nil?
        return value if schema.nullable? || schema.type.nil?
        raise BadRequestError.new("Null value not allowed for #{label}")
      end

      result = case schema.type
               when "string"
                 unless value.raw.is_a?(String)
                   raise BadRequestError.new("Expected string for #{label}")
                 end
                 value
               when "integer"
                 unless value.raw.is_a?(Int64)
                   raise BadRequestError.new("Expected integer for #{label}")
                 end
                 value
               when "number"
                 unless value.raw.is_a?(Int64) || value.raw.is_a?(Float64)
                   raise BadRequestError.new("Expected number for #{label}")
                 end
                 value
               when "boolean"
                 unless value.raw.is_a?(Bool)
                   raise BadRequestError.new("Expected boolean for #{label}")
                 end
                 value
               when "array"
                 arr = value.as_a? || raise BadRequestError.new("Expected array for #{label}")
                 if item_schema = schema.items
                   mapped = arr.map_with_index do |item, idx|
                     validate_json_value(item, item_schema, policy, "#{label}[#{idx}]")
                   end
                   JSON::Any.new(mapped)
                 else
                   value
                 end
               when "object"
                 obj = value.as_h? || raise BadRequestError.new("Expected object for #{label}")
                 validate_json_object(obj, schema, policy, label)
               else
                 value
               end

      validate_constraints(result, schema, label)
      result
    end

    private def self.validate_json_object(
      obj : Hash(String, JSON::Any),
      schema : ParamSchema,
      policy : UnknownParamPolicy,
      label : String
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
        props.each do |prop_name, prop_schema|
          if obj.has_key?(prop_name)
            filtered[prop_name] = validate_json_value(obj[prop_name], prop_schema, policy, "#{label}.#{prop_name}")
          elsif default_val = prop_schema.default_value
            filtered[prop_name] = default_val
          end
        end

        schema.required_fields.each do |req_field|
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
            # Strong Parameters: 未定義フィールドは落とす
          when UnknownParamPolicy::Allow
            filtered[k] = v
          end
        end
      else
        # properties 未定義の object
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
