module lsp::bindgen;
import std;

faultdef NO_HEADERS;

<*
 Standard root directories for header searches across platforms.
*>
const String[*] SYSTEM_SEARCH_ROOTS = {
	"/usr/include",
	"/usr/local/include",
	"/opt/homebrew/include",
	"/Library/Developer/CommandLineTools/SDKs"
};

fn void add_unique_include(BindgenOptions* options, String dir)
{
	options.include_dirs = with_unique(options.include_dirs, dir);
}

fn void add_unique_fallback_include(BindgenOptions* options, String dir)
{
	options.fallback_include_dirs = with_unique(options.fallback_include_dirs, dir);
}

fn void add_unique_define(BindgenOptions* options, String define)
{
	options.defines = with_unique(options.defines, define);
}

<*
 `list` with `value` appended, unless it is blank or already present.
*>
fn String[] with_unique(String[] list, String value) @local
{
	String clean = value.trim();
	if (clean.len == 0 || array::contains(list, clean)) return list;
	List{String} out;
	out.tinit();
	foreach (item : list) out.push(item.copy(tmem));
	out.push(clean.copy(tmem));
	return out.to_tarray();
}

<*
 How far below an include directory to look for a missing header. Packages keep theirs up to two directories down, as
 in `qt6/QtCore/qobject.h`; going deeper finds unrelated headers of the same name.
*>
const int HEADER_SEARCH_DEPTH @local = 2;

<*
 Searches for a missing header file across:
 1. The target header's containing directory.
 2. User-provided include directories (options.include_dirs).
 3. Standard system include roots.
 @return "Base include directory resolving the missing header, or NOT_FOUND."
*>
fn String? find_missing_header_directory(BindgenOptions options, String missing_header)
{
	List{String} search_roots;
	search_roots.tinit();

	String target_dir = options.header_path;
	if (file::is_file(target_dir)) target_dir = header_dirname(target_dir);
	target_dir = target_dir.trim_right("/\\");
	if (target_dir.len > 0) search_roots.push(target_dir);

	foreach (inc : options.include_dirs)
	{
		String clean_inc = inc.trim().trim_right("/\\");
		if (clean_inc.len > 0) search_roots.push(clean_inc);
	}

	foreach (dir : options.fallback_include_dirs) search_roots.push(dir);

	foreach (dir : SYSTEM_SEARCH_ROOTS) search_roots.push(dir);

	foreach (root : search_roots)
	{
		if (!file::is_dir(root)) continue;
		if (try found = find_directory_of(missing_header, root, HEADER_SEARCH_DEPTH)) return found;
	}
	return NOT_FOUND~;
}

<*
 The first directory holding `header`: `dir`, or one at most `max_depth` levels below it.
*>
fn String? find_directory_of(String header, String dir, int max_depth) @local
{
	if (file::is_file(string::tformat("%s/%s", dir, header))) return dir;
	if (max_depth == 0) return NOT_FOUND~;
	Path path = path::tnew(dir)!;
	foreach (entry : path::ls(tmem, path, no_dirs: false, mask: "", recursive: false, rebase: path)!)
	{
		if (!file::is_dir((String)entry)) continue;
		if (try found = find_directory_of(header, (String)entry, max_depth - 1)) return found;
	}
	return NOT_FOUND~;
}

<*
 Auto-discovers peer include directories under the target's parent directory.
 Windows Kits headers are configured by configure_windows_kit instead.
 @param [&inout] options
*>
fn void auto_discover_peer_includes(BindgenOptions* options)
{
	String base_dir = options.header_path;
	if (file::is_file(base_dir)) base_dir = header_dirname(base_dir);
	base_dir = base_dir.trim_right("/\\");

	String parent_dir = header_dirname(base_dir);
	switch (parent_dir)
	{
		case ".":
		case "/":
		case "/usr":
		case "/usr/include":
		case "/usr/local":
		case "/usr/local/include":
			return;
	}
	Path? parent = path::tnew(parent_dir);
	if (catch parent) return;
	PathList? peers = path::ls(tmem, parent, no_dirs: false, mask: "", recursive: false, rebase: parent);
	if (catch peers) return;
	foreach (peer : peers)
	{
		String dir = (String)peer;
		if (dir == base_dir || !file::is_dir(dir)) continue;
		PathList? headers = path::ls(tmem, peer, no_dirs: true, mask: "*.h", recursive: false);
		if (try headers && headers.len() > 0) add_unique_fallback_include(options, dir);
	}
}

<*
 Writes a header that includes every header in `dir` and returns its path. Fails with NO_HEADERS if there are none.
*>
fn String? write_directory_wrapper(String dir) @local
{
	Path root = path::tnew(dir)!;
	PathList headers = path::ls(tmem, root, no_dirs: true, mask: "*.h", recursive: true, rebase: root)!;
	if (!headers.len()) return NO_HEADERS~;
	DString content;
	content.tinit();
	content.append("#pragma once\n");
	foreach (header : headers) content.appendf("#include \"%s\"\n", (String)header);
	Path wrapper = unique_temp_path("c3_bindgen_wrap", ".h")!;
	file::save(wrapper, content.str_view())!;
	return (String)wrapper;
}

<*
 The bindings of a header that clang accepts.
 @param [&inout] tu
 @param [&inout] step : "The current step, for error messages."
*>
fn String? generate_bindings(CTranslationUnit* tu, BindgenOptions options, String* step) @local
{
	*step = "parse the header";
	String ast = run_clang(tmem, options, { "-Xclang", "-ast-dump=json", "-Xclang", "-skip-function-bodies", "-fsyntax-only" })!;
	ClangNode root = json::unmarshal(tmem, ast, ClangNode)!;
	tu.resolve_typeofs(options, root.inner)!;

	*step = "preprocess the header";
	String preprocessed = run_clang(tmem, options, { "-E", "-dD" })!;
	tu.read_target(preprocessed);

	ParseContext ctx;
	ctx.init(tmem, tu, options);
	defer ctx.free();
	ctx.parse(&root);

	*step = "read constants";
	ConstantSource[] sources = collect_constant_sources(tmem, tu, preprocessed);
	ClangNode[] variables;
	if (sources.len)
	{
		String probe = build_constant_probe(sources);
		variables = probe_declarations(options, probe, MACRO_PROBE_PREFIX)!;
		tu.resolve_typeofs(options, variables, probe)!;
	}
	ConstantReader constants;
	constants.tinit(tu, sources, variables);
	// Constants can need types that are not declared yet.
	do
	{
		constants.read_constants(tmem);
	}
	while (ctx.declare_referenced_types());
	constants.evaluate(options)!;

	*step = "read record layouts";
	tu.read_layouts(run_clang_probe(tmem, options, { build_layout_probe(tu) }, { "-fdump-record-layouts" })!);
	constants.add_constants(tmem);
	return emit_c3_bindings(tmem, tu, options);
}

<*
 Reports an error on stderr for CLI runs, or through the logger otherwise.
*>
macro void report_error(bool is_cli, String $format, ...) @local
{
	if (is_cli)
	{
		io::eprintfn("Error: " +++ $format, ...$vaarg);
	}
	else
	{
		log::error($format, ...$vaarg);
	}
}

<*
 Main coordinator for C binding generation.
 Runs clang with self-healing, parses AST JSON, translates types, and outputs C3 source code.
 @param options : "Bindgen configuration options."
 @return        "Exit code: 0 on success, 1 on failure."
*>
fn int run_bindgen(BindgenOptions options, bool is_cli = false) => @pool()
{
	json::max_depth = 512;

	if (options.header_path.len == 0)
	{
		report_error(is_cli, "No C header file or directory specified for --bindgen.");
		return 1;
	}

	if (!file::exists(options.header_path))
	{
		report_error(is_cli, "Specified header path '%s' does not exist.", options.header_path);
		return 1;
	}

	String directory;
	if (file::is_dir(options.header_path))
	{
		directory = options.header_path = options.header_path.to_absolute_path(tmem) ?? options.header_path;
	}

	if (try kit_root = find_windows_kit(options))
	{
		if (catch err = configure_windows_kit(&options, kit_root))
		{
			String hint = windows_sdk_hint(err);
			report_error(is_cli, "%s", hint.len ? hint : string::tformat("Failed to set up the Windows Kits headers (%s).", err));
			return 1;
		}
	}
	else
	{
		auto_discover_peer_includes(&options);
	}
	defer if (options.vfs_overlay.len > 0) (void)file::delete(options.vfs_overlay);

	String wrapper_path;
	defer if (wrapper_path.len) (void)file::delete(wrapper_path);
	if (directory.len)
	{
		String? wrapper = write_directory_wrapper(directory);
		if (catch err = wrapper)
		{
			String reason = err == NO_HEADERS ? "No .h header files found in directory" : "Failed to read directory";
			report_error(is_cli, "%s '%s' (%s).", reason, directory, err);
			return 1;
		}
		add_unique_include(&options, directory);
		options.header_path = wrapper_path = wrapper;
	}

	String diagnostics;
	if (catch err = check_header(tmem, &options, &diagnostics))
	{
		String hint = windows_sdk_hint(err);
		switch
		{
			case hint.len > 0:
				report_error(is_cli, "%s", hint);
			case err == HEADER_HAS_ERRORS:
				report_error(is_cli, "clang can't compile '%s':\n%s", options.header_path, diagnostics);
			default:
				report_error(is_cli, "Failed to run clang (%s). Ensure 'clang' is installed and in PATH.", err);
		}
		return 1;
	}

	CTranslationUnit tu;
	tu.init(mem);
	defer tu.free();
	String step;
	String? generated_code = generate_bindings(&tu, options, &step);
	if (catch err = generated_code)
	{
		report_error(is_cli, "Failed to %s (%s).", step, err);
		return 1;
	}

	if (options.output_path.len > 0)
	{
		if (catch err = file::save(options.output_path, generated_code))
		{
			report_error(is_cli, "Failed to write output file '%s' (%s).", options.output_path, err);
			return 1;
		}
		sz constdef_count;
		foreach (&e : tu.enums) if (e.is_constdef) constdef_count++;
		String summary = string::tformat("Generated C3 bindings: '%s' (%d functions, %d variables, %d structs, %d enums, %d constdefs, %d aliases).",
			options.output_path, tu.functions.len(), tu.variables.len(), tu.structs.len(),
			tu.enums.len() - constdef_count, constdef_count, tu.typedefs.len());
		if (is_cli)
		{
			io::printn(summary);
		}
		else
		{
			log::info("%s", summary);
		}
		return 0;
	}

	if (is_cli) io::print(generated_code);
	return 0;
}