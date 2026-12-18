defmodule C3nif.Compiler do
  @moduledoc """
  Compiler module for C3 NIFs.

  This module handles the compilation of C3 code and generation of Elixir bindings
  during the `@before_compile` phase.

  ## Code Generation

  The compiler automatically:
  1. Parses C3 source to find NIF functions with `@nif` annotations
  2. Detects `on_load`/`on_unload` callback functions
  3. Generates the NIF entry point code (func array + nif_init)
  4. Appends generated code to user's C3 source before compilation
  """

  alias C3nif.Generator
  alias C3nif.Parser
  alias Mix.Project

  @doc false
  defmacro __before_compile__(%{module: module, file: file}) do
    opts = Module.get_attribute(module, :c3nif_opts)
    otp_app = Keyword.fetch!(opts, :otp_app)
    c3_sources = Keyword.get(opts, :c3_sources, [])
    precompiled = Keyword.get(opts, :precompiled)

    # Get the accumulated C3 code
    c3_code =
      module
      |> Module.get_attribute(:c3_code_parts)
      |> Enum.reverse()
      |> IO.iodata_to_binary()

    # Store the code for later retrieval
    Module.put_attribute(module, :c3_code, c3_code)

    # Determine where to put generated files
    code_dir =
      case file do
        "nofile" -> File.cwd!()
        _ -> Path.dirname(file)
      end

    # Generate module-specific C3 file
    c3_file_path = Path.join(code_dir, ".#{module}.c3")
    nif_name = nif_name(module)
    priv_dir = Application.app_dir(otp_app, "priv")

    # Build paths
    nif_path = Path.join(priv_dir, nif_name)

    # Write manifest entry for mix task to pick up
    write_manifest_entry(module, otp_app, c3_code, c3_sources, file, precompiled)

    quote do
      require Logger

      @c3_file_path unquote(c3_file_path)
      @nif_path unquote(nif_path)
      @nif_name unquote(nif_name)
      @otp_app unquote(otp_app)
      @c3_sources unquote(c3_sources)

      def __load_nifs__ do
        nif_path =
          @otp_app
          |> Application.app_dir("priv")
          |> Path.join(@nif_name)
          |> String.to_charlist()

        case :erlang.load_nif(nif_path, 0) do
          :ok ->
            :ok

          {:error, {:load_failed, reason}} ->
            Logger.warning("Failed to load NIF #{@nif_name}: #{inspect(reason)}")
            :ok

          {:error, reason} ->
            Logger.error("Failed to load NIF #{@nif_name}: #{inspect(reason)}")
            {:error, reason}
        end
      end

      def __c3nif_opts__ do
        %{
          module: __MODULE__,
          otp_app: @otp_app,
          c3_sources: @c3_sources,
          nif_name: @nif_name
        }
      end
    end
  end

  @doc """
  Returns the path to the C3nif manifest file.
  """
  def manifest_path do
    Path.join([Project.build_path(), ".c3nif_manifest"])
  end

  defp write_manifest_entry(module, otp_app, c3_code, c3_sources, source_file, precompiled) do
    manifest_file = manifest_path()
    File.mkdir_p!(Path.dirname(manifest_file))

    entry = %{
      module: module,
      otp_app: otp_app,
      c3_code: c3_code,
      c3_sources: c3_sources,
      source_file: source_file,
      precompiled: precompiled,
      timestamp: System.os_time(:second)
    }

    # Read existing manifest or start fresh
    existing =
      if File.exists?(manifest_file) do
        manifest_file
        |> File.read!()
        |> :erlang.binary_to_term()
      else
        %{}
      end

    # Update with new entry
    updated = Map.put(existing, module, entry)

    # Write back
    File.write!(manifest_file, :erlang.term_to_binary(updated))
  end

  @doc """
  Compiles C3 source code into a NIF shared library.

  ## Options

  - `:module` - The Elixir module name
  - `:otp_app` - The OTP application
  - `:c3_code` - The C3 source code
  - `:c3_sources` - Optional list of additional C3 source paths/globs
  - `:output_dir` - Directory for the compiled library
  - `:skip_codegen` - If true, skip automatic entry point generation (default: false)
  """
  def compile(opts) do
    module = Keyword.fetch!(opts, :module)
    otp_app = Keyword.fetch!(opts, :otp_app)
    c3_code = Keyword.fetch!(opts, :c3_code)
    c3_sources = Keyword.get(opts, :c3_sources, [])
    output_dir = Keyword.get(opts, :output_dir, staging_dir(module))
    skip_codegen = Keyword.get(opts, :skip_codegen, false)
    target = Keyword.get(opts, :target)

    # Ensure output directory exists
    File.mkdir_p!(output_dir)

    # Generate entry point code if not skipped
    final_c3_code =
      if skip_codegen do
        c3_code
      else
        generate_entry_code(c3_code, module)
      end

    # Write C3 source file
    c3_file = Path.join(output_dir, "#{module}.c3")
    File.write!(c3_file, final_c3_code)

    # Generate project.json for c3c
    project_json = generate_project_json(module, otp_app, c3_sources, output_dir, target)
    project_file = Path.join(output_dir, "project.json")
    File.write!(project_file, JSON.encode!(project_json))

    # Link the c3nif library
    c3nif_src = c3nif_src_path()
    lib_dir = Path.join(output_dir, "lib")
    File.mkdir_p!(lib_dir)

    # Create symlink to c3nif.c3l library
    c3nif_lib_path = Path.join(lib_dir, "c3nif.c3l")

    unless File.exists?(c3nif_lib_path) do
      File.ln_s!(c3nif_src, c3nif_lib_path)
    end

    # Run c3c compiler
    c3c_args = if target, do: ["build", "--target", target], else: ["build"]

    case run_c3c(c3c_args, cd: output_dir) do
      {:ok, output} ->
        report_warnings(module, output)
        lib_name = "#{module}#{lib_extension_for_target(target)}"
        {:ok, Path.join([output_dir, "build", lib_name])}

      {:error, {exit_code, output}} ->
        {:error, {:compile_failed, exit_code, output}}
    end
  end

  @doc """
  Run the `c3c` executable with the given arguments.

  Options:
    * `:cd` — working directory

  Returns `{:ok, output}` or `{:error, {exit_code, output}}`.
  """
  def run_c3c(args, opts) do
    cd = Keyword.fetch!(opts, :cd)

    case System.cmd("c3c", args, cd: cd, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, exit_code} -> {:error, {exit_code, output}}
    end
  end

  defp report_warnings(module, output) do
    case warning_lines(output) do
      [] ->
        :ok

      lines ->
        Mix.shell().info(Enum.join(["c3c warnings for #{module}:" | lines], "\n"))
    end
  end

  @doc false
  # The `warning:` lines of c3c's output.
  @spec warning_lines(String.t()) :: [String.t()]
  def warning_lines(output) do
    output
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "warning:"))
  end

  defp lib_extension_for_target(nil), do: C3nif.nif_extension()
  defp lib_extension_for_target("linux-" <> _), do: ".so"
  defp lib_extension_for_target("macos-" <> _), do: ".dylib"
  defp lib_extension_for_target("windows-" <> _), do: ".dll"
  defp lib_extension_for_target("mingw-" <> _), do: ".dll"
  defp lib_extension_for_target(_), do: C3nif.nif_extension()

  @doc """
  Returns the staging directory for a module's build files.
  """
  def staging_dir(module) do
    tmp_dir()
    |> Path.join(".c3nif_compiler")
    |> Path.join(to_string(module))
  end

  defp tmp_dir do
    System.tmp_dir!()
  end

  defp generate_project_json(module, _otp_app, c3_sources, _output_dir, _target) do
    # Expand globs - c3c supports absolute paths in sources
    additional_sources = expand_source_globs(c3_sources)

    all_sources = ["#{module}.c3" | additional_sources]

    %{
      "langrev" => "1",
      "warnings" => ["no-unused"],
      "dependency-search-paths" => ["lib"],
      "dependencies" => ["c3nif"],
      "version" => "0.1.0",
      "sources" => all_sources,
      "output" => "build",
      "targets" => %{
        to_string(module) => %{
          "type" => "dynamic-lib",
          "reloc" => "pic"
        }
      },
      "cc" => "cc",
      "linker" => "cc",
      "link-libc" => true,
      "opt" => optimization_level()
    }
  end

  defp optimization_level do
    case Mix.env() do
      :prod -> "O3"
      _ -> "O0"
    end
  end

  defp nif_name(module) do
    "lib#{module}"
  end

  defp c3nif_src_path do
    # __DIR__ is lib/c3nif, go up two levels to package root
    Path.join([__DIR__, "..", "..", "c3nif.c3l"]) |> Path.expand()
  end

  defp expand_source_globs(c3_sources) do
    c3_sources
    |> Enum.flat_map(fn pattern ->
      # Expand relative to project root
      abs_pattern = Path.expand(pattern, File.cwd!())

      if String.contains?(pattern, "*") do
        # Glob pattern - expand it
        Path.wildcard(abs_pattern)
      else
        # Single file - just return it (as absolute path)
        [abs_pattern]
      end
    end)
    |> Enum.filter(&File.exists?/1)
    |> Enum.uniq()
  end

  defp generate_entry_code(c3_code, module) do
    {nifs, callbacks} = Parser.parse(c3_code)

    if Enum.empty?(nifs) do
      # No NIFs found - return original code unchanged
      # This allows manual entry point definition
      c3_code
    else
      # Module is an atom like Elixir.MyModule - convert to string form
      module_name = to_string(module)

      c3_code
      |> Generator.annotate_argv()
      |> Generator.generate_complete(module_name, nifs, callbacks)
    end
  end
end
