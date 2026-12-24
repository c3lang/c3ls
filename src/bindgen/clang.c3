module lsp::bindgen;
import std;

const sz CLANG_DIAGNOSTICS_CAPACITY = 65536;
const String CLANG_ERROR_LIMIT = "-ferror-limit=50";

faultdef
CLANG_NOT_FOUND,
CLANG_FAILED,
HEADER_HAS_ERRORS;

<*
 The clang command line that runs `mode_args` on the header.
*>
fn String[] clang_command(BindgenOptions options, String[] mode_args)
{
	String clang_bin = options.clang_path.len > 0 ? options.clang_path : "clang";

	List{String} cmd;
	cmd.tinit();

	cmd.push(clang_bin);
	cmd.push("-Wno-everything");
	cmd.push(CLANG_ERROR_LIMIT);
	foreach (arg : mode_args) cmd.push(arg);

	if (options.target.len > 0)
	{
		cmd.push("-target");
		cmd.push(options.target);
	}

	if (options.vfs_overlay.len > 0)
	{
		cmd.push("-ivfsoverlay");
		cmd.push(options.vfs_overlay);
	}

	foreach (inc : options.include_dirs)
	{
		if (inc.len > 0)
		{
			cmd.push(string::tformat("-I%s", inc));
		}
	}

	foreach (dir : options.fallback_include_dirs)
	{
		cmd.push("-idirafter");
		cmd.push(dir);
	}

	foreach (def : options.defines)
	{
		if (def.len > 0)
		{
			cmd.push(string::tformat("-D%s", def));
		}
	}

	cmd.push(options.header_path);

	return cmd.array_view();
}

<*
 What clang prints to stdout for the header with `mode_args`. Errors in the header are left to `check_header`.
*>
fn String? run_clang(Allocator allocator, BindgenOptions options, String[] mode_args)
{
	Process proc = process::spawn(clang_command(options, mode_args), INHERIT_ENV, err: process::DISCARD) ?? CLANG_NOT_FOUND~!;
	defer (void)proc.destroy();
	File stdout = proc.stdout();
	DString output;
	output.init(allocator);
	io::copy_to(&stdout, &output)!;
	if (proc.join()! != 0 && output.len() == 0) return CLANG_FAILED~;
	return output.str_view();
}

<*
 Extracts the first missing header file path from clang's diagnostics.
 Matches: fatal error: '<header.h>' file not found
*>
fn String extract_missing_header(String diagnostics)
{
	const String PATTERN = "fatal error: '";
	const String SUFFIX = "' file not found";

	if (try idx = diagnostics.index_of(PATTERN))
	{
		String rest = diagnostics[idx + PATTERN.len..];
		if (try end_idx = rest.index_of(SUFFIX))
		{
			return rest[:end_idx].trim();
		}
	}

	return "";
}

<*
 Checks that clang accepts the header. For each missing include, adds the system or sibling directory that has it to
 `fallback_include_dirs` and checks again.
 @param [&inout] options
 @param [&inout] diagnostics : "What clang printed last."
 @return? CLANG_NOT_FOUND, HEADER_HAS_ERRORS
*>
fn void? check_header(Allocator allocator, BindgenOptions* options, String* diagnostics)
{
	const int MAX_ATTEMPTS = 64;

	*diagnostics = "";
	char[] buffer = alloc::new_array(allocator, char, CLANG_DIAGNOSTICS_CAPACITY);
	for (int attempt = 0; attempt < MAX_ATTEMPTS; attempt++)
	{
		int exit_code;
		*diagnostics = process::run_capture_stdout(buffer, clang_command(*options, { "-fsyntax-only" }), STDERR_TO_STDOUT | INHERIT_ENV, exit_code: &exit_code) ?? CLANG_NOT_FOUND~!;
		if (exit_code == 0) return;

		String missing = extract_missing_header(*diagnostics);
		if (should_use_msvc_sdk_for(*options, missing))
		{
			configure_windows_kit(options, find_msvc_sdk_windows_kit(options.target)!)!;
			continue;
		}
		if (missing.len == 0) return HEADER_HAS_ERRORS~;
		String directory = find_missing_header_directory(*options, missing) ?? HEADER_HAS_ERRORS~!;
		sz known_dirs = options.fallback_include_dirs.len;
		add_unique_fallback_include(options, directory.copy(allocator));
		if (options.fallback_include_dirs.len == known_dirs) return HEADER_HAS_ERRORS~;
	}
	return HEADER_HAS_ERRORS~;
}

<*
 A temp file path no other bindgen run uses: `prefix`, random hex, then `extension`. Runs that start
 in the same second must not share probe or wrapper files, which each run deletes when done.
*>
fn Path? unique_temp_path(String prefix, String extension)
{
	return path::temp_directory(tmem)!.tappend(string::tformat("%s_%s%s", prefix, hex::tencode(&&random::entropy()), extension));
}

<*
 C source that includes the header once, followed by each probe section.
*>
fn String build_probe(String header_path, String[] sections)
{
	DString out;
	out.tinit();
	out.appendf("#include \"%s\"\n", header_path);
	foreach (section : sections) out.append(section);
	return out.str_view();
}

<*
 Runs clang on a probe source that includes the header followed by `sections`. Invalid probes are expected, so
 the error limit is lifted.
*>
fn String? run_clang_probe(Allocator allocator, BindgenOptions options, String[] sections, String[] dump_args)
{
	Path probe = unique_temp_path("c3_bindgen_probe", ".c")!;
	String header = (String)options.header_path.to_absolute_path(tmem)!;
	file::save(probe, build_probe(header, sections))!;
	defer (void)file::delete(probe);

	options.header_path = (String)probe;
	List{String} args;
	args.tinit();
	foreach (arg : dump_args)
	{
		args.push("-Xclang");
		args.push(arg);
	}
	args.push_all({ "-fsyntax-only", "-fno-spell-checking", "-ferror-limit=0" });
	return run_clang(allocator, options, args.array_view());
}

<*
 The declarations of a probe section whose names contain `name`. Clang prints each as a JSON document of its own.
*>
fn ClangNode[]? probe_declarations(BindgenOptions options, String section, String name)
{
	String documents = run_clang_probe(tmem, options, { section }, { "-ast-dump=json", "-ast-dump-filter=".tconcat(name) })!;
	List{ClangNode} declarations;
	declarations.tinit();
	while (try end = documents.index_of("\n}\n"))
	{
		declarations.push(json::unmarshal(tmem, documents[:end + 2], ClangNode))!;
		documents = documents[end + 3..];
	}
	return declarations.array_view();
}
