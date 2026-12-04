module Routewig
  annotation Ignore
  end

  annotation Operation
  end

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

        def __routewig_handler_for__(op_id : String) : ::Routewig::RouteTable::HandlerProc?
          normalized = op_id.gsub('-', '_').underscore
          case normalized
          \{% for item in candidates %}
          when \{% for k, idx in item[:op_keys] %}\{% if idx > 0 %}, \{% end %}\{{ k }}\{% end %}
            \{% if item[:arg_count] == 0 %}
              ->(_req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }})
              }
            \{% else %}
              ->(req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }}(req))
              }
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

  abstract class BaseController
    include Controller
  end
end
