require "uri"

module Routewig
  class RouteTable
    alias HandlerProc = Proc(Request, Response)

    class BoundRoute
      getter entry : RouteEntry
      getter handler : HandlerProc

      def initialize(@entry : RouteEntry, @handler : HandlerProc)
      end
    end

    struct MatchResult
      getter route : BoundRoute
      getter params : Hash(String, String)

      def initialize(@route : BoundRoute, @params : Hash(String, String))
      end
    end

    private class ParamChild
      getter name : String
      getter pattern : Regex?
      getter node : Node

      def initialize(@name : String, @pattern : Regex?, @node : Node)
      end
    end

    private class TemplateChild
      getter template : String
      getter regex : Regex
      getter param_names : Array(String)
      getter param_patterns : Hash(String, Regex)
      getter node : Node

      def initialize(
        @template : String,
        @regex : Regex,
        @param_names : Array(String),
        @param_patterns : Hash(String, Regex),
        @node : Node,
      )
      end
    end

    private class Node
      getter static_children : Hash(Bytes, Node)
      getter template_children : Array(TemplateChild)
      getter param_children : Array(ParamChild)
      property route : BoundRoute?

      def initialize
        @static_children = {} of Bytes => Node
        @template_children = [] of TemplateChild
        @param_children = [] of ParamChild
        @route = nil
      end
    end

    @static_routes : Hash(String, Hash(String, BoundRoute))
    @dynamic_trees : Hash(String, Node)

    def initialize
      @static_routes = {} of String => Hash(String, BoundRoute)
      @dynamic_trees = {} of String => Node
    end

    def clear : Nil
      @static_routes.clear
      @dynamic_trees.clear
    end

    def empty? : Bool
      @static_routes.empty? && @dynamic_trees.empty?
    end

    def add(entry : RouteEntry, handler : HandlerProc) : String?
      method = normalize_method(entry.method)
      norm_path = self.class.normalize_path(entry.path)
      bound = BoundRoute.new(entry, handler)

      if !norm_path.includes?("{")
        bucket = (@static_routes[method] ||= {} of String => BoundRoute)
        warning = bucket.has_key?(norm_path) ? "Duplicate static route: #{method} #{norm_path} (overwritten by #{entry.operation_id})" : nil
        bucket[norm_path] = bound
        return warning
      end

      segments = split_segments(norm_path)
      root = (@dynamic_trees[method] ||= Node.new)
      current = root

      segments.each do |seg|
        if param_name = extract_full_param_name(seg)
          pattern = entry.param_patterns[param_name]?
          existing = current.param_children.find { |c| c.name == param_name && c.pattern == pattern }
          if existing
            current = existing.node
          else
            child_node = Node.new
            child = ParamChild.new(param_name, pattern, child_node)
            if pattern
              current.param_children.unshift(child)
            else
              current.param_children << child
            end
            current = child_node
          end
        elsif seg.includes?("{") && seg.includes?("}")
          regex, names = compile_template_segment(seg)
          existing = current.template_children.find { |c| c.template == seg && c.param_patterns == entry.param_patterns }
          if existing
            current = existing.node
          else
            child_node = Node.new
            current.template_children << TemplateChild.new(seg, regex, names, entry.param_patterns, child_node)
            current = child_node
          end
        else
          current = (current.static_children[seg.to_slice] ||= Node.new)
        end
      end

      warning = current.route ? "Duplicate dynamic route: #{method} #{norm_path} (overwritten by #{entry.operation_id})" : nil
      current.route = bound
      warning
    end

    def match(method : String, path : String) : MatchResult?
      upper_method = normalize_method(method)
      norm_path = self.class.normalize_path(path)
      has_percent = validate_raw_path!(norm_path)

      if result = match_normalized(upper_method, norm_path, has_percent)
        return result
      end

      if upper_method == "HEAD"
        return match_normalized("GET", norm_path, has_percent)
      end

      nil
    end

    # Methods registered for *path*, for the `Allow` header of a 405 response.
    def allowed_methods(path : String) : Array(String)
      allowed = (@static_routes.keys | @dynamic_trees.keys).select { |m| match(m, path) }
      allowed << "HEAD" if allowed.includes?("GET") && !allowed.includes?("HEAD")
      allowed.sort
    end

    private def normalize_method(method : String) : String
      case method
      when "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"
        method
      else
        method.upcase
      end
    end

    private def match_normalized(method : String, norm_path : String, has_percent : Bool) : MatchResult?
      if bucket = @static_routes[method]?
        if bound = bucket[norm_path]?
          return MatchResult.new(bound, {} of String => String)
        end
      end

      root = @dynamic_trees[method]?
      return nil unless root
      return nil if norm_path.bytesize <= 1 # "/" is always a static route

      path_bytes = norm_path.to_slice
      matched_route, matched_params = search_node(root, path_bytes, 1, has_percent)
      if matched_route
        return MatchResult.new(matched_route, matched_params || {} of String => String)
      end

      nil
    end

    # Validates UTF-8 and rejects control characters in a single pass.
    # Returns true if the path contains any '%' byte.
    private def validate_raw_path!(norm_path : String) : Bool
      has_percent = false
      has_non_ascii = false
      slice = norm_path.to_slice
      i = 0
      len = slice.size
      while i < len
        b = slice.unsafe_fetch(i)
        if b < 0x20_u8 || b == 0x7F_u8
          raise BadRequestError.new("Control character is not allowed in path")
        elsif b == 0x25_u8 # '%'
          has_percent = true
        elsif b >= 0x80_u8
          has_non_ascii = true
        end
        i += 1
      end

      if has_non_ascii && !norm_path.valid_encoding?
        raise BadRequestError.new("Invalid UTF-8 sequence in path")
      end

      has_percent
    end

    def self.normalize_path(path : String) : String
      size = path.bytesize
      if size == 1 && path.byte_at(0) == 0x2f_u8 # "/"
        return path
      end
      if size > 1 && path.byte_at(0) == 0x2f_u8
        last = path.byte_at(size - 1)
        if last != 0x2f_u8 && last > 0x20_u8 && last < 0x7f_u8
          return path
        end
      end

      trimmed = path.strip
      return "/" if trimmed.empty? || trimmed == "/"
      trimmed = "/#{trimmed}" unless trimmed.starts_with?("/")
      trimmed = trimmed.rstrip("/")
      trimmed.empty? ? "/" : trimmed
    end

    private def split_segments(norm_path : String) : Array(String)
      return [] of String if norm_path == "/"
      norm_path[1..].split('/')
    end

    private def slice_has_percent?(slice : Bytes) : Bool
      i = 0
      len = slice.size
      while i < len
        return true if slice.unsafe_fetch(i) == 0x25_u8
        i += 1
      end
      false
    end

    private def find_slash(path_bytes : Bytes, start_pos : Int32) : Int32
      i = start_pos
      len = path_bytes.size
      while i < len
        return i if path_bytes.unsafe_fetch(i) == 0x2f_u8
        i += 1
      end
      -1
    end

    private def decode_segment(seg : String) : String
      decoded = begin
        URI.decode(seg)
      rescue ArgumentError
        raise BadRequestError.new("Invalid percent-encoding in path")
      end

      unless decoded.valid_encoding?
        raise BadRequestError.new("Invalid UTF-8 sequence in path")
      end

      decoded.each_byte do |b|
        if b < 0x20 || b == 0x7F
          raise BadRequestError.new("Control character is not allowed in path")
        end
      end

      decoded
    end

    private def extract_full_param_name(segment : String) : String?
      if segment.starts_with?("{") && segment.ends_with?("}") && segment.size > 2
        inner = segment[1..-2]
        return inner unless inner.includes?("{") || inner.includes?("}")
      end
      nil
    end

    private def compile_template_segment(segment : String) : Tuple(Regex, Array(String))
      names = [] of String
      pattern_io = String::Builder.new
      pattern_io << "\\A"

      idx = 0
      while idx < segment.size
        open_idx = segment.index('{', idx)
        unless open_idx
          pattern_io << Regex.escape(segment[idx..])
          break
        end

        if open_idx > idx
          pattern_io << Regex.escape(segment[idx...open_idx])
        end

        close_idx = segment.index('}', open_idx + 1)
        unless close_idx
          pattern_io << Regex.escape(segment[open_idx..])
          break
        end

        name = segment[(open_idx + 1)...close_idx]
        names << name
        pattern_io << "(.+?)"
        idx = close_idx + 1
      end

      pattern_io << "\\z"
      {Regex.new(pattern_io.to_s), names}
    end

    private def search_node(
      node : Node,
      path_bytes : Bytes,
      pos : Int32,
      has_percent : Bool,
    ) : Tuple(BoundRoute?, Hash(String, String)?)
      if pos > path_bytes.size
        return {node.route, nil}
      end

      slash_idx = find_slash(path_bytes, pos)
      if slash_idx >= 0
        seg_slice = path_bytes[pos, slash_idx - pos]
        next_pos = slash_idx + 1
      else
        seg_slice = path_bytes[pos, path_bytes.size - pos]
        next_pos = path_bytes.size + 1
      end

      decoded_str : String? = nil
      if has_percent && slice_has_percent?(seg_slice)
        decoded_str = decode_segment(String.new(seg_slice))
      end

      unless node.static_children.empty?
        static_child = node.static_children[seg_slice]?
        if static_child.nil? && decoded_str
          static_child = node.static_children[decoded_str.to_slice]?
        end
        if static_child
          found_route, found_params = search_node(static_child, path_bytes, next_pos, has_percent)
          return {found_route, found_params} if found_route
        end
      end

      unless node.template_children.empty?
        seg_str = decoded_str || String.new(seg_slice)
        node.template_children.each do |tpl_child|
          next unless match_data = tpl_child.regex.match(seg_str)

          captured_ok = true
          tpl_child.param_names.each_with_index do |name, i|
            if regex = tpl_child.param_patterns[name]?
              unless regex.matches?(match_data[i + 1])
                captured_ok = false
                break
              end
            end
          end

          if captured_ok
            found_route, found_params = search_node(tpl_child.node, path_bytes, next_pos, has_percent)
            if found_route
              params = found_params || {} of String => String
              tpl_child.param_names.each_with_index do |name, i|
                params[name] = match_data[i + 1] unless params.has_key?(name)
              end
              return {found_route, params}
            end
          end
        end
      end

      unless node.param_children.empty?
        seg_str_cache : String? = decoded_str
        node.param_children.each do |param_child|
          if regex = param_child.pattern
            seg_str_cache ||= String.new(seg_slice)
            next unless regex.matches?(seg_str_cache)
          end

          found_route, found_params = search_node(param_child.node, path_bytes, next_pos, has_percent)
          if found_route
            params = found_params || {} of String => String
            unless params.has_key?(param_child.name)
              seg_str_cache ||= String.new(seg_slice)
              params[param_child.name] = seg_str_cache
            end
            return {found_route, params}
          end
        end
      end

      {nil, nil}
    end
  end
end
