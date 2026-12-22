module Routewig
  # Relative paths resolve against the compiler's working directory first,
  # then against the directory of the calling file.
  macro define_params(file_path, caller_dir = __DIR__)
    {{ run("./macro_runner", "file", file_path, caller_dir) }}
  end

  macro define_params_yaml(yaml_content)
    {{ run("./macro_runner", "yaml", yaml_content) }}
  end
end
