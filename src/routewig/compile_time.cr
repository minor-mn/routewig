module Routewig
  macro define_params(file_path)
    {{ run("./macro_runner", "file", file_path, __DIR__) }}
  end

  macro define_params_yaml(yaml_content)
    {{ run("./macro_runner", "yaml", yaml_content, __DIR__) }}
  end
end
