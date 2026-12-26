module lsp::analysis::hover;
import analyzer, lsp, uri, std::collections::list;

struct CallFinderContext
{
	Range target_range;
	CallExpr* found_call;
}

fn ChildVisitResult find_call_callback(Node* child, Node* parent, void* user_data)
{
	if (!child || child.kind == ERROR) return CONTINUE;
	CallFinderContext* ctx = user_data;
	if (child.kind == CALL_EXPR && child.range.contains_range(ctx.target_range))
	{
		ctx.found_call = child.as(CallExpr);
		return RECURSE;
	}
	return RECURSE;
}

struct AccessFinderContext
{
	Range target_range;
	AccessExpr* found_access;
}

fn ChildVisitResult find_enclosing_access_callback(Node* child, Node* parent, void* user_data)
{
	if (!child || child.kind == ERROR) return CONTINUE;
	AccessFinderContext* ctx = user_data;
	if (child.kind == ACCESS_EXPR && child.range.contains_range(ctx.target_range))
	{
		ctx.found_access = child.as(AccessExpr);
		return RECURSE;
	}
	return RECURSE;
}

<*
 Hover for a compile-time property: its signature, its evaluated value when known, then `doc`.
*>
fn String property_hover(String signature, String ct_eval, String doc) @local
{
	DString text;
	text.tinit();
	text.appendf("```c3\n%s\n", signature);
	if (ct_eval.len > 0) text.appendf("// Compile-Time Evaluation:\n%s\n", ct_eval);
	text.append("```");
	if (doc.len > 0) text.appendf("\n\n%s", doc);
	return text.str_view();
}

<*
 Signatures of `members`, one per line; fields are followed by their type's name.
*>
fn String member_signatures(AnalyzerContext* context, SourceFile* sf, Location loc, Node*[] members) @local
{
	DString out;
	out.tinit();
	out.append("```c3\n");
	foreach (member : members)
	{
		String signature = declaration::signature(context, member, analysis::get_node_symbol_name(member), single_line: true);
		out.append(query::bind_text(context, signature, query::member_binding_at(context, sf, loc, member)));
		if (member.kind != STRUCT_DECL) out.append(';');
		if (!@ok(query::receiver_type_expr(member))) out.appendf(" // %s", query::member_owner(context, member) ?? "");
		out.append('\n');
	}
	out.append("```");
	return out.str_view();
}

<*
 Hover text at `pos`. On a documented keyword its doc follows whatever the code there shows,
 such as the declaration it starts or the value it evaluates to; alone it comes after the keyword's syntax.
*>
fn String? hover(LspProject* project, Uri uri, LspPosition pos)
{
	Location loc = {
		.line = (int)pos.line,
		.column = (int)pos.character
	};

	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;

	String shown = code_hover(project, sf, loc)!;
	sz tok_idx = sf.lexer.token_at(loc);
	if (tok_idx < 0) return shown;
	Keyword? kw = Keyword::lookup_field(name, sf.lexer.tokens[tok_idx].value());
	if (catch kw) return shown;
	if (!kw.docs.len) return shown;
	if (shown.len) return string::tformat("%s\n\n%s", shown, kw.docs);
	return string::tformat("```c3\n%s\n```\n\n%s", kw.syntax(), kw.docs);
}

struct TypeAtContext
{
	Location loc;
	TypeExpr* found;
}

fn ChildVisitResult find_type_at_callback(Node* child, Node* parent, void* user_data)
{
	TypeAtContext* ctx = user_data;
	if (!child || child.kind == ERROR || !child.range.contains(ctx.loc)) return CONTINUE;
	if (child.kind == TYPE_EXPR) ctx.found = child.as(TypeExpr);
	return RECURSE;
}

<*
 The type whose suffix, such as `*`, `[]`, `[N]`, a vector or `?`, is under the mouse at `loc`.
 Unlike the caret lookup, which gives the base type on the suffix's first character,
 it matches only the type that holds the character at `loc`.
*>
fn TypeExpr*? suffix_type_at(SourceFile* sf, Location loc) @local
{
	Node* top = query::enclosing_top_level(sf, loc)!;
	TypeAtContext ctx = { .loc = loc };
	cursor::visit(top, null, {.on_enter = &find_type_at_callback }, &ctx);
	TypeExpr* found = ctx.found;
	if (!found) return NOT_FOUND~;
	switch (found.type_kind)
	{
		case TYPE_POINTER:
		case TYPE_SLICE:
			return found;
		case TYPE_ARRAY:
		case TYPE_VECTOR:
			return found.array.len_expr.contains(loc) || found.array.simd.contains(loc) ? NOT_FOUND~ : found;
		default:
			return found.optional && on_question(sf, loc) ? found : NOT_FOUND~;
	}
}

fn bool on_question(SourceFile* sf, Location loc) @local
{
	sz tok_idx = sf.lexer.token_at(loc);
	return tok_idx >= 0 && sf.lexer.tokens[tok_idx].kind == QUESTION;
}

<*
 Range of what is hovered at `pos`: a declared name, or the whole expression or type there,
 such as a vector type or `$$name`. Clients that get no range pick the hovered word themselves
 and split such names.
*>
fn LspRange? hover_range(LspProject* project, Uri uri, LspPosition pos)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	Location loc = { .line = (int)pos.line, .column = (int)pos.character };
	if (try suffix = suffix_type_at(sf, loc)) return analysis::to_lsp_range(suffix.range);
	Node* node = query::node_at(sf, loc)!;
	if (node.kind == ERROR) return NOT_FOUND~;
	Ident*? name = references::declared_name(node);
	if (catch name) return analysis::to_lsp_range(node.range);
	if (name.range.touches(loc)) return analysis::to_lsp_range(name.range);
	sz tok_idx = sf.lexer.token_at(loc);
	if (tok_idx < 0) return NOT_FOUND~;
	return analysis::to_lsp_range(sf.lexer.tokens[tok_idx].range());
}

fn String? code_hover(LspProject* project, SourceFile* sf, Location loc) @local
{
	// A tag of a doc contract, such as `@param`.
	Token[] tokens = sf.lexer.tokens.array_view();
	sz index = sf.lexer.token_at(loc);
	if (index >= 0 && tokens[index].kind == AT_IDENT)
	{
		sz doc_idx = index - 1;
		while (doc_idx >= 0 && tokens[doc_idx].kind != DOCS_START && tokens[doc_idx].kind != DOCS_END) doc_idx--;
		if (doc_idx >= 0 && tokens[doc_idx].kind == DOCS_START)
		{
			String tag = tokens[index].value().strip_prefix("@");
			bool optional = index + 1 < tokens.len && tokens[index + 1].kind == QUESTION && tokens[index + 1].start == tokens[index].end();
			if (optional) tag = string::tformat("%s?", tag);
			if (try doc_tag = DocTag::lookup_field(name, tag)) return string::tformat("```c3\n%s\n```\n\n%s", doc_tag.syntax, doc_tag.doc);
		}
	}

	Range target_range = {.start = loc,.end = loc };
	Node*? target_node = cursor::find_at(sf.ast.statements.array_view(), target_range);

	// `$$name` and `$$NAME`, defined by the compiler.
	Ident* builtin = null;
	if (try target_node && target_node.kind == BUILTIN_EXPR) builtin = target_node.as(BuiltinExpr).name;
	if (try target_node && target_node.kind == COMPILER_CONST_EXPR) builtin = target_node.as(CompilerConstExpr).expr.name;
	if (builtin)
	{
		String text = builtin.text;
		String label = string::tformat("$$%s", text);
		String doc;
		if (try target_node && target_node.kind == BUILTIN_EXPR)
		{
			if (try builtin_fn = Builtin::lookup_field(name, text))
			{
				label = builtin_fn.signature();
				doc = builtin_fn.doc;
			}
		}
		else if (try constant = BuiltinConstant::lookup_field(name, text))
		{
			doc = constant.doc;
		}
		return doc.len ? string::tformat("```c3\n%s\n```\n\n%s", label, doc) : string::tformat("```c3\n%s\n```", label);
	}

	if (try target_node && target_node.kind == IDENT_EXPR && query::in_feature_list(sf, target_node))
	{
		String feature = target_node.as(IdentExpr).ident.text;
		if (try known = BuiltinFeature::lookup_field(name, feature)) return string::tformat("```c3\n%s\n```\n\n%s", feature, known.doc);
	}

	if (try suffix = suffix_type_at(sf, loc))
	{
		String full = cursor::spelling(suffix, tmem);
		String type = full.strip_suffix("?");
		if (suffix.optional && on_question(sf, loc)) return string::tformat("```c3\n%s\n```\n\nOptional `%s`.", full, type);
		String kind;
		Node* base;
		switch (suffix.type_kind)
		{
			case TYPE_POINTER: kind = "Pointer to"; base = suffix.modify.base;
			case TYPE_SLICE: kind = "Slice of"; base = suffix.modify.base;
			case TYPE_ARRAY: kind = "Array of"; base = suffix.array.base;
			case TYPE_VECTOR: kind = "Vector of"; base = suffix.array.base;
			default: break;
		}
		if (base) return string::tformat("```c3\n%s\n```\n\n%s `%s`.", type, kind, cursor::spelling(base, tmem));
	}

	// An overloaded operator shows the method it calls.
	List{OverloadCall} operators;
	operators.tinit();
	query::operator_overloads_at(project.workspace.ctx, sf, loc, &operators);

	AccessFinderContext acc_finder = {.target_range = target_range,.found_access = null };
	CallFinderContext call_finder = {.target_range = target_range,.found_call = null };
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		cursor::visit(stmt, null, {.on_enter = &find_enclosing_access_callback }, &acc_finder);
		cursor::visit(stmt, null, {.on_enter = &find_call_callback }, &call_finder);
	}

	// An access describes its member only; its left side has hover of its own.
	AccessExpr* access = acc_finder.found_access;
	if (access && !access.member.contains(loc)) access = null;
	Node*? ct_node = access ? access : (call_finder.found_call ? call_finder.found_call : target_node);
	if (try ct_node && !operators.len())
	{
		AnalyzerContext* actx = project.workspace.ctx;
		if (ct_node.kind == ACCESS_EXPR)
		{
			AccessExpr* acc = ct_node.as(AccessExpr);
			String mem_name = acc.member.spelling();
			// A property of a compile-time value: what it gives, its value when known, and its doc.
			List{CtProperty} props;
			props.tinit();
			if (try left = query::ct_value(actx, sf, acc.left) && query::ct_properties(actx, sf, left, acc.access_kind, &props))
			{
				foreach (prop : props)
				{
					if (prop.name != mem_name) continue;
					Type* type;
					String evaluated;
					if (try value = query::ct_value(actx, sf, ct_node))
					{
						type = value.runtime_type(actx);
						evaluated = string::tformat("%s", value);
					}
					String left_text = macro_expand::get_node_source_text(sf, acc.left);
					String signature = string::tformat("%s%s%s : %s", left_text, acc.access_kind == STATIC ? "::" : ".", prop.name, type ? string::tformat("%s", type) : prop.type_desc);
					return property_hover(signature, evaluated, prop.doc);
				}
			}
			if (acc.access_kind == INSTANCE)
			{
				if (try property = ValueProperty::lookup_field(name, mem_name))
				{
					Type* recv_type = query::type_of(actx, sf, acc.left, loc);
					if (Type* type = query::value_property_type(actx, sf, recv_type, property)) return string::tformat("```c3\n%s %s\n```\n\n%s", type, property.name, property.doc);
				}
				if (query::is_swizzle(mem_name))
				{
					if (Type* type = query::member_type(actx, sf, query::type_of(actx, sf, acc.left, loc), mem_name, loc)) return string::tformat("```c3\n%s %s\n```", type, mem_name);
				}
			}
		}
		// `$stringify` gives its argument's text; `$Typeof` the type of its expression.
		String shown;
		if (ct_node.kind == CT_STRINGIFY_EXPR) shown = string::tformat("\"%s\"", macro_expand::get_node_source_text(sf, ct_node.as(CtStringifyExpr).inner_expr));
		if (ct_node.kind == TYPE_EXPR && ct_node.as(TypeExpr).type_kind == TYPE_TYPEOF)
		{
			if (try value = query::ct_value(actx, sf, ct_node)) shown = string::tformat("%s", value);
		}
		if (shown.len) return string::tformat("```c3\n// Compile-Time Evaluation:\n%s\n```", shown);
	}

	List{Node*} overloads;
	overloads.tinit();
	Node*? decl_node = operators.len() ? operators[0].method : query::resolve_symbol_at(project.workspace.ctx, sf, loc, &overloads);
	if (catch decl_node) return "";
	// A member of a generic instance shows the instance's types: `int element` for `Type element` on a `List{int}`.
	GenericBinding binding = operators.len()
		? query::member_binding(project.workspace.ctx, sf, operators[0].receiver, decl_node)
		: query::member_binding_at(project.workspace.ctx, sf, loc, decl_node);

	if (decl_node.kind == TYPE_EXPR)
	{
		if (try pt = PrimitiveType::lookup_field(name, cursor::raw_type_identifier(decl_node) ?? ""))
		{
			return string::tformat("```c3\n%s\n```\n\n%s", pt.name, pt.doc);
		}
	}

	String symbol_name = analysis::get_node_symbol_name(decl_node);
	if (symbol_name.len == 0 && decl_node.kind != MODULE_DECL && decl_node.kind != PATH_EXPR) return "";

	if (overloads.len() > 1 && @ok(query::member_owner(project.workspace.ctx, decl_node))) return member_signatures(project.workspace.ctx, sf, loc, overloads.array_view());

	String doc_comment = declaration::docs(decl_node);
	if (doc_comment.len == 0 && decl_node.kind == ATTRIBUTE_DECL)
	{
		doc_comment = decl_node.as(AttributeDecl).attribute_kind.doc;
	}

	DString md_buf;
	md_buf.tinit();
	md_buf.append(declaration::header(project.workspace.ctx, decl_node, symbol_name, binding));
	if (overloads.len() > 1)
	{
		foreach (idx, overload : overloads)
		{
			md_buf.appendf("%s`%s`", idx ? ", " : "\n\nAmbiguous, declared in ", query::module_of(project.workspace.ctx, overload));
		}
	}
	if (doc_comment.len > 0) md_buf.appendf("\n\n%s", doc_comment);

	if (decl_node.kind == MACRO_DECL && overloads.len() <= 1)
	{
		CallFinderContext call_ctx = {.target_range = target_range,.found_call = null };
		foreach (stmt : sf.ast.statements)
		{
			if (!stmt || stmt.kind == ERROR) continue;
			cursor::visit(stmt, null, {.on_enter = &find_call_callback }, &call_ctx);
			if (call_ctx.found_call) break;
		}

		if (call_ctx.found_call)
		{
			String expansion = macro_expand::expand_macro(project.workspace.ctx, sf, call_ctx.found_call, decl_node.as(MacroDecl)) ?? "";
			String trimmed_expansion = expansion.trim();
			if (trimmed_expansion.len > 0 && trimmed_expansion != "{}" && trimmed_expansion != "{\n}")
			{
				md_buf.appendf("\n\n**Macro Expansion:**\n```c3\n%s\n```", expansion);
			}
		}
	}

	return md_buf.str_view();
}
