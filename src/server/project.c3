module lsp::core;
import std::io, std::collections, std::compression::zip, std::encoding::json, std::os::process, std::os::win32, libc, lsp, analyzer, uri;

struct LspFile
{
	Uri uri;
	String text;
	int version;
	bool is_library;
	bool is_open;
	<* Analyzed before declarations elsewhere changed; analyzed again when the server idles or a request needs it. *>
	bool is_stale;
}

fn void LspFile.free(&self, Allocator allocator)
{
	alloc::free(allocator, self.text.ptr);
	self.uri.free();
}

<*
 Replaces `text` with a copy of `new_text` allocated with `allocator`; an empty `new_text` clears it.
*>
fn void LspFile.set_text(&self, Allocator allocator, String new_text)
{
	String old = self.text;
	self.text = new_text ? new_text.copy(allocator) : {};
	alloc::free(allocator, old.ptr);
}

<*
 The editor's document for the file, as a didOpen sends it, allocated on the temp allocator.
*>
fn TextDocumentItem LspFile.document(&self)
{
	return { .uri = self.uri.to_raw_string(tmem), .language_id = "c3", .version = self.version, .text = self.text.copy(tmem) };
}

struct FileInput
{
	String path;
	String source_text;
	String uri;
	bool is_library;
}

struct SourceGroup
{
	String name;
	String[] patterns;
	bool is_loaded;
}

struct LspProject
{
	HashMap{String, LspFile*} files;
	List{FileInput} process_queue;
	LspWorkspace workspace;
	ProjectConfig config;
	Allocator allocator;
	List{SourceGroup} source_groups;
	bool is_initialized;
	<* Parses stdlib files once for every project; null to parse them in this project. *>
	AnalyzerContext* shared_files;
}

fn void LspProject.init(&self, Allocator allocator, AnalyzerContext* shared_files = null)
{
	self.allocator = allocator;
	self.shared_files = shared_files;
	self.files.init(allocator);
	self.process_queue.init(allocator);
	self.workspace.init(allocator);
	self.source_groups.init(allocator);
	self.is_initialized = false;
}

fn void LspProject.free(&self)
{
	self.workspace.free();
	self.files.@each(; uri, file)
	{
		file.free(self.allocator);
		alloc::free(self.allocator, file);
	};
	self.files.free();
	self.process_queue.free();
	self.config.free(self.allocator);
	self.source_groups.free();
	*self = {};
}

<*
 Drops every file and its analysis, keeping the config.
*>
fn void LspProject.reset(&self)
{
	ProjectConfig config = self.config;
	self.config = {};
	Allocator allocator = self.allocator;
	AnalyzerContext* shared_files = self.shared_files;
	self.free();
	self.init(allocator, shared_files);
	self.config = config;
}

<*
 Opens the file at `path` in the project, as `open_file` does for its uri.
 @param [&inout] self
*>
fn void open_path(LspProject* self, String path, bool from_disk = true)
{
	open_file(self, { .uri = uri::from_file_path(tmem, path).to_raw_string(tmem) }, from_disk: from_disk);
}

<*
 Start tracking a document.
 @param from_disk : "true for a workspace scan, which carries no text and is read off disk; false for a didOpen, which carries the editor's buffer"
 @param is_open : "true for a didOpen: the editor holds the document until didClose"
 @param [&inout] self
*>
fn void open_file(LspProject* self, TextDocumentItem document, bool from_disk = false, bool is_open = false)
{
	String raw_uri = document.uri;

	log::debug("Registering document stream via raw tracking token: %s", raw_uri);

	Uri? file_uri = uri::parse(self.allocator, raw_uri);
	if (catch file_uri)
	{
		log::debug("Not a file URI, or a malformed one: %s", raw_uri);
		return;
	}

	String lookup_key = file_uri.path;
	log::debug("Opening file: %s", lookup_key);

	if (!from_disk) ensure_matching_sources_loaded(self, lookup_key);

	if (try LspFile* tracked = self.files.get(lookup_key))
	{
		defer file_uri.free();

		// The workspace scan tracks a project's sources before the editor opens them: a second scan
		// keeps the buffer, but a didOpen replaces the disk's text with the editor's.
		if (from_disk)
		{
			log::debug("File %s is already tracking in workspace", lookup_key);
			return;
		}

		tracked.set_text(self.allocator, document.text);
		tracked.version = document.version;
		if (is_open) tracked.is_open = true;
		tracked.is_library = false;

		// lookup_key points into the Uri freed above; the tracked file owns
		// an identical path that outlives the queue.
		self.process_queue.push({ .path = tracked.uri.path, .source_text = tracked.text });
		return;
	}

	LspFile* lsp_file = alloc::new(self.allocator, LspFile);
	*lsp_file = {
		.uri = file_uri,
		.version = document.version,
		.is_library = from_disk,
		.is_open = is_open,
	};
	lsp_file.set_text(self.allocator, document.text);

	self.files[lookup_key] = lsp_file;
	self.process_queue.push({ .source_text = lsp_file.text, .uri = lookup_key, .path = lookup_key, .is_library = from_disk });
}

<*
 Takes the editor's text for `path`, a file another project owns that this one loaded too, or the
 disk's when `text` is empty. The file is only re-registered: its owner analyzes it and publishes
 its diagnostics.
*>
fn void LspProject.mirror_file(&self, String path, String text, int version, bool is_open)
{
	LspFile*? file = self.files.get(path);
	if (catch file) return;
	file.set_text(self.allocator, text);
	file.version = version;
	file.is_open = is_open;
	self.process_queue.push({ .path = file.uri.path, .source_text = file.text, .is_library = true });
}

<*
 @param [&inout] self
*>
fn void change_file(LspProject* self, DidChangeParams params)
{
	String raw_uri = params.document.uri;
	log::debug("Registering document stream via raw tracking token: %s", raw_uri);

	Uri? file_uri = uri::parse(tmem, raw_uri);
	if (catch file_uri)
	{
		log::debug("Not a file URI, or a malformed one: %s", raw_uri);
		return;
	}

	String lookup_key = file_uri.path;

	LspFile*? file = self.files.get(lookup_key);
	if (catch file)
	{
		log::warn("File %s is not already tracking in workspace", lookup_key);
		return;
	}

	// Other projects' builds also report on the files they use, as on a stdlib file.
	self.workspace.clear_c3c_diagnostics_for_path(file.uri.path);
	server::project_manager.@each_project(; LspProject* p)
	{
		p.workspace.clear_c3c_diagnostics_for_path(file.uri.path);
	};

	if (params.document.version <= file.version) return;
	file.version = params.document.version;
	log::debug("Reindexing: version = %d", file.version);

	String text = file.text;
	foreach (change : params.content_changes)
	{
		if (!change.range)
		{
			text = change.text;
			continue;
		}
		sz start = utils::compute_byte_offset(text, change.range.start.line, change.range.start.character);
		sz end = max(start, utils::compute_byte_offset(text, change.range.end.line, change.range.end.character));
		// Appended, not formatted with `%s`: the formatter copies a string one character at a time.
		DString edited;
		edited.tinit(text.len - (end - start) + change.text.len);
		edited.append(text[:start]);
		edited.append(change.text);
		edited.append(text[end..]);
		text = edited.str_view();
	}
	file.set_text(self.allocator, text);
	self.process_queue.push({ .source_text = file.text, .uri = file.uri.path, .path = file.uri.path, .is_library = file.is_library });
}

<*
 Key of `document` in `files`: the path of a uri, or `document` itself when it is already a path.
*>
fn String? file_key(DocumentUri document) @local
{
	String raw = document;
	if (!raw.contains("://")) return raw;
	return uri::parse(tmem, raw).path;
}

<*
 @param [&inout] self
*>
fn void close_document(LspProject* self, DocumentUri document)
{
	String? lookup_key = file_key(document);
	if (catch lookup_key) return;

	LspFile*? file = self.files.get(lookup_key);
	if (catch file) return;

	if (file::exists(lookup_key) && !lookup_key.starts_with("/virtual/"))
	{
		file.set_text(self.allocator, "");
		file.is_library = true;
		file.is_open = false;
		self.process_queue.push({ .uri = file.uri.path, .path = file.uri.path, .is_library = true });
		return;
	}

	close_file(self, document);
}

<*
 Whether `path` is the directory `dir` or inside it.
*>
fn bool is_in_dir(String path, String dir)
{
	if (!path.starts_with(dir)) return false;
	if (path.len == dir.len || dir.ends_with("/") || dir.ends_with("\\")) return true;
	return path[dir.len] == '/' || path[dir.len] == '\\';
}

<*
 @param [&inout] self
*>
fn void close_file(LspProject* self, DocumentUri document)
{
	String? lookup_key = file_key(document);
	if (catch lookup_key) return;

	log::debug("Deregistering file: %s", lookup_key);

	if (!self.files.has_key(lookup_key))
	{
		// Check if a directory path was passed (e.g. `rm -rf lib`)
		List{String} to_evict;
		to_evict.tinit();

		self.files.@each(; file_path, file)
		{
			if (is_in_dir(file_path, lookup_key)) to_evict.push(file_path);
		};

		foreach (path : to_evict) evict(self, path);
		return;
	}

	evict(self, lookup_key);
}

<*
 The modules the file at `path` declares and what it registers in them, in the order it declares them.
*>
fn String[] LspProject.declarations(&self, String path)
{
	FileState*? state = self.workspace.ctx.file_states.get_ref(path);
	if (catch state) return {};
	List{String} out;
	out.tinit(state.modules.len() + state.registrations.len());
	foreach (mod : state.modules) out.push(mod.name.tcopy());
	foreach (registration : state.registrations) out.push(string::tformat("%p %s", registration.map, registration.key));
	return out.array_view();
}

<*
 Stops tracking the file at `path`: drops its c3c diagnostics and parsed source, and frees it.
 @param [&inout] self
*>
fn void evict(LspProject* self, String path)
{
	LspFile*? file = self.files.get(path);
	if (catch file) return;
	self.workspace.clear_c3c_diagnostics_for_path(file.uri.path);
	self.workspace.clear_diagnostics_for_path(path);
	// Clears the file's errors in the editor.
	server::publish_diagnostics_for_path(file.uri.path, &self.workspace);
	bool declares = self.declarations(path).len > 0;
	if (try sf = self.workspace.get_source_file_by_path(path)) source_file::free(self.workspace.ctx, sf);
	file.free(self.allocator);
	alloc::free(self.allocator, file);
	(void)self.files.remove(path);
	// The open files resolving names against its declarations are analyzed again.
	if (declares) self.mark_user_files_stale();
}

<*
 @param [&inout] self
*>
fn void save_file(LspProject* self, DocumentUri document) => @pool()
{
	String? lookup_key = file_key(document);
	if (catch lookup_key) return;

	LspFile*? file = self.files.get(lookup_key);
	if (catch file) return;
	if (file.is_library) return;

	if (self.process_queue.len()) update(self);

	if (lookup_key.starts_with("/virtual/")) return;

	if (try diags = self.workspace.diagnostics.get_ref(lookup_key) && @ok(self.workspace.get_source_file_by_path(lookup_key)))
	{
		foreach (diag : *diags)
		{
			if (diag.severity == ERROR) return;
		}
	}

	List{LspProject*} runs;
	runs.tinit();
	runs.push(self);
	// Each project's build also checks the stdlib's generic modules, which c3c checks only where used.
	if (server::is_stdlib_file(lookup_key))
	{
		server::project_manager.@each_project(; LspProject* p)
		{
			if (p != self && p.config.root_path) runs.push(p);
		};
	}

	// Files with c3c diagnostics before or after the runs; published once each.
	List{String} paths;
	paths.tinit();
	HashSet{String} seen;
	seen.tinit();
	if (seen.add(lookup_key)) paths.push(lookup_key);
	foreach (project : runs)
	{
		project.workspace.c3c_diagnostics.@each(; path, list)
		{
			String copy = path.copy(tmem);
			if (seen.add(copy)) paths.push(copy);
		};
		run_c3c_diagnostics(project, lookup_key);
		project.workspace.c3c_diagnostics.@each(; path, list)
		{
			String copy = path.copy(tmem);
			if (seen.add(copy)) paths.push(copy);
		};
	}
	foreach (path : paths) server::publish_diagnostics_for_path(path, &self.workspace);
}

<*
 Drops this project's own copy of the library file `key` so it can borrow a shared one, unless one of
 its source groups includes the file. Returns whether it dropped it.
*>
fn bool LspProject.drop_copy(&self, String key)
{
	LspFile*? file = self.files.get(key);
	if (catch file) return false;
	foreach (&group : self.source_groups)
	{
		if (self.file_matches_patterns(key, group.patterns)) return false;
	}
	file.set_text(self.allocator, "");
	file.is_library = true;
	file.is_open = false;
	foreach_r (idx, input : self.process_queue)
	{
		if (input.path == key) self.process_queue.remove_at(idx);
	}
	if (try sf = self.workspace.ctx.files.get(key)) source_file::free(self.workspace.ctx, sf);
	self.workspace.clear_diagnostics_for_path(key);
	return true;
}

<*
 Marks every open user file to be analyzed again later, as after a declaration change that can affect them all.
*>
fn void LspProject.mark_user_files_stale(&self)
{
	self.files.@each(; path, file)
	{
		if (file && !file.is_library) file.is_stale = true;
	};
}

<*
 Analyzes the file of `document` again if it is stale.
 @param [&inout] self
*>
fn void analyze_stale(LspProject* self, DocumentUri document)
{
	String? key = file_key(document);
	if (catch key) return;
	LspFile*? file = self.files.get(key);
	if (catch file) return;
	if (!file.is_stale) return;
	self.process_queue.push({ .source_text = file.text, .uri = file.uri.path, .path = file.uri.path });
	update(self);
}

<*
 Analyzes one stale file again. Returns whether there was one.
 @param [&inout] self
*>
fn bool analyze_next_stale(LspProject* self)
{
	LspFile* stale;
	self.files.@each(; path, file)
	{
		if (!stale && file && file.is_stale) stale = file;
	};
	if (!stale) return false;
	analyze_stale(self, stale.uri.path);
	return true;
}

<*
 @param [&inout] self
*>
fn void analyze_all_stale(LspProject* self)
{
	self.files.@each(; path, file)
	{
		if (file && file.is_stale) self.process_queue.push({ .source_text = file.text, .uri = file.uri.path, .path = file.uri.path });
	};
	update(self);
}

<*
 Queues every open user file to be analyzed again, as after a change that can affect them all.
*>
fn void LspProject.requeue_user_files(&self)
{
	self.files.@each(; path, file)
	{
		if (file && !file.is_library) self.process_queue.push({ .source_text = file.text, .uri = file.uri.path, .path = file.uri.path });
	};
}

fn bool LspProject.target_builds(&self, TargetConfig* target, String file_path)
{
	return self.file_matches_patterns(file_path, target.sources) || self.file_matches_patterns(file_path, target.test_sources);
}

fn bool LspProject.is_test_source_file(&self, String file_path)
{
	if (self.file_matches_patterns(file_path, self.config.test_sources)) return true;

	self.config.targets.@each(; target_name, target_conf)
	{
		if (self.file_matches_patterns(file_path, target_conf.test_sources)) return true;
	};

	return file_path.contains("/test/") || file_path.contains("\\test\\");
}

<*
 Whether the project's c3c build compiles `file_path`: one of its sources or test sources (only
 the LSP_TARGET target's when there is one), a library on its dependency search paths, or the stdlib.
*>
fn bool LspProject.builds_file(&self, String file_path)
{
	if (server::is_stdlib_file(file_path) || self.file_matches_patterns(file_path, self.all_dependency_search_paths())) return true;
	String lsp_target = self.lsp_target();
	if (lsp_target)
	{
		TargetConfig* target = self.config.targets.get_ref(lsp_target)!!;
		return self.target_builds(target, file_path);
	}
	if (self.file_matches_patterns(file_path, self.config.sources)) return true;
	if (self.file_matches_patterns(file_path, self.config.test_sources)) return true;
	self.config.targets.@each(; target_name, target_conf)
	{
		if (self.target_builds(&target_conf, file_path)) return true;
	};
	return false;
}

<*
 The target with the LSP_TARGET feature, which c3ls passes to `c3c build` for diagnostics, or ""
 when none has it.
*>
fn String LspProject.lsp_target(&self)
{
	self.config.targets.@each(; target_name, target_conf)
	{
		if (array::contains(target_conf.features, "LSP_TARGET")) return target_name;
	};
	return "";
}

fn String LspProject.get_c3c_target(&self, String file_path)
{
	String lsp_target = self.lsp_target();
	if (lsp_target) return lsp_target;

	String match;
	sz count;
	self.config.targets.@each(; target_name, target_conf)
	{
		if (self.target_builds(&target_conf, file_path))
		{
			match = target_name;
			count++;
		}
	};
	// Several targets build the file: c3c picks its default target.
	return count == 1 ? match : "";
}

<*
 Output of `cmd`, stderr included, read while it runs so a full pipe cannot block it.
*>
fn String? capture_output(String[] cmd, bool close_stdin) @local
{
	Process proc = process::spawn(cmd, options: STDERR_TO_STDOUT | INHERIT_ENV)!;
	defer (void)proc.destroy();
	if (close_stdin) proc.close_stdin();

	DString output;
	output.tinit();
	char[4096] chunk;
	while (try read_count = proc.read_stdout(&chunk, chunk.len))
	{
		if (read_count <= 0) break;
		output.append(chunk[:read_count]);
	}
	(void)proc.join();
	return output.str_view();
}

ulong lsp2_checked_compiler @local;
bool lsp2_supported @local;

<*
 Whether `compiler` gives each error's span length with `--lsp2`, checked once per compiler.
*>
fn bool has_lsp2(String compiler) @local => @pool()
{
	ulong id = compiler.hash();
	if (id != lsp2_checked_compiler)
	{
		lsp2_supported = capture_output({ compiler, "--help" }, false).contains("--lsp2") ?? false;
		lsp2_checked_compiler = id;
	}
	return lsp2_supported;
}

<*
 Closes the child's stdin, so it reads end of input, as `join` does before waiting.
*>
fn void Process.close_stdin(&self)
{
	if (self.stdin_file)
	{
		libc::fclose(self.stdin_file);
		self.stdin_file = null;
	}
	$if env::WIN32:
		if (self.hStdInput)
		{
			win32::closeHandle(self.hStdInput);
			self.hStdInput = null;
		}
	$endif
}

<*
 Whether c3c can check the free file at `path` alone: it imports only stdlib modules and uses
 nothing a build supplies, as `$include`, `$exec`, `$embed` or features.
*>
fn bool LspProject.checks_alone(&self, String path)
{
	SourceFile*? sf = self.workspace.get_source_file_by_path(path);
	if (catch sf) return false;
	foreach (token : sf.lexer.tokens)
	{
		switch (token.kind)
		{
			case CT_INCLUDE:
			case CT_EXEC:
			case CT_EMBED:
			case CT_FEATURE:
			case CT_FEATDEF:
				return false;
			case AT_IDENT:
				if ((AttributeKind::lookup_field(str, token.value()) ?? AttributeKind.NONE) == FEAT) return false;
			default:
				break;
		}
	}
	AnalyzerContext* ctx = self.workspace.ctx;
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind != IMPORT_DECL) continue;
		foreach (path_node : stmt.as(ImportDecl).paths)
		{
			if (!path_node || path_node.kind != PATH_EXPR) continue;
			String name = path_node.as(PathExpr).path.text.strip_suffix("::");
			bool found;
			ctx.modules.@each(; mod_name, mod)
			{
				if (sema::import_covers(name, mod_name))
				{
					found = true;
					// A file without a `module` line declares only nodes, in the module named after it.
					foreach (decl : mod.module_decls)
					{
						if (!is_stdlib_node(ctx, decl)) return false;
					}
					foreach (node : mod.nodes)
					{
						if (!is_stdlib_node(ctx, node)) return false;
					}
				}
			};
			if (!found) return false;
		}
	}
	return true;
}

fn bool is_stdlib_node(AnalyzerContext* ctx, Node* node) @local
{
	SourceFile*? owner = source_file::file_of(ctx, node);
	if (catch owner) return false;
	return server::is_stdlib_file(owner.path);
}

<*
 Runs c3c on what `user_file_path` belongs to and keeps its diagnostics: the project's build,
 the whole stdlib for a stdlib file, or the file alone outside a project.
 @param [&inout] self
*>
fn void run_c3c_diagnostics(LspProject* self, String user_file_path) => @pool()
{
	if (!user_file_path) return;

	List{String} cmd;
	cmd.tinit();

	String comp = server::compiler_path ?: "c3c";
	cmd.push(comp);

	// Without a project, c3c checks the whole stdlib even for empty source, read here from the closed stdin.
	bool stdlib_only = !self.config.root_path && server::is_stdlib_file(user_file_path);
	switch
	{
		case stdlib_only:
			cmd.push_all({ "compile", "-C", "-" });
		case !self.config.root_path:
			if (!self.checks_alone(user_file_path)) return;
			cmd.push_all({ "compile", "-C", user_file_path });
		default:
			cmd.push_all({ "--path", self.config.root_path });

			cmd.push(self.is_test_source_file(user_file_path) ? "test" : "build");
			String target = self.get_c3c_target(user_file_path);
			if (target) cmd.push(target);
	}

	cmd.push(has_lsp2(comp) ? "--lsp2" : "--lsp");
	cmd.push("--warn-builtin=no");
	if (self.config.root_path)
	{
		String trust = cache::trust_level(self.config.root_path);
		if (trust) cmd.push(string::tformat("--trust=%s", trust));
	}

	// A c3c that does not start leaves no diagnostics, clearing the previous ones.
	self.workspace.parse_c3c_lsp_output(capture_output(cmd.array_view(), stdlib_only) ?? "", self.config.root_path);
}

<*
 @param [&inout] self
*>
fn void update(LspProject* self)
{
	List{String} dead_libs;
	dead_libs.tinit();

	self.files.@each(; path, file)
	{
		if (file && file.is_library && !file.uri.path.starts_with("/virtual/") && !file::exists(file.uri.path)) dead_libs.push(path);
	};
	if (dead_libs.len())
	{
		foreach (dead_p : dead_libs) close_file(self, dead_p);
		self.requeue_user_files();
	}

	if (self.process_queue.is_empty()) return;

	// A file queued several times, as by edits waiting to be analyzed, is processed once with its latest entry.
	sz queue_len = self.process_queue.len();
	List{FileInput} latest;
	latest.tinit(queue_len);
	HashSet{String} queued;
	queued.tinit(queue_len);
	foreach_r (input : self.process_queue)
	{
		if (queued.add(input.path ?: input.uri)) latest.push(input);
	}
	latest.reverse();
	defer self.process_queue.clear();

	// Pass 1: Parse and register all AST nodes across queued files into global workspace registry.
	// Imports and names resolve against the declarations of every file, so when a file's declarations
	// change the other open files become stale.
	bool declarations_changed;
	foreach (input : latest)
	{
		String target_path = input.path ?: input.uri;
		String[] old_declarations = self.declarations(target_path);
		String text = input.source_text;
		if (!text && input.path) text = (String)file::load(tmem, input.path) ?? "";
		if (text)
		{
			self.workspace.parse_and_register_file(target_path, text);
			// `@feat` sees the project's features, those of the target built for this file, and TESTING in test files.
			if (try sf = self.workspace.get_source_file_by_path(target_path))
			{
				List{String} features;
				features.tinit();
				features.push_all(self.config.features);
				String target = self.get_c3c_target(target_path);
				if (target) features.push_all(self.config.targets[target]!!.features);
				if (self.is_test_source_file(target_path)) features.push("TESTING");
				context::set_features(self.workspace.ctx, sf, features.array_view());
			}
		}
		if (declarations_changed || old_declarations == self.declarations(target_path)) continue;
		declarations_changed = true;
		self.mark_user_files_stale();
	}
	FileInput[] files = latest.array_view();

	// Pass 2: Execute semantic analysis only on user files
	foreach (input : files)
	{
		if (input.is_library) continue;
		String target_path = input.path ?: input.uri;
		self.workspace.analyze_file(target_path);
		if (try file = self.files.get(target_path)) file.is_stale = false;
	}

	// `latest` holds each file once.
	foreach (input : files)
	{
		if (!input.is_library) server::publish_diagnostics_for_path(input.path ?: input.uri, &self.workspace);
	}
}

<*
 @param [&inout] self
*>
fn void initial_process(LspProject* self)
{
	if (self.is_initialized) return;
	process_stdlib(self);
	process_config(self);
	process_libs(self);
	update(self);
	self.is_initialized = true;
}

<*
 @param [&inout] self
*>
fn void process_stdlib(LspProject* self)
{
	if (!server::std_path) return;
	Path? base_path = path::tnew(server::std_path);
	if (catch err = base_path)
	{
		log::error("Invalid stdlib path %s", err);
		return;
	}
	String[] paths = utils::find_source_files(tmem, base_path);
	foreach (matched : paths)
	{
		if (!self.shared_files)
		{
			open_path(self, matched);
			continue;
		}
		Uri file_uri = uri::from_file_path(self.allocator, matched);
		String key = file_uri.path;
		if (self.files.has_key(key))
		{
			file_uri.free();
			continue;
		}
		if (!self.shared_files.files.has_key(key))
		{
			String? text = (String)file::load_temp(matched);
			if (catch text)
			{
				file_uri.free();
				continue;
			}
			context::parse_and_register(self.shared_files, text, key);
		}
		LspFile* lsp_file = alloc::new(self.allocator, LspFile);
		*lsp_file = { .uri = file_uri, .is_library = true };
		self.files[key] = lsp_file;
		context::register_borrowed(self.workspace.ctx, self.shared_files.files.get(key)!!);
	}
}

<*
 Adds a group unless one has the same patterns, as targets inheriting the project's sources do.
*>
fn void LspProject.add_source_group(&self, String name, String[] patterns)
{
	if (!patterns) return;
	foreach (&group : self.source_groups)
	{
		if (group.patterns == patterns) return;
	}
	self.source_groups.push({ .name = name, .patterns = patterns });
}

fn void LspProject.setup_source_groups(&self)
{
	self.source_groups.clear();

	self.add_source_group("sources", self.config.sources);
	self.add_source_group("test-sources", self.config.test_sources);
	self.config.targets.@each(; target_name, target_conf)
	{
		self.add_source_group(target_name, target_conf.sources);
		self.add_source_group(target_name, target_conf.test_sources);
	};
}

struct SourcePattern @local
{
	String path;
	bool recursive;
}

<*
 The file or directory an entry of `sources` names. Only `*` leaves out subdirectories.
*>
fn SourcePattern parse_source_pattern(String entry) @local
{
	if (entry == "**" || entry.ends_with("/**")) return { .path = entry.strip_suffix("**"), .recursive = true };
	if (entry == "*" || entry.ends_with("/*")) return { .path = entry.strip_suffix("*"), .recursive = false };
	return { .path = entry, .recursive = true };
}

<*
 Whether c3c finds the file at `relative_path` when it searches a directory for sources.
*>
fn bool is_found_in_dir(String relative_path, bool recursive) @local
{
	while (try separator = relative_path.index_of_char(path::PREFERRED_SEPARATOR))
	{
		if (!recursive || utils::is_skipped_entry(relative_path[:separator], is_dir: true)) return false;
		relative_path = relative_path[separator + 1..];
	}
	return !utils::is_skipped_entry(relative_path, is_dir: false);
}

fn bool LspProject.file_matches_patterns(&self, String file_path, String[] patterns)
{
	if (!self.config.root_path || !file_path) return false;

	Path? norm_file = path::tnew(file_path);
	if (catch norm_file) return false;

	Path? base_path = path::tnew(self.config.root_path);
	if (catch base_path) return false;

	foreach (source_entry : patterns)
	{
		SourcePattern pattern = parse_source_pattern(source_entry);
		Path? entry_path = base_path.tappend(pattern.path);
		if (catch entry_path) continue;

		$if env::WIN32:
			String f_str = norm_file.to_lower_tcopy();
			String e_str = entry_path.to_lower_tcopy();
		$else
			String f_str = norm_file;
			String e_str = entry_path;
		$endif

		String prefix = string::tformat("%s%c", e_str, (char)path::PREFERRED_SEPARATOR);
		if (f_str == e_str) return true;
		if (f_str.starts_with(prefix) && is_found_in_dir(f_str[prefix.len..], pattern.recursive)) return true;
	}
	return false;
}

<*
 @param [&inout] self
 @param [&inout] group
*>
fn void load_source_group(LspProject* self, SourceGroup* group, bool from_disk = true)
{
	if (group.is_loaded) return;
	group.is_loaded = true;

	if (!self.config.root_path) return;
	Path? base_path = path::tnew(self.config.root_path);
	if (catch err = base_path)
	{
		log::error("Config base path is not valid: %s", err);
		return;
	}

	foreach (source_entry : group.patterns)
	{
		SourcePattern pattern = parse_source_pattern(source_entry);
		Path? entry_path = base_path.tappend(pattern.path);
		if (catch err = entry_path)
		{
			log::error("'%s' is not a valid directory layout: %s", source_entry, err);
			continue;
		}

		if (path::is_file(entry_path))
		{
			if (!utils::is_source_file(entry_path)) continue;
			log::debug("Found source file in group '%s': %s", group.name, entry_path);
			open_path(self, entry_path, from_disk);
			continue;
		}

		foreach (matched : utils::find_source_files(tmem, entry_path, pattern.recursive))
		{
			log::debug("Found source file in group '%s': %s", group.name, matched);
			open_path(self, matched, from_disk);
		}
	}
}

<*
 @param [&inout] self
*>
fn void ensure_matching_sources_loaded(LspProject* self, String file_path)
{
	if (!self.config.root_path) return;
	if (self.source_groups.is_empty()) self.setup_source_groups();

	foreach (&group : self.source_groups)
	{
		if (group.is_loaded) continue;

		if (self.file_matches_patterns(file_path, group.patterns)) load_source_group(self, group, from_disk: true);
	}
}

<*
 @param [&inout] self
*>
fn void process_config(LspProject* self)
{
	if (self.source_groups.is_empty()) self.setup_source_groups();

	foreach (&group : self.source_groups)
	{
		if (group.name == "sources")
		{
			load_source_group(self, group, from_disk: false);
			break;
		}
	}
}

<*
 Dependencies of the project and of every target, since any target may be the one being built.
*>
fn String[] LspProject.all_dependencies(&self)
{
	List{String} out;
	out.tinit();
	push_unique_all(&out, self.config.dependencies);
	self.config.targets.@each(; target_name, target_conf)
	{
		push_unique_all(&out, target_conf.dependencies);
	};
	return out.array_view();
}

<*
 Library search paths of the project and of every target.
*>
fn String[] LspProject.all_dependency_search_paths(&self)
{
	List{String} out;
	out.tinit();
	push_unique_all(&out, self.config.dependency_search_paths ?: (String[]){ "lib" });
	self.config.targets.@each(; target_name, target_conf)
	{
		push_unique_all(&out, target_conf.dependency_search_paths);
	};
	return out.array_view();
}

fn void push_unique_all(List{String}* list, String[] values) @local
{
	foreach (value : values)
	{
		if (!list.contains(value)) list.push(value);
	}
}

<*
 @param [&inout] self
*>
fn void process_libs(LspProject* self)
{
	if (!self.config.root_path) return;

	Path? base_path = path::tnew(self.config.root_path);
	if (catch base_path)
	{
		log::error("Config base path is not valid for parsing libraries.");
		return;
	}

	String[] deps = self.all_dependencies();
	foreach (search_entry : self.all_dependency_search_paths())
	{
		search_entry = search_entry.strip_suffix("\\");
		if (!search_entry.ends_with("/")) search_entry = string::tformat("%s/", search_entry);

		Path? search_base = base_path.tappend(search_entry);
		if (catch search_base) continue;

		String[]? libs = libs_installed(search_base);
		if (catch libs) continue;

		foreach (lib : libs)
		{
			ManifestConfig? config = load_manifest(lib);
			if (catch config)
			{
				log::warn("Lib without manifest.json (%s)", lib);
				continue;
			}
			if (!array::contains(deps, config.provides)) continue;
			String dep_name = config.provides;
			Path lib_path = (Path)lib;
			Path scan_target = lib_path;
			bool is_compressed = path::is_file(lib_path);

			if (is_compressed)
			{
				if (lib_path.has_extension("c3i"))
				{
					log::debug("Found a declaration file (.c3i) at: %s", lib_path);
					open_path(self, lib_path);
				}
				else
				{
					log::debug("Found a compressed library archive (.c3l file) at: %s", lib_path);

					Path? cache_root = cache::get_or_create_cache_dir(self.config.root_path);
					if (catch cache_root) continue;
					Path? cache_target_dir = cache_root.tappend(dep_name);
					if (catch cache_target_dir) continue;
					if (cache::is_library_outdated(dep_name, cache_root, lib_path) ?? true)
					{
						log::info("Cache is stale or missing for %s. Extracting...", dep_name);

						if (path::exists(cache_target_dir)) (void)path::rmtree(cache_target_dir);
						if (catch err = path::mkdir(cache_target_dir, recursive: true))
						{
							log::error("Failed to create cache_target dir: %s", err);
							continue;
						}

						if (decompress_library(lib_path, cache_target_dir))
						{
							if (catch err = cache::update_library_meta(dep_name, cache_root, lib_path))
							{
								log::error("Failed to update meta file: %s", err);
							}
						}
					}
					else
					{
						log::debug("Cache hit for library %s. No offline modifications detected.", dep_name);
					}

					scan_target = cache_target_dir;
				}
			}
			else
			{
				log::debug("Found an uncompressed library folder (.c3l folder) at: %s", lib_path);
			}

			String[] paths = utils::find_source_files(tmem, scan_target);
			foreach (matched : paths)
			{
				log::debug("Found internal library source: %s", matched);
				open_path(self, matched);
			}
		}
	}
}

<*
 Extracts a zipped library archive to a target cache directory.
 @param source_archive : `Path to the .c3l / .zip file (e.g., "libs/glfw.c3l")`
 @param cache_target_dir : `Path to the destination directory (e.g., ".lsp-cache/glfw")`
*>
fn bool decompress_library(String source_archive, Path cache_target_dir)
{
	log::debug("Extracting archive %s to %s", source_archive, cache_target_dir);

	ZipArchive? archive = zip::open(tmem, source_archive, "r");
	if (catch archive)
	{
		log::error("Failed to open zip archive: %s", source_archive);
		return false;
	}
	defer (void)archive.close();

	if (catch err = archive.extract(cache_target_dir))
	{
		log::error("Extraction failed for %s: %s", source_archive, err);
		return false;
	}

	return true;
}

<*
 Paths of the `.c3l` entries, files or folders, in `dir`.
*>
fn String[]? libs_installed(String dir) @local
{
	if (!file::is_dir(dir)) return {};

	PathList entries = path::ls(tmem, path::tnew(dir)!)!;

	List{String} paths;
	paths.tinit();

	foreach (entry : entries)
	{
		if (!entry.has_extension("c3l")) continue;
		paths.push(string::tformat("%s/%s", dir, entry));
	}

	return paths.to_tarray();
}

<*
 Reads the manifest of an installed lib. Handles both the directory layout and
 the zipped `.c3l` archive layout that c3c accepts.
*>
fn ManifestConfig? load_manifest(String lib_path) @private
{
	String data;

	if (file::is_dir(lib_path))
	{
		data = (String)file::load_temp(string::tformat("%s/%s", lib_path, config::MANIFEST_CONFIG_NAME))!;
	}
	else
	{
		ZipArchive archive = zip::open(tmem, lib_path)!;
		defer (void)archive.close();
		data = (String)archive.read_file_all(tmem, config::MANIFEST_CONFIG_NAME)!;
	}

	return json::unmarshal(tmem, data, ManifestConfig)!;
}