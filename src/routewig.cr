require "./routewig/security"
require "./routewig/parameters"
require "./routewig/request"
require "./routewig/response"
require "./routewig/openapi_parser"
require "./routewig/code_generator"
require "./routewig/compile_time"
require "./routewig/route_table"
require "./routewig/controller"
require "./routewig/router"

module Routewig
  VERSION = {{ `shards version #{__DIR__}`.chomp.stringify }}
end
