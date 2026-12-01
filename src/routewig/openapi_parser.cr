require "yaml"

module Routewig
  class OpenApiParseError < Exception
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

    def initialize(
      @method : String,
      @path : String,
      @operation_id : String,
      @controller_name : String? = nil,
      @tags : Array(String) = [] of String,
      @param_patterns : Hash(String, Regex) = {} of String => Regex,
      @max_body_size : Int64? = nil,
      @has_max_body_size : Bool = false
    )
    end
  end

  struct ParseResult
    getter routes : Array(RouteEntry)
    getter warnings : Array(String)

    def initialize(@routes : Array(RouteEntry) = [] of RouteEntry, @warnings : Array(String) = [] of String)
    end
  end

  # OpenAPI 3.x の YAML を寛容にパースする。
  # `strict: false`（デフォルト）では省略や不正定義があっても例外で落とさず警告を記録する。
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

      normalized_base = normalize_base_path(base_path)
      routes = [] of RouteEntry

      paths_node.each do |raw_path, path_item|
        path_str = raw_path.as_s?
        next unless path_str
        path_map = path_item.as_h?
        next unless path_map

        full_path = join_paths(normalized_base, path_str)
        path_level_patterns = extract_param_patterns(path_map[YAML::Any.new("parameters")]?, warnings)

        HTTP_METHODS.each do |http_method|
          op_node = path_map[YAML::Any.new(http_method)]?.try(&.as_h?)
          next unless op_node

          op_id = op_node[YAML::Any.new("operationId")]?.try(&.as_s?) ||
                  op_node[YAML::Any.new("x-handler")]?.try(&.as_s?) ||
                  default_operation_id(http_method, full_path)

          controller_name = op_node[YAML::Any.new("x-controller")]?.try(&.as_s?)
          tags = extract_tags(op_node[YAML::Any.new("tags")]?)

          patterns = path_level_patterns.dup
          op_patterns = extract_param_patterns(op_node[YAML::Any.new("parameters")]?, warnings)
          patterns.merge!(op_patterns)

          has_max_body, max_body_val = extract_max_body_size(op_node, warnings)

          routes << RouteEntry.new(
            method: http_method.upcase,
            path: full_path,
            operation_id: op_id,
            controller_name: controller_name,
            tags: tags,
            param_patterns: patterns,
            max_body_size: max_body_val,
            has_max_body_size: has_max_body
          )
        end
      end

      ParseResult.new(routes, warnings)
    rescue ex : YAML::ParseException
      raise OpenApiParseError.new("Invalid OpenAPI YAML: #{ex.message}") if strict
      ParseResult.new(warnings: ["Invalid OpenAPI YAML: #{ex.message}"])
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

    private def self.extract_param_patterns(params_node : YAML::Any?, warnings : Array(String)) : Hash(String, Regex)
      patterns = {} of String => Regex
      return patterns unless params_node
      arr = params_node.as_a?
      return patterns unless arr

      arr.each do |param_any|
        param_map = param_any.as_h?
        next unless param_map

        location = param_map[YAML::Any.new("in")]?.try(&.as_s?)
        next unless location == "path"

        name = param_map[YAML::Any.new("name")]?.try(&.as_s?)
        next unless name

        pattern_str = param_map[YAML::Any.new("x-pattern")]?.try(&.as_s?) ||
                      param_map[YAML::Any.new("schema")]?.try(&.as_h?).try { |s| s[YAML::Any.new("pattern")]?.try(&.as_s?) }
        next unless pattern_str

        if regex = safe_compile_regex(pattern_str)
          patterns[name] = regex
        else
          warnings << "Invalid regex pattern for path parameter '#{name}': #{pattern_str}"
        end
      end

      patterns
    end

    # 常に `\A(?:...)\z` で囲み、`^a|b$` のような選択子による部分一致を防ぐ。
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
                     when nil, "b"       then 1_i64
                     when "kb", "k"      then 1000_i64
                     when "kib"          then 1024_i64
                     when "mb", "m"      then 1000_i64 * 1000_i64
                     when "mib"          then 1024_i64 * 1024_i64
                     when "gb", "g"      then 1000_i64 * 1000_i64 * 1000_i64
                     when "gib"          then 1024_i64 * 1024_i64 * 1024_i64
                     else                     return nil
                     end
        num * multiplier
      end
    rescue OverflowError
      nil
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
