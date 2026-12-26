module lsp::analysis::symbols;

import analyzer;
import std::collections::list, std::collections::map, std::collections::set;

import lsp::core;
import lsp;
import lsp::analysis;
import uri;

const sz MAX_WORKSPACE_SYMBOLS = 512;

<*
 A declaration of a file's symbols; `container` names the type it belongs to, empty at the top level.
 `member_kind` is the kind of a field, enum value or interface method, zero for other declarations.
*>
struct Entry @local
{
	Node* decl;
	SymbolKind member_kind;
	String name;
	String container;
}

<*
 Kind of the entry; an alias's comes from what it names, so it is looked up only when needed.
*>
fn SymbolKind Entry.kind(&self, AnalyzerContext* context) => self.member_kind ?: analysis::to_symbol_kind(context, self.decl);

alias SymbolList @local = List{DocumentSymbol};

fn SymbolInformation[]? get_document_symbols(LspProject* project, Uri uri)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	String file_uri = uri.to_raw_string(tmem);
	List{SymbolInformation} symbols;
	symbols.tinit();
	@each_entry(sf; Entry e)
	{
		symbols.push({ .name = e.name, .kind = e.kind(project.workspace.ctx), .location = { .uri = file_uri, .range = analysis::to_lsp_range(e.decl.range) }, .containerName = e.container });
	};
	return symbols.array_view();
}

<*
 Symbols whose full name, `Container.name`, contains `query`, ignoring case, named by it:
 clients filter the results by name, as VS Code's workspace symbol search does.
 @param [&in] project
*>
fn SymbolInformation[]? query_workspace_symbols(LspProject* project, String query)
{
	List{SymbolInformation} results;
	results.tinit();


	String q_lower = query.to_lower_tcopy();

	project.workspace.ctx.files.@each(; file_path, sf)
	{
		if (results.len() >= MAX_WORKSPACE_SYMBOLS) return results.array_view();

		if (sf && sf.ast.statements.len() > 0)
		{
			String file_uri;
			@each_entry(sf; Entry e)
			{
				if (results.len() >= MAX_WORKSPACE_SYMBOLS) return results.array_view();
				if (!q_lower.len || full_name_contains(e.container, e.name, q_lower))
				{
					if (!file_uri.len) file_uri = uri::from_file_path(tmem, file_path).to_raw_string(tmem);
					String full_name = e.container.len ? string::tformat("%s.%s", e.container, e.name) : e.name;
					results.push({ .name = full_name, .kind = e.kind(project.workspace.ctx), .location = { .uri = file_uri, .range = analysis::to_lsp_range(e.decl.range) }, .containerName = e.container });
				}
			};
		}
	};

	return results.array_view();
}

<*
 Outline of the file at `uri`: members and methods nest under the type of their name this file declares;
 methods on types declared elsewhere nest under an entry for their receiver type, as written.
*>
fn DocumentSymbol[]? get_document_symbol_tree(LspProject* project, Uri uri)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	AnalyzerContext* context = project.workspace.ctx;
	List{Entry} all;
	all.tinit();
	@each_entry(sf; Entry entry) { all.push(entry); };
	HashSet{String} declared;
	declared.tinit();
	foreach (entry : all)
	{
		if (!entry.container.len) declared.add(entry.name);
	}
	List{DocumentSymbol} outline;
	outline.tinit();
	List{SymbolList} children;
	children.tinit();
	HashMap{String, sz} index_of_decl;
	index_of_decl.tinit();
	HashMap{String, sz} index_of_group;
	index_of_group.tinit();
	List{Entry} declared_later;
	declared_later.tinit();

	foreach (entry : all)
	{
		DocumentSymbol sym = outline_symbol(context, entry.decl, entry.kind(context), entry.name);
		if (!entry.container.len)
		{
			if (!index_of_decl.has_key(entry.name)) index_of_decl.set(entry.name, outline.len());
			SymbolList members;
			members.tinit();
			outline.push(sym);
			children.push(members);
			continue;
		}
		if (try index = index_of_decl.get(entry.container))
		{
			children[index].push(sym);
			continue;
		}
		if (declared.contains(entry.container))
		{
			declared_later.push(entry);
			continue;
		}
		if (try index = index_of_group.get(entry.container))
		{
			outline[index].range.end = sym.range.end;
			children[index].push(sym);
			continue;
		}
		index_of_group.set(entry.container, outline.len());
		Node* receiver = query::receiver_type_expr(entry.decl)!!;
		SymbolList methods;
		methods.tinit();
		methods.push(sym);
		outline.push({ .name = entry.container, .kind = CLASS, .range = sym.range, .selection_range = analysis::to_lsp_range(receiver.range) });
		children.push(methods);
	}
	// Members declared before their type precede everything under it.
	foreach_r (entry : declared_later)
	{
		children[index_of_decl.get(entry.container)!!].insert_at(0, outline_symbol(context, entry.decl, entry.kind(context), entry.name));
	}
	foreach (idx, members : children) outline[idx].children = members.array_view();
	return outline.array_view();
}

<*
 Runs `@body` on the declarations of `sf` in order, each type followed by its fields, enum values or interface methods.
*>
macro void @each_entry(SourceFile* sf; @body(Entry entry)) @local
{
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		if (stmt.kind == FAULTDEF_DECL)
		{
			foreach (fault_node : stmt.as(FaultdefDecl).faults)
			{
				if (fault_node && fault_node.kind == FAULT_DECL) @body({ fault_node, {}, cursor::spelling(fault_node, tmem), "" });
			}
			continue;
		}
		String name = cursor::spelling(stmt, tmem);
		if (stmt.kind == MODULE_DECL) name = stmt.as(ModuleDecl).path.get().as(PathExpr).path.text ?? "";
		if (!name.len) continue;
		String container;
		if (try receiver = query::receiver_type_expr(stmt)) container = cursor::spelling(receiver, tmem);
		@body({ stmt, {}, name, container });
		NodeArray members;
		SymbolKind member_kind;
		switch (stmt.kind)
		{
			case STRUCT_DECL:
				members = stmt.as(StructDecl).fields;
				member_kind = FIELD;
			case ENUM_DECL:
				members = stmt.as(EnumDecl).variants;
				member_kind = ENUMMEMBER;
			case INTERFACE_DECL:
				members = stmt.as(InterfaceDecl).methods;
				member_kind = METHOD;
			default:
				break;
		}
		foreach (member : members)
		{
			if (!member || member.kind == ERROR) continue;
			String member_name = cursor::spelling(member, tmem);
			if (member_name.len) @body({ member, member_kind, member_name, name });
		}
	}
}

<*
 Whether `container.name`, or `name` alone when `container` is empty, contains `query`, ignoring ASCII case.
*>
fn bool full_name_contains(String container, String name, String query) @local
{
	if (contains_ignoring_case(name, query)) return true;
	if (!container.len) return false;
	if (contains_ignoring_case(container, query)) return true;
	foreach (idx, character : query)
	{
		if (character != '.') continue;
		String before = query[:idx];
		String after = query[idx + 1..];
		if (before.len <= container.len && after.len <= name.len
			&& container[container.len - before.len..].compare_to_ignore_case(before) == 0
			&& name[:after.len].compare_to_ignore_case(after) == 0) return true;
	}
	return false;
}

<*
 Whether `text` contains `query_lower`, ignoring ASCII case; `String.index_of`'s search.
 @require query_lower.len > 0
*>
fn bool contains_ignoring_case(String text, String query_lower) @local
{
	if (text.len < query_lower.len) return false;
	char first = query_lower[0];
	foreach (idx, character : text[..^query_lower.len])
	{
		if (character.to_lower() == first && text[idx:query_lower.len].compare_to_ignore_case(query_lower) == 0) return true;
	}
	return false;
}

fn DocumentSymbol outline_symbol(AnalyzerContext* context, Node* decl, SymbolKind kind, String name) @local
{
	Range selection = decl.range;
	if (try ident = cursor::decl_name(decl)) selection = ident.range;
	String detail;
	switch (decl.kind)
	{
		case MODULE_DECL:
			selection = decl.as(ModuleDecl).path.get().range ?? decl.range;
		case FN_DECL:
			FnDecl* fd = decl.as(FnDecl);
			detail = string::tformat("fn %s (%s)", declaration::node_text(context, fd.ret_type), parameter_list(context, fd.params));
		case MACRO_DECL:
			MacroDecl* md = decl.as(MacroDecl);
			String params = parameter_list(context, md.params);
			if (try body_params = md.body_params.get()) params = string::tformat("%s; %s", params, declaration::node_text(context, body_params));
			String ret = declaration::type_text(context, md.ret_type);
			detail = ret.len ? string::tformat("macro %s (%s)", ret, params) : string::tformat("macro (%s)", params);
		case VAR_DECL:
			detail = declaration::type_text(context, decl.as(VarDecl).type);
		default:
			break;
	}
	return { .name = name, .detail = detail, .kind = kind, .range = analysis::to_lsp_range(decl.range), .selection_range = analysis::to_lsp_range(selection) };
}

<*
 `params` as written, separated by commas.
*>
fn String parameter_list(AnalyzerContext* context, NodeArray params) @local
{
	DString out;
	out.tinit();
	foreach (param : params)
	{
		if (!param || param.kind == ERROR) continue;
		if (out.len()) out.append(", ");
		out.append(declaration::node_text(context, param));
	}
	return out.str_view();
}
