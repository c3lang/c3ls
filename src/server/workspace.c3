module lsp::core;
import lsp, analyzer, uri, std::collections;

struct LspWorkspace
{
	AnalyzerContext* ctx;
	Allocator allocator;
	HashMap{String, List{LspDiagnostic}} diagnostics;
	HashMap{String, List{LspDiagnostic}} c3c_diagnostics;
}

LspWorkspace* active_workspace @local;
String active_processing_path @local;

const sz MAX_DIAGNOSTICS_PER_FILE = 100;

fn void on_analyzer_diagnostic(SourceFile* file, Range range, DiagnosticLevel level, String message)
{
	if (!active_workspace) return;

	String path = file ? file.path : active_processing_path;
	if (!path) return;

	List{LspDiagnostic}* list = list_for(&active_workspace.diagnostics, path, active_workspace.allocator);
	if (list.len() >= MAX_DIAGNOSTICS_PER_FILE) return;

	DiagnosticSeverity severity;
	switch (level)
	{
		case ERROR: severity = ERROR;
		case WARN: severity = WARNING;
		case INFO: severity = INFORMATION;
		case NOTE: severity = HINT;
	}
	list.push({
		.range = analysis::to_lsp_range(range),
		.severity = severity,
		.message = message.copy(active_workspace.allocator),
		.source = "c3-analyzer"
	});
}

<*
 The diagnostics of `path` in `map`, created empty on first use.
 @param [&inout] map
*>
fn List{LspDiagnostic}* list_for(HashMap{String, List{LspDiagnostic}}* map, String path, Allocator allocator) @local
{
	List{LspDiagnostic}* list = map.get_or_create_ref(path);
	if (!list.is_initialized()) list.init(allocator);
	return list;
}

fn void LspWorkspace.init(&self, Allocator allocator)
{
	self.allocator = allocator;
	self.ctx = context::create(allocator);
	self.diagnostics.init(allocator);
	self.c3c_diagnostics.init(allocator);
}

<*
 Frees the message of every diagnostic in `list` and empties it.
 @param [&inout] list
*>
fn void free_messages(List{LspDiagnostic}* list, Allocator allocator) @local
{
	foreach (diag : *list) diag.message.free(allocator);
	list.clear();
}

<*
 Frees every list in `map`, with its messages, and empties the map.
 @param [&inout] map
*>
fn void free_lists(HashMap{String, List{LspDiagnostic}}* map, Allocator allocator) @local
{
	map.@each_entry(; entry)
	{
		free_messages(&entry.value, allocator);
		entry.value.free();
	};
	map.clear();
}

fn void LspWorkspace.free(&self)
{
	free_lists(&self.diagnostics, self.allocator);
	self.diagnostics.free();
	free_lists(&self.c3c_diagnostics, self.allocator);
	self.c3c_diagnostics.free();

	context::free(self.ctx);
}

<*
 Retrieves a parsed SourceFile by its normalized path identifier.
*>
fn SourceFile*? LspWorkspace.get_source_file_by_path(&self, String path)
{
	return self.ctx.files.get(path);
}

<*
 The first `qname` entry of `#map` that `sf` can see at `loc`.
*>
macro Node*? LspWorkspace.@first_accessible(&self, #map, String qname, String mod_name, SourceFile* sf, Location loc)
{
	query::@each_declaration(#map, qname; entry)
	{
		if (entry.node && entry.node.kind != ERROR && (!sf || query::is_symbol_accessible_at(self.ctx, sf, loc, entry.node, mod_name))) return entry.node;
	};
	return NOT_FOUND~;
}

<*
 The first declaration, enum value or struct field named `name`; when `sf` is given, only those it can see at `loc`.
*>
fn Node*? LspWorkspace.find_symbol_by_name(&self, String name, SourceFile* sf = null, Location loc = { -1, -1 })
{
	if (!name) return NOT_FOUND~;

	self.ctx.modules.@each(; mod_name, mod)
	{
		if (!sf || query::is_module_visible_at(self.ctx, sf, loc, mod_name))
		{
			String qname = string::tformat("%s::%s", mod_name, name);
			if (try node = self.@first_accessible(self.ctx.registry.functions, qname, mod_name, sf, loc)) return node;
			if (try node = self.@first_accessible(self.ctx.registry.types, qname, mod_name, sf, loc)) return node;
			if (try node = self.@first_accessible(self.ctx.registry.macros, qname, mod_name, sf, loc)) return node;
		}
	};

	self.ctx.modules.@each(; mod_name, mod)
	{
		if (mod && (!sf || query::is_module_visible_at(self.ctx, sf, loc, mod_name)))
		{
			foreach (mod_node : mod.nodes)
			{
				if (!mod_node || (sf && !query::is_symbol_accessible_at(self.ctx, sf, loc, mod_node, mod_name))) continue;
				Node*[] members;
				switch (mod_node.kind)
				{
					case ENUM_DECL: members = mod_node.as(EnumDecl).variants;
					case STRUCT_DECL: members = mod_node.as(StructDecl).fields;
					default: continue;
				}
				foreach (member : members)
				{
					if (member && member.kind == VAR_DECL && member.as(VarDecl).name.is(name)) return member;
				}
			}
		}
	};

	self.ctx.files.@each(; file_path, file_sf)
	{
		if (file_sf)
		{
			String file_mod = query::get_source_file_module_name(file_sf);
			foreach (stmt : file_sf.ast.statements)
			{
				if (!stmt || stmt.kind == ERROR) continue;
				if (sf && !query::is_symbol_accessible_at(self.ctx, sf, loc, stmt, file_mod)) continue;
				if (cursor::spelling(stmt, tmem) == name) return stmt;
			}
		}
	};
	return NOT_FOUND~;
}

fn bool positions_less_than(LspPosition p1, LspPosition p2) @local
{
	if (p1.line < p2.line) return true;
	if (p1.line > p2.line) return false;
	return p1.character < p2.character;
}

fn bool positions_less_than_or_equal(LspPosition p1, LspPosition p2) @local
{
	if (p1.line < p2.line) return true;
	if (p1.line > p2.line) return false;
	return p1.character <= p2.character;
}

fn bool ranges_overlap(LspRange first, LspRange second) @local
{
	if (first.start.line == second.start.line && first.start.character == second.start.character) return true;
	if (first.start.line == first.end.line && first.start.character == first.end.character)
	{
		return positions_less_than_or_equal(second.start, first.start) && positions_less_than(first.start, second.end);
	}
	if (second.start.line == second.end.line && second.start.character == second.end.character)
	{
		return positions_less_than_or_equal(first.start, second.start) && positions_less_than(second.start, first.end);
	}
	return positions_less_than(first.start, second.end) && positions_less_than(second.start, first.end);
}

fn LspDiagnostic[] LspWorkspace.get_diagnostics(&self, String path)
{
	String norm_path = uri::normalize_path(tmem, path);

	LspDiagnostic[] analyzer_diags = (self.diagnostics.get_ref(path) ?? self.diagnostics.get_ref(norm_path)).array_view() ?? {};
	LspDiagnostic[] c3c_diags = (self.c3c_diagnostics.get_ref(norm_path) ?? self.c3c_diagnostics.get_ref(path)).array_view() ?? {};
	if (!c3c_diags.len) return analyzer_diags;
	if (!analyzer_diags.len) return c3c_diags;

	List{LspDiagnostic} merged;
	merged.tinit();
	merged.push_all(analyzer_diags);

	foreach (cd : c3c_diags)
	{
		bool overlaps = false;
		foreach (ad : analyzer_diags)
		{
			if (ranges_overlap(ad.range, cd.range))
			{
				overlaps = true;
				break;
			}
		}
		if (!overlaps)
		{
			merged.push(cd);
		}
	}

	return merged.to_tarray();
}

fn void LspWorkspace.clear_diagnostics_for_path(&self, String path)
{
	if (try list = self.diagnostics.get_ref(path))
	{
		free_messages(list, self.allocator);
		list.free();
		(void)self.diagnostics.remove(path);
	}
}

fn void LspWorkspace.clear_c3c_diagnostics_for_path(&self, String path)
{
	if (try list = self.c3c_diagnostics.get_ref(uri::normalize_path(tmem, path)))
	{
		free_messages(list, self.allocator);
	}
	else if (try list = self.c3c_diagnostics.get_ref(path))
	{
		free_messages(list, self.allocator);
	}
}

fn void LspWorkspace.clear_all_c3c_diagnostics(&self)
{
	free_lists(&self.c3c_diagnostics, self.allocator);
}

fn void LspWorkspace.add_c3c_diagnostic(&self, String path, LspDiagnostic diag)
{
	List{LspDiagnostic}* list = path ? list_for(&self.c3c_diagnostics, path, self.allocator) : null;
	if (!list || list.len() >= MAX_DIAGNOSTICS_PER_FILE)
	{
		diag.message.free(self.allocator);
		return;
	}
	list.push(diag);
}

fn void LspWorkspace.parse_c3c_lsp_output(&self, String output, String root_path = "")
{
	self.clear_all_c3c_diagnostics();

	bool in_protocol;
	foreach (line : output.tsplit("\n"))
	{
		String trimmed = line.trim().strip_prefix(">").trim();

		if (trimmed == "BEGINLSP")
		{
			in_protocol = true;
			continue;
		}
		if (trimmed == "ENDLSP-OK" || trimmed == "ENDLSP-ERROR")
		{
			in_protocol = false;
			break;
		}

		if (!in_protocol || !trimmed.starts_with("LSPERR|")) continue;

		// Severity, file, line, column, then the message.
		String[] fields = trimmed["LSPERR|".len..].tsplit("|", max: 5);
		if (fields.len < 5) continue;
		// c3c quotes and escapes the path and the message.
		String? raw_file = fields[1].trim().tunescape(allow_unquoted: true);
		if (catch raw_file) continue;
		String raw_msg = fields[4].trim();
		// `--lsp2` puts the span's length before the message, which is always quoted.
		sz span_len;
		if (raw_msg.len && raw_msg[0].is_digit())
		{
			if (try p5 = raw_msg.index_of_char('|'))
			{
				span_len = string::to_integer{sz}(raw_msg[:p5].trim()) ?? 0;
				raw_msg = raw_msg[p5 + 1..].trim();
			}
		}
		String? msg = raw_msg.tunescape(allow_unquoted: true);
		if (catch msg) continue;

		sz l_num = string::to_integer{sz}(fields[2].trim()) ?? 0;
		sz c_num = string::to_integer{sz}(fields[3].trim()) ?? 0;
		if (l_num <= 0 || c_num <= 0) continue;
		sz l_0 = l_num - 1;
		sz c_0 = c_num - 1;

		DiagnosticSeverity severity;
		switch (fields[0].trim())
		{
			case "error": severity = ERROR;
			case "warn": severity = WARNING;
			case "note": severity = HINT;
			default: continue;
		}

		String norm_file = uri::normalize_path(tmem, raw_file);
		if (root_path && !norm_file.starts_with("/") && !(norm_file.len >= 2 && norm_file[1] == ':'))
		{
			norm_file = string::tformat("%s/%s", root_path, norm_file);
		}

		LspRange range = { .start = { .line = l_0, .character = c_0 }, .end = { .line = l_0, .character = c_0 + (span_len ?: 1) } };
		if (try sf = self.get_source_file_by_path(norm_file))
		{
			// c3c counts columns in bytes; LSP and the analyzer count UTF-16 code units.
			sz line_start = utils::compute_byte_offset(sf.content, l_0, 0);
			String line_text = sf.content[line_start..];
			line_text = line_text[:line_text.index_of_char('\n') ?? line_text.len];
			range.start.character = core::utf16_units(line_text[:min(c_0, line_text.len)]);
			range.end.character = core::utf16_units(line_text[:min(c_0 + (span_len ?: 1), line_text.len)]);
			// Without a length, as from a c3c without `--lsp2`, the range is the token where the error starts.
			if (!span_len)
			{
				sz tok_idx = sf.lexer.token_at({ .line = (int)l_0, .column = (int)range.start.character });
				if (tok_idx >= 0) range = analysis::to_lsp_range(sf.lexer.tokens[tok_idx].range());
			}
		}

		LspDiagnostic diag = {
			.range = range,
			.severity = severity,
			.message = msg.copy(self.allocator),
			.source = "c3c"
		};

		self.add_c3c_diagnostic(norm_file, diag);
	}
}

<*
 Runs `#work` with analyzer diagnostics reported to this workspace for `path`.
*>
macro bool LspWorkspace.@reporting(&self, String path, #work)
{
	active_workspace = self;
	active_processing_path = path;
	diagnostics::callback = &on_analyzer_diagnostic;
	defer
	{
		active_workspace = null;
		active_processing_path = "";
	}
	return #work;
}

fn bool LspWorkspace.parse_and_register_file(&self, String path, String text)
{
	self.clear_diagnostics_for_path(path);

	return self.@reporting(path, context::parse_and_register(self.ctx, text, path));
}

fn bool LspWorkspace.analyze_file(&self, String path) => self.@reporting(path, context::analyze_file(self.ctx, path));

fn bool LspWorkspace.process_file(&self, String path, String text)
{
	self.clear_diagnostics_for_path(path);

	return self.@reporting(path, context::process(self.ctx, text, path));
}
