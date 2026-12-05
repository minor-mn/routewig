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
               dispatch_mode = nil
               params_type = nil

               if m.args.size == 0
                 dispatch_mode = :no_args if op_ann != nil
               elsif m.args.size == 1
                 arg0_type = m.args[0].restriction
                 if !arg0_type.is_a?(Nop)
                   type_str = arg0_type.stringify
                   if type_str == "Routewig::Request" || type_str == "::Routewig::Request" || type_str == "Request"
                     dispatch_mode = :req_only
                   elsif (resolved = arg0_type.resolve?) && (resolved < ::Routewig::TypedParams)
                     dispatch_mode = :params_only
                     params_type = resolved
                   elsif op_ann != nil
                     dispatch_mode = :req_only
                   end
                 elsif op_ann != nil
                   dispatch_mode = :req_only
                 end
               elsif m.args.size == 2
                 arg0_type = m.args[0].restriction
                 arg1_type = m.args[1].restriction
                 if !arg0_type.is_a?(Nop) && !arg1_type.is_a?(Nop)
                   t0_str = arg0_type.stringify
                   is_req0 = (t0_str == "Routewig::Request" || t0_str == "::Routewig::Request" || t0_str == "Request")
                   if is_req0 && (resolved1 = arg1_type.resolve?) && (resolved1 < ::Routewig::TypedParams)
                     dispatch_mode = :req_and_params
                     params_type = resolved1
                   end
                 end
               end

               if dispatch_mode != nil
                 keys = [m_name.gsub(/-/, "_").underscore]
                 if op_ann && (custom_id = op_ann[0])
                   raw_id = custom_id.is_a?(StringLiteral) ? custom_id : custom_id.stringify
                   keys << raw_id.gsub(/-/, "_").underscore
                 end
                 candidates << {method_name: m_name, op_keys: keys.uniq, mode: dispatch_mode, params_type: params_type}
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
            \{% if item[:mode] == :no_args %}
              ->(_req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }})
              }
            \{% elsif item[:mode] == :req_only %}
              ->(req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }}(req))
              }
            \{% elsif item[:mode] == :params_only %}
              ->(req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }}(\{{ item[:params_type] }}.from_request(req)))
              }
            \{% elsif item[:mode] == :req_and_params %}
              ->(req : ::Routewig::Request) : ::Routewig::Response {
                ::Routewig::Response.from(\{{ item[:method_name].id }}(req, \{{ item[:params_type] }}.from_request(req)))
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
            \{% if item[:mode] == :no_args %}
              ::Routewig::Response.from(\{{ item[:method_name].id }})
            \{% elsif item[:mode] == :req_only %}
              ::Routewig::Response.from(\{{ item[:method_name].id }}(req))
            \{% elsif item[:mode] == :params_only %}
              ::Routewig::Response.from(\{{ item[:method_name].id }}(\{{ item[:params_type] }}.from_request(req)))
            \{% elsif item[:mode] == :req_and_params %}
              ::Routewig::Response.from(\{{ item[:method_name].id }}(req, \{{ item[:params_type] }}.from_request(req)))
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
