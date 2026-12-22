require "./parameters"
require "./openapi_parser"

module Routewig
  module TypedParams
  end

  module CodeGenerator
    CRYSTAL_KEYWORDS = Set{
      "abstract", "alias", "annotation", "as", "as?", "asm", "begin", "break",
      "case", "class", "def", "do", "else", "elsif", "end", "ensure", "enum",
      "extend", "false", "for", "fun", "if", "in", "include", "instance_sizeof",
      "is_a?", "lib", "macro", "module", "next", "nil", "nil?", "of", "offsetof",
      "out", "pointerof", "private", "protected", "require", "rescue", "responds_to?",
      "return", "select", "self", "sizeof", "struct", "super", "then", "true",
      "type", "typeof", "uninitialized", "union", "unless", "until", "verbatim",
      "when", "while", "with", "yield",
    }

    struct FieldSpec
      getter method_name : String
      getter raw_name : String
      getter crystal_type : String
      getter schema : ParamSchema
      getter? required : Bool
      getter? is_file : Bool
      getter? is_file_array : Bool
      getter? is_body_file : Bool

      def initialize(
        @method_name : String,
        @raw_name : String,
        @crystal_type : String,
        @schema : ParamSchema,
        @required : Bool,
        @is_file : Bool = false,
        @is_file_array : Bool = false,
        @is_body_file : Bool = false,
      )
      end
    end

    def self.generate_from_file(file_path : String, base_path : String = "") : String
      result = OpenApiParser.parse_file_with_warnings(file_path, base_path)
      generate_from_routes(result.routes)
    end

    def self.generate_from_yaml(yaml_content : String, base_path : String = "") : String
      result = OpenApiParser.parse_yaml_with_warnings(yaml_content, base_path)
      generate_from_routes(result.routes)
    end

    def self.params_struct_name(operation_id : String) : String
      camel = operation_id.gsub(/[^A-Za-z0-9_]/, "_").camelcase
      camel = "Op#{camel}" if camel.empty? || camel[0].ascii_number?
      "#{camel}Params"
    end

    def self.generate_from_routes(routes : Array(RouteEntry)) : String
      seen_structs = {} of String => String
      String.build do |io|
        routes.each do |entry|
          struct_name = params_struct_name(entry.operation_id)
          code = String.build { |s| emit_struct(s, struct_name, collect_fields(entry)) }
          if existing = seen_structs[struct_name]?
            next if existing == code
            raise OpenApiParseError.new("Conflicting parameter definitions for #{struct_name} (operation '#{entry.operation_id}' on #{entry.method} #{entry.path})")
          end
          seen_structs[struct_name] = code
          io << code
        end
      end
    end

    private def self.collect_fields(entry : RouteEntry) : Array(FieldSpec)
      fields = [] of FieldSpec
      seen_names = Set(String).new
      route_label = "#{entry.method} #{entry.path}"

      # 1. Path / Query / Header / Cookie parameters
      entry.parameters.each do |spec|
        m_name = validate_method_name!(spec.name, route_label)
        if seen_names.includes?(m_name)
          raise OpenApiParseError.new("Duplicate parameter name '#{m_name}' on #{route_label}")
        end
        seen_names << m_name

        c_type = crystal_type_for(spec.schema, spec.required?)
        fields << FieldSpec.new(
          method_name: m_name,
          raw_name: spec.name,
          crystal_type: c_type,
          schema: spec.schema,
          required: spec.required?,
        )
      end

      # 2. RequestBody fields & files
      if body_spec = entry.request_body
        has_raw_binary = false
        has_multipart = false
        has_fields = false
        # JSON and form-urlencoded may describe the same fields; identical types share one accessor.
        body_field_types = {} of String => String

        body_spec.content_specs.each do |media_type, schema|
          base = media_type.split(';', 2)[0].strip.downcase
          if base == "application/json" || base.ends_with?("+json") || base == "application/x-www-form-urlencoded"
            has_fields = true
            if schema && (props = schema.properties)
              req_fields = schema.required_fields
              props.each do |prop_name, prop_schema|
                m_name = validate_method_name!(prop_name, route_label)
                is_req = req_fields.includes?(prop_name)
                c_type = crystal_type_for(prop_schema, is_req)
                next if body_field_types[m_name]? == c_type
                if seen_names.includes?(m_name)
                  raise OpenApiParseError.new("Duplicate parameter name '#{m_name}' on #{route_label}")
                end
                seen_names << m_name
                body_field_types[m_name] = c_type

                fields << FieldSpec.new(
                  method_name: m_name,
                  raw_name: prop_name,
                  crystal_type: c_type,
                  schema: prop_schema,
                  required: is_req,
                )
              end
            elsif schema && schema.types.includes?("object")
              unless seen_names.includes?("body")
                seen_names << "body"
                c_type = "Hash(String, JSON::Any)"
                fields << FieldSpec.new(
                  method_name: "body",
                  raw_name: "__body__",
                  crystal_type: c_type,
                  schema: schema,
                  required: body_spec.required?,
                )
              end
            end
          elsif base == "multipart/form-data"
            has_multipart = true
            if schema && (props = schema.properties)
              req_fields = schema.required_fields
              props.each do |prop_name, prop_schema|
                m_name = validate_method_name!(prop_name, route_label)
                if seen_names.includes?(m_name)
                  raise OpenApiParseError.new("Duplicate parameter name '#{m_name}' on #{route_label}")
                end
                seen_names << m_name

                is_req = req_fields.includes?(prop_name)
                if prop_schema.binary?
                  c_type = is_req ? "::Routewig::UploadedFile" : "::Routewig::UploadedFile?"
                  fields << FieldSpec.new(
                    method_name: m_name,
                    raw_name: prop_name,
                    crystal_type: c_type,
                    schema: prop_schema,
                    required: is_req,
                    is_file: true,
                  )
                elsif prop_schema.types.includes?("array") && prop_schema.items.try(&.binary?)
                  fields << FieldSpec.new(
                    method_name: m_name,
                    raw_name: prop_name,
                    crystal_type: "Array(::Routewig::UploadedFile)",
                    schema: prop_schema,
                    required: is_req,
                    is_file_array: true,
                  )
                else
                  c_type = crystal_type_for(prop_schema, is_req)
                  fields << FieldSpec.new(
                    method_name: m_name,
                    raw_name: prop_name,
                    crystal_type: c_type,
                    schema: prop_schema,
                    required: is_req,
                  )
                end
              end
            end
          else
            has_raw_binary = true
          end
        end

        if has_raw_binary && !seen_names.includes?("file")
          seen_names << "file"
          is_req = body_spec.required? && !has_multipart && !has_fields
          c_type = is_req ? "::Routewig::UploadedFile" : "::Routewig::UploadedFile?"
          fields << FieldSpec.new(
            method_name: "file",
            raw_name: "",
            crystal_type: c_type,
            schema: ParamSchema.new(type: "string", format: "binary"),
            required: is_req,
            is_body_file: true,
          )
        end
      end

      fields
    end

    def self.crystal_type_for(schema : ParamSchema, required : Bool) : String
      types = schema.types
      if types.empty?
        return required ? "JSON::Any" : "JSON::Any?"
      end

      parts = [] of String
      has_nil = false

      types.each do |t|
        case t
        when "string"
          parts << "String" unless parts.includes?("String")
        when "integer"
          parts << "Int64" unless parts.includes?("Int64")
        when "number"
          parts << "Float64" unless parts.includes?("Float64")
        when "boolean"
          parts << "Bool" unless parts.includes?("Bool")
        when "array"
          item_type = if items = schema.items
                        crystal_type_for(items, true)
                      else
                        "JSON::Any"
                      end
          arr_type = "Array(#{item_type})"
          parts << arr_type unless parts.includes?(arr_type)
        when "object"
          obj_type = "Hash(String, JSON::Any)"
          parts << obj_type unless parts.includes?(obj_type)
        when "null"
          has_nil = true
        when "file"
          parts << "::Routewig::UploadedFile" unless parts.includes?("::Routewig::UploadedFile")
        else
          parts << "JSON::Any" unless parts.includes?("JSON::Any")
        end
      end

      if parts.empty?
        return "Nil"
      end

      if has_nil
        parts << "Nil" unless parts.includes?("Nil")
      end

      parts.join(" | ")
    end

    private def self.validate_method_name!(raw : String, route_label : String) : String
      unless raw.matches?(/\A[a-z_][a-z0-9_]*\z/)
        raise OpenApiParseError.new("Invalid parameter name '#{raw}' for Crystal accessor on #{route_label}: must match /^[a-z_][a-z0-9_]*$/")
      end
      if CRYSTAL_KEYWORDS.includes?(raw)
        raise OpenApiParseError.new("Parameter name '#{raw}' is a Crystal reserved keyword on #{route_label}")
      end
      raw
    end

    private def self.emit_struct(io : IO, struct_name : String, fields : Array(FieldSpec)) : Nil
      io << "struct " << struct_name << "\n"
      io << "  include ::Routewig::TypedParams\n\n"

      fields.each do |f|
        io << "  getter " << f.method_name << " : " << f.crystal_type << "\n"
      end

      io << "\n"
      if fields.empty?
        io << "  def initialize\n  end\n\n"
        io << "  def self.from_request(req : ::Routewig::Request) : self\n"
        io << "    new\n"
        io << "  end\n"
      else
        io << "  def initialize(\n"
        fields.each do |f|
          io << "    @" << f.method_name << " : " << f.crystal_type << ",\n"
        end
        io << "  )\n  end\n\n"

        io << "  def self.from_request(req : ::Routewig::Request) : self\n"
        io << "    new(\n"
        fields.each do |f|
          io << "      " << f.method_name << ": " << extract_expression(f) << ",\n"
        end
        io << "    )\n"
        io << "  end\n"
      end

      io << "end\n\n"
    end

    private def self.extract_expression(f : FieldSpec) : String
      if f.is_body_file?
        return f.required? ? "req.file" : "req.file?"
      end

      if f.is_file?
        key = f.raw_name.inspect
        return f.required? ? "req.file(#{key})" : "req.file?(#{key})"
      end

      if f.is_file_array?
        key = f.raw_name.inspect
        return "req.files(#{key})"
      end

      if f.raw_name == "__body__"
        if f.crystal_type.ends_with?("?") || f.crystal_type.includes?("Nil")
          return "req.permitted_body.try(&.as_h?)"
        else
          return "(req.permitted_body.try(&.as_h?) || {} of String => JSON::Any)"
        end
      end

      key = f.raw_name.inspect
      extract_json_value_expr("req.input[#{key}]?", f.schema, f.crystal_type)
    end

    private def self.extract_json_value_expr(src : String, schema : ParamSchema, crystal_type : String) : String
      allows_nil = crystal_type == "Nil" || crystal_type.ends_with?("?") || crystal_type.split(" | ").includes?("Nil")
      non_nil_types = schema.types.reject("null")

      if non_nil_types.empty?
        return "nil" if schema.types.includes?("null")
        return allows_nil ? src : "(#{src} || raise ::Routewig::BadRequestError.new(\"Missing parameter\"))"
      end

      if non_nil_types.size == 1
        t = non_nil_types[0]
        return single_type_expr(src, t, schema, allows_nil)
      end

      # Union of multiple non-null types
      fallback = allows_nil ? "nil" : zero_expr_for(non_nil_types[0], schema)
      String.build do |s|
        s << "begin\n"
        s << "        if __v = #{src}\n"
        s << "          case __raw = __v.raw\n"
        non_nil_types.each do |t|
          case t
          when "string"
            s << "          when String then __raw.as(#{crystal_type})\n"
          when "integer"
            s << "          when Int64 then __raw.as(#{crystal_type})\n"
          when "number"
            s << "          when Float64 then __raw.as(#{crystal_type})\n"
            unless non_nil_types.includes?("integer")
              s << "          when Int64 then __raw.to_f64.as(#{crystal_type})\n"
            end
          when "boolean"
            s << "          when Bool then __raw.as(#{crystal_type})\n"
          when "array"
            item_t = schema.items ? crystal_type_for(schema.items.not_nil!, true) : "JSON::Any"
            s << "          when Array(JSON::Any) then __raw.map { |__el| #{extract_json_value_expr("__el", schema.items || ParamSchema.new, item_t)} }.as(#{crystal_type})\n"
          when "object"
            s << "          when Hash(String, JSON::Any) then __raw.as(#{crystal_type})\n"
          end
        end
        s << "          else (#{fallback}).as(#{crystal_type})\n"
        s << "          end\n"
        s << "        else\n"
        s << "          (#{fallback}).as(#{crystal_type})\n"
        s << "        end\n"
        s << "      end"
      end
    end

    private def self.single_type_expr(src : String, type : String, schema : ParamSchema, allows_nil : Bool) : String
      case type
      when "string"
        allows_nil ? "(#{src}).try(&.as_s?)" : "((#{src}).try(&.as_s?) || \"\")"
      when "integer"
        allows_nil ? "(#{src}).try(&.as_i64?)" : "((#{src}).try(&.as_i64?) || 0_i64)"
      when "number"
        conv = "(#{src}).try { |__v| __r = __v.raw; __r.is_a?(Float64) ? __r : (__r.is_a?(Int64) ? __r.to_f64 : nil) }"
        allows_nil ? conv : "(#{conv} || 0.0)"
      when "boolean"
        if allows_nil
          "(#{src}).try(&.as_bool?)"
        else
          "begin; __b = (#{src}).try(&.as_bool?); __b.nil? ? false : __b; end"
        end
      when "array"
        item_schema = schema.items || ParamSchema.new
        item_t = schema.items ? crystal_type_for(item_schema, true) : "JSON::Any"
        if allows_nil
          "(#{src}).try(&.as_a?).try { |__a| __a.map { |__el| #{extract_json_value_expr("(__el.as(JSON::Any?))", item_schema, item_t)} } }"
        else
          "((#{src}).try(&.as_a?).try { |__a| __a.map { |__el| #{extract_json_value_expr("(__el.as(JSON::Any?))", item_schema, item_t)} } } || [] of #{item_t})"
        end
      when "object"
        allows_nil ? "(#{src}).try(&.as_h?)" : "((#{src}).try(&.as_h?) || {} of String => JSON::Any)"
      else
        allows_nil ? src : "(#{src} || JSON::Any.new(nil))"
      end
    end

    private def self.zero_expr_for(type : String, schema : ParamSchema) : String
      case type
      when "string"  then %("")
      when "integer" then "0_i64"
      when "number"  then "0.0"
      when "boolean" then "false"
      when "array"
        item_t = schema.items ? crystal_type_for(schema.items.not_nil!, true) : "JSON::Any"
        "[] of #{item_t}"
      when "object" then "{} of String => JSON::Any"
      else               "JSON::Any.new(nil)"
      end
    end
  end
end
