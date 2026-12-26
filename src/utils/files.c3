module lsp::utils;

import std::io;
import std::collections::list;

fn bool is_source_file(Path path) => path.has_extension("c3") || path.has_extension("c3i");

<*
 Whether c3c leaves the entry `name` out when it searches a directory for sources: dot-directories
 everywhere, dotfiles except on Windows.
*>
fn bool is_skipped_entry(String name, bool is_dir) => name.starts_with(".") && (is_dir || !env::WIN32);

<*
 The C3 files c3c finds in `base_path`, including its subdirectories when `recursive`.
*>
fn String[] find_source_files(Allocator allocator, Path base_path, bool recursive = true)
{
	String clean_str = base_path.trim_right("/\\");
	Path? clean_path = path::tnew(clean_str);
	if (catch clean_path) return {};

	List{String} paths;
	paths.init(allocator);
	collect_source_files(allocator, &paths, clean_path, recursive);
	return paths.array_view();
}

<*
 @param [&inout] paths
*>
fn void collect_source_files(Allocator allocator, List{String}* paths, Path dir, bool recursive) @local
{
	PathList? entries = path::ls(tmem, dir);
	if (catch entries) return;

	foreach (name : entries)
	{
		Path? entry = dir.tappend(name);
		if (catch entry) continue;
		bool is_dir = path::is_dir(entry);
		if (is_skipped_entry(name, is_dir)) continue;
		if (is_dir)
		{
			if (recursive) collect_source_files(allocator, paths, entry, recursive: true);
			continue;
		}
		if (is_source_file(entry)) paths.push(entry.copy(allocator));
	}
}
