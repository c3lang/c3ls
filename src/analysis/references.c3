module lsp::analysis::references;

import analyzer::core;
import analyzer::cursor;
import analyzer::sema::query;

import std::collections::list;
import std::io;

import lsp::core;
import lsp;
import lsp::analysis;
import uri;

struct RefCollectorContext
{
	LspProject* project;
	SourceFile* sf;
	List{Node*}* targets;
	<* Whether a declaration sharing a use with a target becomes one. *>
	bool is_linking;
	String symbol_name;
	String file_uri;
	bool include_declaration;
	List{LspLocation} * locations;
	TypeNameScope types;
}

<*
 True for declarations visible only inside their enclosing function.
*>
fn bool is_local_decl(Node* node)
{
	if (!node) return false;
	switch (node.kind)
	{
		case VAR_DECL:
			switch (node.as(VarDecl).var_kind)
			{
				case VAR_GLOBAL:
				case VAR_FIELD:
				case VAR_BITFIELD:
					return false;
				default:
					return true;
			}
		case TRY_EXPR:
		case CATCH_EXPR:
		case CONTRACT_PARAM:
			return true;
		default:
			return @ok(query::label_of(node));
	}
}

<*
 Name token introduced by a declaration or labelled statement `node`.
*>
fn Ident*? declared_name(Node* node)
{
	if (!node) return NOT_FOUND~;
	return cursor::decl_name(node) ?? query::label_of(node);
}

<*
 Name token through which a non-declaration node refers to a symbol, or null.
*>
fn Ident*? ref_name(Node* node)
{
	if (!node) return NOT_FOUND~;
	switch (node.kind)
	{
		case IDENT_EXPR:
			return node.as(IdentExpr).ident ?: NOT_FOUND~;
		case TYPE_EXPR:
			TypeExpr* te = node.as(TypeExpr);
			return te.type_kind == TYPE_IDENTIFIER ? te.unresolved.name.get() : NOT_FOUND~;
		case ATTRIBUTE_DECL:
			return node.as(AttributeDecl).name.get();
		case CONTRACT_PARAM:
			return node.as(ContractParam).ident.get();
		case GENERIC_EXTEND_DECL:
			return node.as(GenericExtendDecl).name;
		default:
			return query::jump_label(node);
	}
}

<*
 Whether `ref`, the name token of non-declaration `node`, refers to a target.
 @param [&in] ctx
 @param [&in] node
*>
fn bool refers_to_target(RefCollectorContext* ctx, Node* node, Ident* ref) @local
{
	if (node.kind == TYPE_EXPR && !@ok(node.as(TypeExpr).unresolved.path.get()))
	{
		return ctx.targets.contains(ctx.types.resolve(ref)) ?? false;
	}
	List{Node*}? decls = query::declarations_at(ctx.project.workspace.ctx, ctx.sf, ref.range.start);
	if (catch decls) return false;
	bool refers;
	foreach (decl : decls)
	{
		if (ctx.targets.contains(decl)) refers = true;
	}
	if (!refers || !ctx.is_linking) return refers;
	foreach (decl : decls)
	{
		if (!ctx.targets.contains(decl)) ctx.targets.push(decl);
	}
	return true;
}

fn ChildVisitResult collect_references_callback(Node* child, Node* parent, void* user_data)
{
	if (!child || child.kind == ERROR) return CONTINUE;
	RefCollectorContext* ctx = user_data;

	Ident*? name = NOT_FOUND~;
	if (ctx.targets.contains(child))
	{
		if (!ctx.include_declaration) return RECURSE;
		name = declared_name(child) ?? ref_name(child);
	}
	else if (!@ok(declared_name(child)))
	{
		if (try ref = ref_name(child) && ref.text == ctx.symbol_name && refers_to_target(ctx, child, ref)) name = ref;
	}
	if (catch name) return RECURSE;
	if (name.text != ctx.symbol_name) return RECURSE;

	LspLocation loc = {
		.uri = ctx.file_uri,
		.range = analysis::to_lsp_range(name.range)
	};

	ctx.locations.push(loc);
	return RECURSE;
}

fn void collect_in_file(LspProject* project, SourceFile* sf, String file_uri, List{Node*}* targets, String symbol_name, bool include_declaration, List{LspLocation}* results, bool is_linking = false)
{
	RefCollectorContext ref_ctx = {
		.project = project,
		.sf = sf,
		.targets = targets,
		.is_linking = is_linking,
		.symbol_name = symbol_name,
		.file_uri = file_uri,
		.include_declaration = include_declaration,
		.locations = results
	};
	ref_ctx.types.init(project.workspace.ctx, sf);
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		ref_ctx.types.enter(stmt);
		cursor::visit(stmt, null, {.on_enter = &collect_references_callback }, &ref_ctx);
	}
}

<*
 Symbol name of a declaration as spelled at its use sites.
*>
fn String decl_symbol_name(Node* decl_node)
{
	if (try name = declared_name(decl_node) ?? ref_name(decl_node)) return name.text;
	return analysis::get_node_symbol_name(decl_node);
}

<*
 Uses of the symbol at `pos` in its own file, its declaration included.
*>
fn DocumentHighlight[]? highlights(LspProject* project, Uri uri, LspPosition pos)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	List{Node*} targets = query::declarations_at(project.workspace.ctx, sf, analysis::to_location(pos))!;
	String symbol_name = decl_symbol_name(targets[0]);
	if (symbol_name.len == 0) return {};

	List{LspLocation} locations;
	locations.tinit();
	collect_in_file(project, sf, uri.to_raw_string(tmem), &targets, symbol_name, true, &locations);
	DocumentHighlight[] found = alloc::new_array(tmem, DocumentHighlight, locations.len());
	foreach (idx, location : locations) found[idx].range = location.range;
	return found;
}

fn LspLocation[]? find_references(LspProject* project, Uri uri, LspPosition pos, ReferenceContext context)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	List{Node*} targets = query::declarations_at(project.workspace.ctx, sf, analysis::to_location(pos))!;
	return references_to(project, uri, sf, &targets, context.includeDeclaration);
}

<*
 Declarations and uses to change together when the symbol at `pos` is renamed. `targets` receives the declarations.
 @param [&inout] targets
*>
fn LspLocation[]? linked_references(LspProject* project, Uri uri, LspPosition pos, List{Node*}* targets)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	targets.push_all(query::declarations_at(project.workspace.ctx, sf, analysis::to_location(pos)).array_view())!;
	while (true)
	{
		sz known = targets.len();
		LspLocation[] found = references_to(project, uri, sf, targets, true, is_linking: true);
		// Uses of a declaration found on the way may have been passed already.
		if (targets.len() == known) return found;
	}
}

<*
 Uses of `targets`, found from the file `sf` at `uri`.
 @param [&in] project
 @param [&inout] targets
*>
fn LspLocation[] references_to(LspProject* project, Uri uri, SourceFile* sf, List{Node*}* targets, bool include_declaration, bool is_linking = false) @local
{
	String symbol_name = decl_symbol_name(targets.get(0));
	if (symbol_name.len == 0) return {};

	List{LspLocation} results;
	results.tinit();

	if (is_local_decl(targets.get(0)))
	{
		collect_in_file(project, sf, uri.to_raw_string(tmem), targets, symbol_name, include_declaration, &results);
		return results.array_view();
	}

	project.workspace.ctx.files.@each(; file_path, target_sf)
	{
		if (target_sf && target_sf.mentions(symbol_name))
		{
			String raw_target_uri = uri::from_file_path(tmem, file_path).to_raw_string(tmem);
			collect_in_file(project, target_sf, raw_target_uri, targets, symbol_name, include_declaration, &results, is_linking);
		}
	};

	return results.array_view();
}
