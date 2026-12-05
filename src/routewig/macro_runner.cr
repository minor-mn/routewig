require "./security"
require "./parameters"
require "./openapi_parser"
require "./code_generator"

mode = ARGV[0]? || ""
input = ARGV[1]? || ""
caller_dir = ARGV[2]? || ""

begin
  code = case mode
         when "file"
           resolved = if File.exists?(input)
                        input
                      elsif !caller_dir.empty?
                        File.expand_path(input, caller_dir)
                      else
                        input
                      end
           Routewig::CodeGenerator.generate_from_file(resolved)
         when "yaml"
           Routewig::CodeGenerator.generate_from_yaml(input)
         else
           STDERR.puts "Unknown macro_runner mode: #{mode}"
           exit 1
         end

  puts code
rescue ex : Exception
  STDERR.puts ex.message
  exit 1
end
