require "http/server"

module Routewig
  struct MountedController
    getter controller : Controller
    getter tag : String?
    getter name : String?

    def initialize(@controller : Controller, @tag : String? = nil, @name : String? = nil)
    end
  end

  module Router
    include HTTP::Handler

    macro included
      include ::HTTP::Handler
      include ::Routewig::Controller
    end

    @routewig_table : RouteTable?
    @routewig_entries : Array(RouteEntry)?
    @routewig_controllers : Array(MountedController)?
    @routewig_default_headers : Hash(String, String)?
    @routewig_unresolved : Array(String)?
    @routewig_warnings : Array(String)?
    @routewig_fallthrough : Bool?
    @routewig_max_body_size : Int64?
    @routewig_max_body_size_set : Bool?
    @routewig_security_schemes : Hash(String, SecurityScheme)?
    @routewig_security_handlers : Hash(String, Proc(Request, String, Array(String), Bool))?
    @routewig_default_responses : Hash(String, ResponseSpec)?
    @routewig_unknown_param_policy : UnknownParamPolicy?
    @routewig_strict : Bool?
    @routewig_trusted_proxies : Array(TrustedProxy)?
    @routewig_trusted_proxies_set : Bool?

    def route_table : RouteTable
      @routewig_table ||= RouteTable.new
    end

    def strict : Bool
      @routewig_strict == true
    end

    def strict? : Bool
      strict
    end

    def strict=(value : Bool) : Bool
      @routewig_strict = value
    end

    def unknown_param_policy : UnknownParamPolicy
      @routewig_unknown_param_policy || (strict ? UnknownParamPolicy::Reject : UnknownParamPolicy::Allow)
    end

    def unknown_param_policy=(policy : UnknownParamPolicy) : UnknownParamPolicy
      @routewig_unknown_param_policy = policy
    end

    def default_headers : Hash(String, String)
      @routewig_default_headers ||= {} of String => String
    end

    def security_schemes : Hash(String, SecurityScheme)
      @routewig_security_schemes ||= {} of String => SecurityScheme
    end

    def default_responses : Hash(String, ResponseSpec)
      @routewig_default_responses ||= {} of String => ResponseSpec
    end

    def unresolved_security_schemes : Array(String)
      handlers = __routewig_security_handlers__
      missing = [] of String
      __routewig_entries__.each do |entry|
        entry.security.each do |group|
          group.each_key do |scheme_name|
            unless handlers.has_key?(scheme_name) || missing.includes?(scheme_name)
              missing << scheme_name
            end
          end
        end
      end
      missing
    end

    def register_security(scheme_name : String, &block : Request, String, Array(String) -> T) : self forall T
      __routewig_security_handlers__[scheme_name] = ->(req : Request, credential : String, scopes : Array(String)) : Bool {
        result = block.call(req, credential, scopes)
        case result
        when Nil
          false
        when Bool
          if result
            req.__routewig_set_auth_meta__(scheme_name, credential) unless req.auth_scheme
          end
          result
        else
          req.set_auth(result, scheme: scheme_name, credential: credential)
          true
        end
      }
      self
    end

    def unresolved_operations : Array(String)
      @routewig_unresolved ||= [] of String
    end

    def openapi_warnings : Array(String)
      @routewig_warnings ||= [] of String
    end

    def fallthrough : Bool
      @routewig_fallthrough == true
    end

    def fallthrough=(value : Bool) : Bool
      @routewig_fallthrough = value
    end

    def max_body_size : Int64?
      if @routewig_max_body_size_set
        @routewig_max_body_size
      else
        Request::DEFAULT_MAX_BODY_SIZE
      end
    end

    def max_body_size=(value : Int64?) : Int64?
      @routewig_max_body_size_set = true
      @routewig_max_body_size = value
    end

    def trusted_proxies : Array(String)
      if proxies = effective_trusted_proxies
        proxies.map(&.raw)
      else
        [] of String
      end
    end

    def trusted_proxies=(proxies : Enumerable(String)) : Array(String)
      parsed = [] of TrustedProxy
      proxies.each do |spec|
        tp = TrustedProxy.parse?(spec)
        raise ArgumentError.new("Invalid trusted proxy IP or CIDR: #{spec}") unless tp
        parsed << tp
      end
      @routewig_trusted_proxies_set = true
      @routewig_trusted_proxies = parsed.empty? ? nil : parsed
      parsed.map(&.raw)
    end

    private def effective_trusted_proxies : Array(TrustedProxy)?
      if @routewig_trusted_proxies_set
        @routewig_trusted_proxies
      else
        TrustedProxy::DEFAULT_LOCAL
      end
    end

    def load_openapi_file(path : String, base_path : String = "", strict : Bool? = nil) : self
      effective_strict = strict.nil? ? self.strict : strict
      @routewig_strict = true if strict == true
      result = OpenApiParser.parse_file_with_warnings(path, base_path, effective_strict)
      @routewig_entries = result.routes
      @routewig_warnings = result.warnings.dup
      @routewig_security_schemes = result.security_schemes
      @routewig_default_responses = result.default_responses
      __routewig_rebuild_table__
      self
    end

    def load_openapi_yaml(yaml : String, base_path : String = "", strict : Bool? = nil) : self
      effective_strict = strict.nil? ? self.strict : strict
      @routewig_strict = true if strict == true
      result = OpenApiParser.parse_yaml_with_warnings(yaml, base_path, effective_strict)
      @routewig_entries = result.routes
      @routewig_warnings = result.warnings.dup
      @routewig_security_schemes = result.security_schemes
      @routewig_default_responses = result.default_responses
      __routewig_rebuild_table__
      self
    end

    def mount(controller : Controller, tag : String? = nil, name : String? = nil) : self
      ctrl_name = name || controller.class.name.split("::").last
      __routewig_controllers__ << MountedController.new(controller, tag, ctrl_name)
      __routewig_rebuild_table__
      self
    end

    def before_dispatch(req : Request)
      nil
    end

    def after_dispatch(req : Request, res : Response) : Response
      res
    end

    def bad_request_response(req : Request, ex : BadRequestError? = nil) : Response
      default_error_response(req, 400, %({"error":"bad_request"}))
    end

    def payload_too_large_response(req : Request) : Response
      default_error_response(req, 413, %({"error":"payload_too_large"}))
    end

    def unauthorized_response(req : Request, www_authenticate : String? = nil) : Response
      extra = www_authenticate ? {"WWW-Authenticate" => www_authenticate} : nil
      default_error_response(req, 401, %({"error":"unauthorized"}), extra)
    end

    def on_error(req : Request, ex : Exception) : Response
      case ex
      when UnauthorizedError
        unauthorized_response(req, ex.www_authenticate)
      when BadRequestError
        bad_request_response(req, ex)
      when PayloadTooLargeError
        payload_too_large_response(req)
      else
        default_error_response(req, 500, %({"error":"internal_server_error"}))
      end
    end

    def not_found_response(req : Request) : Response
      default_error_response(req, 404, %({"error":"not_found"}))
    end

    def call(context : HTTP::Server::Context) : Nil
      req_method = context.request.method
      req_path = context.request.path
      is_head = req_method == "HEAD" || req_method.compare("HEAD", case_insensitive: true) == 0

      matched = begin
        route_table.match(req_method, req_path)
      rescue ex : Exception
        base_req = Request.new(context, max_body_size: max_body_size, trusted_proxies: effective_trusted_proxies)
        res = safe_after_dispatch(base_req, on_error(base_req, ex))
        safe_write_response(base_req, res, context.response, is_head)
        return
      end

      unless matched
        if fallthrough && @next
          call_next(context)
          return
        end
        base_req = Request.new(context, max_body_size: max_body_size, trusted_proxies: effective_trusted_proxies)
        base_req.wrap_body_io!
        res = begin
          if (limit = max_body_size) && cl_exceeded?(context.request.headers, limit)
            payload_too_large_response(base_req)
          else
            not_found_response(base_req)
          end
        rescue ex : Exception
          on_error(base_req, ex)
        end
        res = payload_too_large_response(base_req) if base_req.body_limit_exceeded?
        res = safe_after_dispatch(base_req, res)
        safe_write_response(base_req, res, context.response, is_head)
        return
      end

      entry = matched.route.entry
      effective_limit = entry.has_max_body_size? ? entry.max_body_size : max_body_size
      req = Request.new(context, matched.params, entry, max_body_size: effective_limit, trusted_proxies: effective_trusted_proxies)

      if effective_limit && cl_exceeded?(context.request.headers, effective_limit)
        res = payload_too_large_response(req)
        res = apply_response_spec(entry, res)
        res = safe_after_dispatch(req, res)
        safe_write_response(req, res, context.response, is_head)
        return
      end

      req.wrap_body_io!

      res = begin
        if auth_err = evaluate_security(entry, req)
          auth_err
        else
          ParamValidator.parse_and_validate(entry, req, unknown_param_policy, strict: strict)
          if early = before_dispatch(req)
            Response.from(early)
          else
            matched.route.handler.call(req)
          end
        end
      rescue ex : Exception
        on_error(req, ex)
      end

      res = payload_too_large_response(req) if req.body_limit_exceeded?
      res = apply_response_spec(entry, res)
      res = safe_after_dispatch(req, res)
      safe_write_response(req, res, context.response, is_head)
    end

    private def resolve_response_spec(entry : RouteEntry?, status : Int32) : ResponseSpec?
      if entry && !entry.responses.empty?
        if found = entry.response_spec_for(status)
          return found
        end
      end
      if defaults = @routewig_default_responses
        return OpenApiParser.lookup_response_spec(defaults, status) unless defaults.empty?
      end
      nil
    end

    private def apply_response_spec(entry : RouteEntry?, res : Response) : Response
      if spec = resolve_response_spec(entry, res.status)
        res.apply_spec(spec)
      else
        res
      end
    end

    private def default_error_response(
      req : Request,
      status : Int32,
      fallback_body : String,
      extra_headers : Hash(String, String)? = nil,
    ) : Response
      spec = resolve_response_spec(req.route, status)
      if spec && (spec.default_body || !spec.default_headers.empty? || spec.content_type)
        res = Response.new(status, nil, spec.default_body || fallback_body)
        res = res.apply_spec(spec)
        if extra_headers
          extra_headers.each do |k, v|
            res.set_header(k, v) unless res.has_header?(k)
          end
        end
        res
      else
        headers = {"Content-Type" => "application/json; charset=utf-8"}
        if extra_headers
          extra_headers.each { |k, v| headers[k] = v }
        end
        Response.new(status, headers, fallback_body)
      end
    end

    private def evaluate_security(entry : RouteEntry, req : Request) : Response?
      return nil if entry.security.empty?

      schemes = security_schemes
      handlers = __routewig_security_handlers__
      allow_anonymous = entry.security.any?(&.empty?)
      credential_presented = false
      last_error : Exception? = nil
      www_auth : String? = nil

      entry.security.each do |group|
        next if group.empty?

        group_ok = true
        group.each do |scheme_name, scopes|
          scheme = schemes[scheme_name]?
          www_auth ||= scheme.try(&.www_authenticate_header)
          handler = handlers[scheme_name]?

          unless scheme && handler
            group_ok = false
            break
          end

          credential = scheme.extract_credential(req)
          unless credential
            group_ok = false
            break
          end

          credential_presented = true
          ok = begin
            handler.call(req, credential, scopes)
          rescue ex : Exception
            last_error = ex
            false
          end

          unless ok
            group_ok = false
            break
          end
        end

        return nil if group_ok
        req.__routewig_clear_auth__
      end

      return nil if allow_anonymous && !credential_presented
      raise last_error if last_error
      unauthorized_response(req, www_auth)
    end

    def __routewig_security_handlers__ : Hash(String, Proc(Request, String, Array(String), Bool))
      @routewig_security_handlers ||= {} of String => Proc(Request, String, Array(String), Bool)
    end

    private def safe_after_dispatch(req : Request, res : Response) : Response
      after_dispatch(req, res)
    rescue ex : Exception
      on_error(req, ex)
    end

    private def safe_write_response(
      req : Request,
      res : Response,
      http_response : HTTP::Server::Response,
      head_request : Bool,
    ) : Nil
      defaults = @routewig_default_headers
      defaults = nil if defaults && defaults.empty?
      res.write_to(http_response, defaults, head_request: head_request)
    rescue ex : Exception
      unless http_response.wrote_headers?
        http_response.headers.clear
        fallback = on_error(req, ex)
        defaults = @routewig_default_headers
        defaults = nil if defaults && defaults.empty?
        fallback.write_to(http_response, defaults, head_request: head_request)
      end
    end

    private def cl_exceeded?(headers : HTTP::Headers, limit : Int64) : Bool
      if raw = headers["Content-Length"]?
        if len = raw.strip.to_i64?
          return len > limit
        end
      end
      false
    end

    def __routewig_controllers__ : Array(MountedController)
      @routewig_controllers ||= [] of MountedController
    end

    def __routewig_entries__ : Array(RouteEntry)
      @routewig_entries ||= [] of RouteEntry
    end

    def __routewig_rebuild_table__ : Nil
      new_table = RouteTable.new
      unresolved = [] of String
      warnings = openapi_warnings

      __routewig_entries__.each do |entry|
        if (target = resolve_controller_for(entry)) && (handler = target.__routewig_handler_for__(entry.operation_id))
          if warn = new_table.add(entry, handler)
            warnings << warn
          end
        else
          unresolved << entry.operation_id
        end
      end

      @routewig_unresolved = unresolved
      @routewig_table = new_table
    end

    private def resolve_controller_for(entry : RouteEntry) : Controller?
      controllers = __routewig_controllers__
      op_id = entry.operation_id

      if target_name = entry.controller_name
        controllers.each do |mc|
          if mc.name == target_name && mc.controller.__routewig_has_operation?(op_id)
            return mc.controller
          end
        end
      end

      unless entry.tags.empty?
        controllers.each do |mc|
          if (tag = mc.tag) && entry.tags.includes?(tag) && mc.controller.__routewig_has_operation?(op_id)
            return mc.controller
          end
        end
      end

      controllers.each do |mc|
        return mc.controller if mc.controller.__routewig_has_operation?(op_id)
      end

      if self.is_a?(Controller) && self.__routewig_has_operation?(op_id)
        return self
      end

      nil
    end
  end
end
