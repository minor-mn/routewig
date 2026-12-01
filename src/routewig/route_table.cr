require "uri"

module Routewig
  # メモリ上に最適化されたルーティングテーブル。
  #
  # - 静的パス（パラメータ無し）は `Hash` による O(1) ルックアップ
  # - 動的パス（`{param}` や `{name}.json` 等の部分テンプレート含む）はセグメント木で照合
  # - セグメント分割後にパーセントデコードを行い、`%2F` が区切り文字になるのを防ぐ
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
        @node : Node
      )
      end
    end

    private class Node
      getter static_children : Hash(String, Node)
      getter template_children : Array(TemplateChild)
      getter param_children : Array(ParamChild)
      property route : BoundRoute?

      def initialize
        @static_children = {} of String => Node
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

    # ルートを追加する。同一メソッド・同一構造のパスが既にある場合は警告メッセージを返す。
    def add(entry : RouteEntry, handler : HandlerProc) : String?
      method = entry.method.upcase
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
          current = (current.static_children[seg] ||= Node.new)
        end
      end

      warning = current.route ? "Duplicate dynamic route: #{method} #{norm_path} (overwritten by #{entry.operation_id})" : nil
      current.route = bound
      warning
    end

    def match(method : String, path : String) : MatchResult?
      upper_method = method.upcase
      if result = match_exact_method(upper_method, path)
        return result
      end

      if upper_method == "HEAD"
        return match_exact_method("GET", path)
      end

      nil
    end

    private def match_exact_method(method : String, path : String) : MatchResult?
      norm_path = self.class.normalize_path(path)
      validate_raw_path!(norm_path)

      if bucket = @static_routes[method]?
        if bound = bucket[norm_path]?
          return MatchResult.new(bound, {} of String => String)
        end
      end

      root = @dynamic_trees[method]?
      return nil unless root

      segments = split_segments(norm_path)
      params = {} of String => String
      if bound = search_node(root, segments, 0, params)
        return MatchResult.new(bound, params)
      end

      nil
    end

    private def validate_raw_path!(norm_path : String) : Nil
      unless norm_path.valid_encoding?
        raise BadRequestError.new("Invalid UTF-8 sequence in path")
      end
      norm_path.each_byte do |b|
        if b < 0x20 || b == 0x7F
          raise BadRequestError.new("Control character is not allowed in path")
        end
      end
    end

    def self.normalize_path(path : String) : String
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

    private def search_node(node : Node, segments : Array(String), index : Int32, params : Hash(String, String)) : BoundRoute?
      if index == segments.size
        return node.route
      end

      raw_seg = segments[index]
      decoded_seg = decode_segment(raw_seg)

      # 1. 静的セグメントを最優先（デコード前とデコード後の一致を確認）
      if static_child = node.static_children[raw_seg]? || node.static_children[decoded_seg]?
        if found = search_node(static_child, segments, index + 1, params)
          return found
        end
      end

      # 2. 部分テンプレートセグメント（例: `{name}.json`）を探索
      node.template_children.each do |tpl_child|
        next unless match_data = tpl_child.regex.match(decoded_seg)

        captured_ok = true
        saved = {} of String => String?
        tpl_child.param_names.each_with_index do |name, i|
          val = match_data[i + 1]
          if regex = tpl_child.param_patterns[name]?
            unless regex.matches?(val)
              captured_ok = false
              break
            end
          end
          saved[name] = params[name]?
          params[name] = val
        end

        if captured_ok
          if found = search_node(tpl_child.node, segments, index + 1, params)
            return found
          end
        end

        saved.each do |k, prev_val|
          if prev_val
            params[k] = prev_val
          else
            params.delete(k)
          end
        end
      end

      # 3. 単一パラメータセグメント（`{id}`）を探索
      node.param_children.each do |param_child|
        if regex = param_child.pattern
          next unless regex.matches?(decoded_seg)
        end

        prev_had = params.has_key?(param_child.name)
        prev_val = params[param_child.name]?
        params[param_child.name] = decoded_seg

        if found = search_node(param_child.node, segments, index + 1, params)
          return found
        end

        if prev_had && prev_val
          params[param_child.name] = prev_val
        else
          params.delete(param_child.name)
        end
      end

      nil
    end
  end
end
