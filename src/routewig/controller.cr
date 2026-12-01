module Routewig
  # コントローラ内の public メソッドをハンドラ自動登録から除外するためのアノテーション。
  annotation Ignore
  end

  # 明示的に OpenAPI の operationId を指定するためのアノテーション。
  # 引数なしメソッドや Request 型注釈を省略したメソッドも `@[Routewig::Operation]` で登録できる。
  annotation Operation
  end

  # コントローラ側に `include Routewig::Controller` するだけで、
  # コンパイル時に安全なディスパッチテーブルを自動生成するモジュール。
  module Controller
    macro included
      macro inherited
        include ::Routewig::Controller
      end

      macro finished
        \{%
          excluded_methods = %w[
            initialize call before_dispatch not_found_response
            __routewig_has_operation? __routewig_dispatch__
          ]
          candidates = [] of Nil

          @type.methods.each do |m|
            m_name = m.name.stringify
            op_ann = m.annotation(::Routewig::Operation)

            is_candidate = m.visibility == :public &&
                           !m.annotation(::Routewig::Ignore) &&
                           !excluded_methods.includes?(m_name) &&
                           !m_name.starts_with?("__") &&
                           !m_name.ends_with?("=") &&
                           !m_name.ends_with?("?") &&
                           !m_name.ends_with?("!")

            if is_candidate
              has_request_type = false
              if m.args.size == 1
                arg_type = m.args[0].restriction
                if !arg_type.is_a?(Nop)
                  type_str = arg_type.stringify
                  has_request_type = (type_str == "Routewig::Request" || type_str == "::Routewig::Request" || type_str == "Request")
                end
              end

              # 安全のため、Request 型が明示された 1 引数メソッド、または @[Routewig::Operation] 付きのみを登録する
              is_valid = has_request_type || (op_ann != nil && (m.args.size == 0 || m.args.size == 1))

              if is_valid
                keys = [m_name.gsub(/-/, "_").underscore]
                if op_ann && (custom_id = op_ann[0])
                  raw_id = custom_id.is_a?(StringLiteral) ? custom_id : custom_id.stringify
                  keys << raw_id.gsub(/-/, "_").underscore
                end
                candidates << {method_name: m_name, op_keys: keys.uniq, arg_count: m.args.size}
              end
            end
          end

          has_parent_ctrl = @type.superclass && (@type.superclass < ::Routewig::Controller)
        %}

        def __routewig_has_operation?(op_id : String) : Bool
          normalized = op_id.gsub('-', '_').underscore
          case normalized
          \{% for item in candidates %}
          when \{% for k, idx in item[:op_keys] %}\{% if idx > 0 %}, \{% end %}\{{ k }}\{% end %}
            true
          \{% end %}
          else
            \{% if has_parent_ctrl %}
              super
            \{% else %}
              false
            \{% end %}
          end
        end

        def __routewig_dispatch__(op_id : String, req : ::Routewig::Request) : ::Routewig::Response?
          normalized = op_id.gsub('-', '_').underscore
          case normalized
          \{% for item in candidates %}
          when \{% for k, idx in item[:op_keys] %}\{% if idx > 0 %}, \{% end %}\{{ k }}\{% end %}
            \{% if item[:arg_count] == 0 %}
              ::Routewig::Response.from(\{{ item[:method_name].id }})
            \{% else %}
              ::Routewig::Response.from(\{{ item[:method_name].id }}(req))
            \{% end %}
          \{% end %}
          else
            \{% if has_parent_ctrl %}
              super
            \{% else %}
              nil
            \{% end %}
          end
        end
      end
    end
  end

  # Rails 風の継承スタイルを好む場合に利用できるベースクラス。
  abstract class BaseController
    include Controller
  end
end
