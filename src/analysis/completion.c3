module lsp::analysis::completion;
import analyzer::core, analyzer::cursor, analyzer::lexer, analyzer::parser, analyzer::sema, std::collections, std::sort, lsp, uri;

enum ScopeKind
{
	NONE,
	IMPORT,
	GLOBAL,
	PARAMETER,
	CONTAINER,
	ENUM,
	EXECUTION,
	EXPRESSION,
	TYPE_ASSIGNMENT,
	ATTRIBUTE
}

enum AttributeTargetKind : char
{
	NONE,
	ANY,
	FUNCTION,
	TYPE,
	VARIABLE,
	FIELD,
	ENUM,
	ENUM_MEMBER,
	MODULE,
	IMPORT,
	PARAMETER,
	CALL,
	ATTRDEF,
	SWITCH,
	VECTOR_TYPE,
	FAULT,
	CONTRACT
}

enum LspAccessKind
{
	NONE,
	INSTANCE,
	STATIC
}

struct Context
{
	Uri uri;
	LspPosition position;
	<* `position` as an analyzer location. *>
	Location loc;
	<* What is completed: the start of the typed word, else the end of the token before the cursor, where a
	   missing expression is. *>
	Location at;
	<* Number of tokens before the word typed: the one before it is `tokens[before - 1]`. *>
	sz before;
	sz offset;
	LspWorkspace* ws;
	SourceFile* sf;
	Allocator allocator;
	String prefix;
	ScopeKind scope;
	AttributeTargetKind attr_target;
	LspAccessKind access;
	String base_identifier;
	<* The expression before the `.` or `::` being completed. *>
	Node* base;
	<* Type whose fields designators at the cursor name, in a designated initializer. *>
	Type* designated_type;
	Type* expected_type;
	String caller_mod;
	bool is_designated_initializer;
	bool designated_has_dot;
	NullableNode switch_node;
	bool is_stmt;
}

// ---------------------------------------------------------------------------
// Matching & Common Helpers
// ---------------------------------------------------------------------------

<*
 Replaces the typed prefix with `text`; needed where the client does not count the prefix's sigil as part of the word.
 @param [&in] ctx
*>
fn TextEdit* replace_typed(Context* ctx, String text) @local
{
	LspPosition start = { .line = ctx.position.line, .character = ctx.position.character - ctx.prefix.len };
	return alloc::new(tmem, TextEdit, { .range = { .start = start, .end = ctx.position }, .newText = text });
}

fn bool fuzzy_match(String target, String prefix)
{
	if (prefix.len == 0) return true;
	if (prefix.starts_with("@")) prefix = prefix[1..];
	if (target.starts_with("@")) target = target[1..];
	if (prefix.len == 0) return true;
	if (target.len < prefix.len) return false;

	if (target.starts_with(prefix)) return true;

	sz pi = 0;
	sz ti = 0;
	while (ti < target.len && pi < prefix.len)
	{
		char tc = target[ti].to_lower();
		char pc = prefix[pi].to_lower();
		if (tc == pc)
		{
			pi++;
		}
		ti++;
	}

	return pi == prefix.len;
}

<*
 @param [&in] ctx
*>
fn bool has_lparen_ahead(Context* ctx) @local
{
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	sz next = utils::tokens_before(ctx.sf, ctx.offset);
	if (next > 0 && utils::token_offset(ctx.sf.content, tokens[next - 1]) + tokens[next - 1].value().len > ctx.offset) return false;
	return next < tokens.len && tokens[next].kind == LPAREN;
}

<*
 Whether the completed word directly follows `=>`, so it starts an expression body.
 @param [&in] ctx
*>
fn bool follows_arrow(Context* ctx) @local => ctx.before && ctx.sf.lexer.tokens[ctx.before - 1].kind == IMPLIES;

fn void append_snippet_text(DString* out, String text) @local
{
	foreach (character : text)
	{
		if (character == '$' || character == '}' || character == '\\') out.append_char('\\');
		out.append_char(character);
	}
}

<*
 A required parameter of a call; `named` when it must be passed by name.
*>
struct CallParam
{
	String name;
	bool named;
}

<*
 Appends `params` to `out` as numbered snippet placeholders separated by
 commas, a named one as `name: ${n:name}`. Returns how many it appended.
*>
fn int append_placeholders(DString* out, CallParam[] params) @local
{
	foreach (idx, param : params)
	{
		if (idx) out.append(", ");
		if (param.named) out.appendf("%s: ", param.name);
		out.appendf("${%d:", idx + 1);
		append_snippet_text(out, param.name);
		out.append_char('}');
	}
	return (int)params.len;
}

<*
 Call text for a function or macro: required parameters become placeholders,
 body parameters keep their declared names, which are valid as written, and a
 trailing body gets a block holding the cursor.
 Parameters with defaults and variadic parameters are left out, so required
 parameters after a left-out one are named.
 @param [&in] ctx
 @param [&inout] format
*>
fn String call_insert_text(Context* ctx, String name, NodeArray params, bool is_method, NullableNode body_params, bool is_void, InsertTextFormat* format) @local
{
	*format = PLAIN_TEXT;
	if (has_lparen_ahead(ctx)) return name;

	DString out;
	out.tinit();
	out.append(name);
	out.append_char('(');
	List{CallParam} required;
	required.tinit();
	bool skipped = false;
	foreach (idx, param : params)
	{
		if (idx == 0 && is_method) continue;
		if (!param || param.kind != VAR_DECL) continue;
		VarDecl* vd = param.as(VarDecl);
		Ident*? param_name = vd.name.get();
		if (catch param_name) continue;
		if (vd.var_flags.is_variadic || vd.var_flags.is_macro_optional_ellipsis) continue;
		if (@ok(vd.init_expr.get()))
		{
			skipped = true;
			continue;
		}
		required.push({ param_name.text, skipped });
	}
	int placeholders = append_placeholders(&out, required.array_view());

	if (try body_node = body_params.get())
	{
		BodyParamDecl* body = body_node.as(BodyParamDecl);
		bool has_body_names;
		foreach (param : body.params)
		{
			if (!param || param.kind != VAR_DECL) continue;
			Ident*? param_name = param.as(VarDecl).name.get();
			if (catch param_name) continue;
			out.append(has_body_names ? ", " : "; ");
			has_body_names = true;
			append_snippet_text(&out, param_name.text);
		}
		out.append(")\n{\n\t$0\n}");
		if (ctx.is_stmt && !follows_arrow(ctx)) out.append_char(';');
		*format = SNIPPET;
		return out.str_view();
	}

	out.append_char(')');
	if (is_void && ctx.is_stmt) out.append_char(';');
	if (placeholders) *format = SNIPPET;
	return out.str_view();
}

<*
 The type a use of the symbol has, matched against the expected type.
 @param [&in] ctx
 @param [&in] node
*>
fn Type* value_type(Context* ctx, Node* node) @local
{
	AnalyzerContext* actx = ctx.ws.ctx;
	switch (node.kind)
	{
		case FN_DECL:
			return query::resolve_in_place(actx, node.as(FnDecl).ret_type);
		case MACRO_DECL:
			return query::resolve_in_place(actx, node.as(MacroDecl).ret_type.get() ?? null);
		case INTERFACE_DECL:
		case STRUCT_DECL:
		case ENUM_DECL:
			return query::type_of_decl(actx, node);
		case FAULT_DECL:
			return actx.lookup.builtin(FAULT);
		case VAR_DECL:
			return query::resolve_in_place(actx, node.as(VarDecl).type.get() ?? null);
		default:
			return null;
	}
}

<*
 Leading part of a symbol's `sortText`.
 @param [&in] ctx
*>
fn String rank_prefix(Context* ctx, String symbol_name, Type* node_type) @local
{
	if (ctx.expected_type && node_type && same_kind_of_value(ctx, node_type, ctx.expected_type)) return "0001";
	if (ctx.prefix.len > 0 && symbol_name.starts_with(ctx.prefix)) return "0002";
	if (ctx.prefix.len > 0) return "0008";
	return "0010";
}

<*
 Whether values of `first` fit where `second` is expected for ranking: both are built on the same type, as `Foo*`
 and `Foo`, or `List{int}` and `List{String}`.
 @param [&in] ctx
 @param [&in] first
 @param [&in] second
*>
fn bool same_kind_of_value(Context* ctx, Type* first, Type* second) @local
{
	AnalyzerContext* actx = ctx.ws.ctx;
	Type* ca = query::canonical(actx, first);
	Type* cb = query::canonical(actx, second);
	return ca && cb && ca.root().generic_base() == cb.root().generic_base();
}

fn void add_symbol_completion(
	Context* ctx,
	List{CompletionItem}* items,
	String symbol_name,
	Node* node,
	String base_identifier,
	String prefix = "",
	String qualifier = "",
	bool member_of_type = false
)
{
	if (!node) return;

	// An alias of a function or variable completes like what it names.
	Node* named = query::aliased_declaration(ctx.ws.ctx, node);
	CompletionItemKind item_kind = analysis::to_completion_kind(named);
	String insert_text = symbol_name;

	bool replaces_typed_at = qualifier.len > 0 && prefix.starts_with("@");
	if (qualifier.len > 0)
	{
		insert_text = string::tformat("%s%s", qualifier, symbol_name);
	}
	else if (prefix.starts_with("@"))
	{
		insert_text = symbol_name.strip_prefix("@");
	}

	InsertTextFormat format = PLAIN_TEXT;
	Type* node_type = value_type(ctx, named);
	bool returns_void = node_type && node_type.kind == TYPE_VOID;

	switch (named.kind)
	{
		case FN_DECL:
			FnDecl* fd = named.as(FnDecl);
			insert_text = call_insert_text(ctx, insert_text, fd.params, @ok(fd.associated_type.get()), {}, returns_void, &format);
		case MACRO_DECL:
			MacroDecl* md = named.as(MacroDecl);
			insert_text = call_insert_text(ctx, insert_text, md.params, @ok(md.associated_type.get()), md.body_params, !@ok(md.ret_type.get()) || returns_void, &format);
		default:
			break;
	}

	String filter_text = symbol_name.strip_prefix("@");
	TextEdit* text_edit = null;
	if (replaces_typed_at)
	{
		// The client leaves the typed `@` in place, so the module path can only go before it by replacing it.
		text_edit = replace_typed(ctx, insert_text);
		filter_text = symbol_name;
	}

	items.push(
	{
		.label = symbol_name,
		.kind = item_kind,
		.detail = declaration::signature(ctx.ws.ctx, node, symbol_name, true),
		.insertText = insert_text,
		.insertTextFormat = format,
		.filterText = filter_text,
		.sortText = string::tformat("%s%s_%s", rank_prefix(ctx, symbol_name, node_type), query::is_module_visible_at(ctx.ws.ctx, ctx.sf, ctx.loc, base_identifier) ? "" : "z", symbol_name),
		.data = member_of_type ? decl_data(ctx, node) : base_identifier.len ? string::tformat("symbol:%s:%s", base_identifier, symbol_name) : string::tformat("symbol:%s", symbol_name),
		.textEdit = text_edit
	}
	);
}

<*
 Whether the cursor follows a `(` that no callee or keyword precedes, which
 opens a cast or a group: types rank first there, values still fit.
 @param [&in] ctx
*>
fn bool may_open_cast(Context* ctx) @local
{
	// A `(` that no callee, `)` or `]` precedes opens a cast or a group.
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	if (!ctx.before || tokens[ctx.before - 1].kind != LPAREN) return false;
	if (ctx.before < 2) return true;
	TokenKind kind = tokens[ctx.before - 2].kind;
	return !kind.is_identifier() && !kind.is_base_type() && kind != RPAREN && kind != RBRACKET;
}

<*
 @param [&in] ctx
*>
fn bool is_type_position(Context* ctx)
{
	if (ctx.scope == CONTAINER) return true;
	Node*? node = query::node_at(ctx.sf, ctx.at);
	if (catch node) return false;
	List{Node*} stack = query::ancestors_of(ctx.sf, node);
	Node* slot = stack[^1];
	switch (slot.kind)
	{
		case FN_DECL:
		case MACRO_DECL:
			// Inside its empty parameter list, where the first parameter's type goes.
			Ident*? name = cursor::decl_name(slot);
			if (catch name) return false;
			if (try body = slot.fn_body().get() && !ctx.at.before(body.range.start)) return false;
			return name.range.end.before(ctx.at);
		case VAR_DECL:
			// An untyped parameter of a function is its type being written: `fn void f(in`.
			VarDecl* param = slot.as(VarDecl);
			return param.var_kind == VAR_PARAM && !@ok(param.type.get()) && stack.len() >= 2 && stack[^2].kind == FN_DECL;
		default:
			break;
	}
	if (stack.len() < 2) return false;
	Node* parent = stack[^2];
	switch (parent.kind)
	{
		case FN_DECL: return parent.as(FnDecl).ret_type == slot;
		case MACRO_DECL: return parent.as(MacroDecl).ret_type.is(slot);
		case VAR_DECL: return parent.as(VarDecl).type.is(slot);
		case TYPEDEF_DECL: return parent.as(TypedefDecl).base_type.is(slot);
		case ALIAS_DECL: return parent.as(AliasDecl).alias_kind == TYPE_ALIAS && parent.as(AliasDecl).target.is(slot);
		case ENUM_DECL: return parent.as(EnumDecl).backing_type.is(slot);
		case TYPE_EXPR:
		case GENERIC_DECL:
			return true;
		default:
			return false;
	}
}

// ---------------------------------------------------------------------------
// Candidate Providers
// ---------------------------------------------------------------------------

fn bool is_matching_target(AttributeTargetMask mask, AttributeTargetKind target)
{
	switch (target)
	{
		case ANY:
		case ATTRDEF:
			return true;
		case FUNCTION:
			return mask.is_function;
		case TYPE:
			return mask.is_type;
		case VARIABLE:
			return mask.is_variable;
		case FIELD:
			return mask.is_field;
		case ENUM:
			return mask.is_enum;
		case ENUM_MEMBER:
			return mask.is_enum_member;
		case MODULE:
			return mask.is_module;
		case IMPORT:
			return mask.is_import;
		case PARAMETER:
			return mask.is_parameter;
		case CALL:
			return mask.is_call;
		case SWITCH:
			return mask.is_switch;
		case VECTOR_TYPE:
			return mask.is_vector_type;
		case FAULT:
			return mask.is_fault;
		default:
			return false;
	}
}

fn void provide_keywords(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.access != NONE) return;

	foreach (kw : Keyword::values)
	{
		switch (ctx.scope)
		{
			case GLOBAL:
				if (!kw.flags.is_top_level) continue;
			case CONTAINER:
				if (!kw.flags.is_container) continue;
			case EXECUTION:
				if (!kw.flags.is_statement && !kw.flags.is_expression) continue;
			case EXPRESSION:
			case TYPE_ASSIGNMENT:
				if (!kw.flags.is_expression) continue;
			default:
				break;
		}
		bool compile_time = kw.name[0] == '$';
		if (compile_time != ctx.prefix.starts_with("$")) continue;
		if (!fuzzy_match(kw.name, ctx.prefix)) continue;
		items.push(
		{
			.label = kw.name,
			.kind = KEYWORD,
			.detail = "Keyword",
			.insertText = kw.snippet ?: kw.name,
			.insertTextFormat = kw.snippet.len ? SNIPPET : PLAIN_TEXT,
			.filterText = kw.name,
			.sortText = string::tformat("0010_%s", kw.name)
		}
		);
	}
}

<*
 Labels of the statements enclosing `loc` that `jump` can name.
 @param [&in] ctx
*>
fn void provide_labels(Context* ctx, List{CompletionItem}* items, Location loc, TokenKind jump) @local
{
	foreach (idx, stmt : query::enclosing_labeled(ctx.sf, loc))
	{
		Ident*? label = query::label_of(stmt);
		if (catch label) continue;
		String name = label.text;
		if (!fuzzy_match(name, ctx.prefix)) continue;
		switch (jump)
		{
			case CONTINUE:
				if (stmt.kind != FOR_STMT && stmt.kind != FOREACH_STMT && stmt.kind != WHILE_STMT && stmt.kind != DO_WHILE_STMT) continue;
			case NEXTCASE:
				if (stmt.kind == SWITCH_STMT) break;
				Node* cond = stmt.kind == IF_STMT ? stmt.as(IfStmt).condition : null;
				if (!cond || cond.kind != COND_EXPR) continue;
				NodeArray exprs = cond.as(CondExpr).exprs;
				if (!exprs.len || exprs[^1].kind != CATCH_EXPR) continue;
			default:
				break;
		}
		items.push(
		{
			.label = name,
			.kind = REFERENCE,
			.detail = declaration::text(ctx.ws.ctx, stmt, true),
			.insertText = jump == NEXTCASE ? string::tformat("%s: ", name) : name,
			.filterText = name,
			.sortText = string::tformat("0000_%04d", idx)
		}
		);
	}
}

fn void provide_builtin_types(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.access != NONE) return;

	String sort_prefix = is_type_position(ctx) || may_open_cast(ctx) ? "0001" : "0020";

	foreach (pt : PrimitiveType::values)
	{
		if (fuzzy_match(pt.name, ctx.prefix))
		{
			bool compile_time = pt.kind == COMPILE_TIME;
			items.push(
			{
				.label = pt.name,
				.kind = CLASS,
				.detail = compile_time ? "compile-time type" : "built-in type",
				.documentation = {
					.kind = MARKDOWN,
					.value = pt.doc
				},
				.insertText = pt.name,
				.filterText = pt.name,
				.sortText = string::tformat("%s%s_%s", sort_prefix, compile_time ? "z" : "", pt.name),
				.data = "property"
			}
			);
		}
	}

	if (fuzzy_match("String", ctx.prefix))
	{
		items.push(
		{
			.label = "String",
			.kind = CLASS,
			.detail = "built-in type",
			.insertText = "String",
			.filterText = "String",
			.sortText = string::tformat("%s_String", sort_prefix),
			.data = "property"
		}
		);
	}
}

fn void provide_builtin_attributes_for_target(Context* ctx, List{CompletionItem}* items, AttributeTargetKind target)
{
	String sort_prefix = "0001";

	// c3c deprecates `@if` on top-level declarations that are not generic.
	bool if_allowed = target == FIELD || target == ENUM_MEMBER || target == FAULT;
	if (!if_allowed && target != MODULE)
	{
		if (try top = query::enclosing_top_level(ctx.sf, ctx.loc))
		{
			if (top.fn_body().contains(ctx.loc))
			{
				if_allowed = target == VARIABLE;
			}
			else if (top.kind == INTERFACE_DECL)
			{
				if_allowed = target == FUNCTION;
			}
			else
			{
				if_allowed = query::is_generic_decl(ctx.ws.ctx, top);
				if (try receiver = query::receiver_type_expr(top) && try type = query::named_type_decl(ctx.ws.ctx, ctx.sf, receiver))
				{
					if_allowed = if_allowed || query::is_generic_decl(ctx.ws.ctx, type);
				}
			}
		}
	}

	foreach (attr : AttributeKind::values)
	{
		if (attr == AttributeKind.NONE) continue;
		if (!is_matching_target(attr.targets, target)) continue;
		if (attr == IF && !if_allowed) continue;
		if (!fuzzy_match(attr.str, ctx.prefix)) continue;

		String bare = attr.str[1..];
		String ins = ctx.prefix.starts_with("@") ? bare : attr.str;
		items.push(
		{
			.label = attr.str,
			.kind = KEYWORD,
			.detail = "built-in attribute",
			.documentation = {
				.kind = MARKDOWN,
				.value = attr.doc
			},
			.insertText = ins,
			.filterText = bare,
			.sortText = string::tformat("%s_%s", sort_prefix, attr.str),
			.data = "property"
		}
		);
	}
}

<*
 The contract tags c3c accepts before the declaration that follows the contract.
 @param [&in] ctx
*>
fn void provide_contract_tags(Context* ctx, List{CompletionItem}* items) @local
{
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	sz end = utils::tokens_before(ctx.sf, ctx.offset);
	sz start = end - 1;
	while (start > 0 && tokens[start].kind != DOCS_START) start--;
	while (end < tokens.len && tokens[end].kind != DOCS_END && tokens[end].kind != EOF) end++;
	sz decl = end + 1;
	if (decl < tokens.len && tokens[decl].kind == EXTERN) decl++;
	TokenKind kind = decl < tokens.len && tokens[end].kind == DOCS_END ? tokens[decl].kind : EOF;
	bool generic = decl + 2 < tokens.len && tokens[decl + 2].kind == LESS;
	if (kind == MODULE)
	{
		for (sz idx = decl; idx < tokens.len && tokens[idx].kind != EOS && !generic; idx++)
		{
			generic = tokens[idx].kind == LESS;
		}
	}
	// A member, enum value or fault: the contract is inside its declaration.
	bool element;
	if (try top = query::enclosing_top_level(ctx.sf, ctx.loc) && top.range.start.before(tokens[start].start))
	{
		element = top.kind == STRUCT_DECL || top.kind == ENUM_DECL || top.kind == FAULTDEF_DECL;
	}

	// Functions and macros take every tag, and so does a contract not yet closed.
	bool all = kind == FN || kind == MACRO || kind == EOF;
	bool require = generic;
	bool returns = element || (!generic && (kind == MODULE || kind == ALIAS));
	bool deprecated = element || (kind != MODULE && (!generic || kind != ALIAS));
	foreach (tag : DocTag::values)
	{
		switch (tag)
		{
			case REQUIRE: if (!all && !require) continue;
			case RETURN: if (!all && !returns) continue;
			case DEPRECATED: if (!all && !deprecated) continue;
			default: if (!all) continue;
		}
		String label = string::tformat("@%s", tag.name);
		if (!fuzzy_match(label, ctx.prefix)) continue;
		items.push({
			.label = label,
			.kind = KEYWORD,
			.detail = "contract tag",
			.documentation = { .kind = MARKDOWN, .value = string::tformat("```c3\n%s\n```\n\n%s", tag.syntax, tag.doc) },
			.insertText = ctx.prefix.starts_with("@") ? tag.name : label,
			.filterText = tag.name,
		});
	}
}

<*
 @param [&in] ctx
*>
fn void provide_attrmacros(Context* ctx, List{CompletionItem}* items)
{

	String sort_prefix = "0002";

	ctx.ws.ctx.registry.attrmacros.@each(; qname, attr_info)
	{
		if (!attr_info || !attr_info.node) return;
		AttrdefDecl* ad = attr_info.node.as(AttrdefDecl);
		String aname = ad.name.text();
		if (aname.len == 0) return;

		if (query::is_symbol_accessible_at(ctx.ws.ctx, ctx.sf, ctx.loc, attr_info.node, attr_info.mod))
		{
			if (fuzzy_match(aname, ctx.prefix))
			{
				String bare = aname.strip_prefix("@");
				String ins = ctx.prefix.starts_with("@") ? bare : aname;
				items.push(
				{
					.label = aname,
					.kind = KEYWORD,
					.detail = declaration::signature(ctx.ws.ctx, attr_info.node, aname, true),
					.documentation = {
						.kind = MARKDOWN,
						.value = declaration::docs(attr_info.node)
					},
					.insertText = ins,
					.filterText = bare,
					.sortText = string::tformat("%s_%s", sort_prefix, aname),
					.data = string::tformat("symbol:%s:%s", attr_info.mod, aname)
				}
				);
			}
		}
	};
}

<*
 @param [&in] ctx
*>
fn void provide_module_paths(Context* ctx, List{CompletionItem}* items)
{
	// The module names, each followed by `::`, before the typed word.
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	sz tok_idx = utils::tokens_before(ctx.sf, ctx.offset - ctx.prefix.len);
	// `std:` completes nothing.
	if (tok_idx && tokens[tok_idx - 1].kind == COLON) return;
	List{String} segments;
	segments.tinit();
	while (tok_idx >= 2 && tokens[tok_idx - 1].kind == SCOPE && tokens[tok_idx - 2].kind == IDENT)
	{
		segments.insert_at(0, tokens[tok_idx - 2].value());
		tok_idx -= 2;
	}
	String base_path = string::join(tmem, segments.array_view(), "::");
	String filter_prefix = ctx.prefix;

	HashSet{String} seen_labels;
	seen_labels.tinit();

	ctx.ws.ctx.modules.@each(; mod_name, mod)
	{
		if (mod_name.len == 0) return;

		String doc_text = "";
		if (mod && mod.module_decls.len() > 0)
		{
			doc_text = cursor::docs(mod.module_decls.get(0));
		}

		if (base_path.len == 0)
		{
			if (filter_prefix.len == 0 || mod_name.starts_with(filter_prefix))
			{
				if (seen_labels.add(mod_name))
				{
					items.push(
					{
						.label = mod_name,
						.kind = MODULE,
						.detail = "module",
						.documentation = {
							.kind = MARKDOWN,
							.value = doc_text.len > 0 ? doc_text.trim().treplace("\"", "") : ""
						},
						.insertText = mod_name,
						.filterText = mod_name,
						.sortText = string::tformat("0009_%s", mod_name),
						.data = string::tformat("module:%s", mod_name)
					}
					);
				}
			}
		}
		else
		{
			String prefix_match = string::tformat("%s::", base_path);
			if (mod_name.starts_with(prefix_match))
			{
				String remaining = mod_name[prefix_match.len..];
				String segment = remaining;
				if (try next_colon = remaining.index_of("::"))
				{
					segment = remaining[:next_colon];
				}

				if (filter_prefix.len == 0 || segment.starts_with(filter_prefix))
				{
					if (seen_labels.add(segment))
					{
						String full_mod_name = string::tformat("%s::%s", base_path, segment);
						items.push(
						{
							.label = segment,
							.kind = MODULE,
							.detail = string::tformat("module %s", full_mod_name),
							.documentation = {
								.kind = MARKDOWN,
								.value = doc_text.len > 0 ? doc_text.trim().treplace("\"", "") : ""
							},
							.insertText = segment,
							.filterText = segment,
							.sortText = string::tformat("0001_%s", segment),
							.data = string::tformat("module:%s", full_mod_name)
						}
						);
					}
				}
			}
		}
	};
}

<*
 Generic parameters in scope at the cursor.
 @param [&in] ctx
*>
fn void provide_generic_params(Context* ctx, List{CompletionItem}* items) @local
{
	if (ctx.access != NONE) return;
	foreach (param : query::generic_params_at(ctx.ws.ctx, ctx.sf, ctx.loc))
	{
		String name = query::generic_param_name(param);
		if (!name.len || !fuzzy_match(name, ctx.prefix)) continue;
		items.push({
			.label = name,
			.kind = TYPEPARAMETER,
			.detail = "generic parameter",
			.insertText = name,
			.filterText = name,
			.sortText = string::tformat("0001_%s", name)
		});
	}
}

<*
 @param [&in] ctx
*>
fn void provide_locals(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.access != NONE) return;
	Node*? enclosing = query::enclosing_top_level(ctx.sf, ctx.loc);
	if (catch enclosing) return;
	HashSet{String} seen;
	seen.tinit();
	foreach (binding : query::locals_in_scope(enclosing, ctx.at))
	{
		String name = binding.name();
		if (!name.len || !fuzzy_match(name, ctx.prefix) || !seen.add(name)) continue;
		// A written type shows as written, `char[lengthof(ARR)]`; the inferred one as the analyzer spells it.
		Type* value = binding.type(ctx.ws.ctx, ctx.sf);
		String type = @ok(binding.type_node()) ? declaration::node_text(ctx.ws.ctx, binding.type_node()!!) : query::type_name(value);
		type = type ?: "var";
		String sort_prefix = "0001";
		if (ctx.expected_type) sort_prefix = query::same_type(ctx.ws.ctx, value, ctx.expected_type) ? "0000" : "0003";
		items.push({
			.label = name,
			.kind = VARIABLE,
			.detail = type,
			.insertText = name,
			.filterText = name,
			.sortText = string::tformat("%s_%s", sort_prefix, name),
			.data = string::tformat("local:%s", name)
		});
	}
}

<*
 @param [&in] ctx
*>
fn void provide_named_args(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.offset == 0) return;

	CallSite? site = query::call_site_at(ctx.sf, ctx.at);
	if (catch site) return;
	CallTarget target = query::call_target(ctx.ws.ctx, ctx.sf, site.call);
	NodeArray params = target.params;
	if (params.len == 0) return;

	sz start_idx = target.first_param;

	// The arguments before the one completed: `name: value` ones name their parameter.
	sz positional_count = 0;
	List{String} used_names;
	used_names.tinit();
	foreach (idx, arg : site.call.args)
	{
		if (idx >= site.argument) break;
		if (arg && arg.kind == NAMED_ARG_EXPR)
		{
			used_names.push(arg.as(NamedArgExpr).name.text.strip_prefix("#").strip_prefix("$"));
		}
		else
		{
			positional_count++;
		}
	}

	for (sz idx = start_idx; idx < params.len; idx++)
	{
		sz param_pos_idx = idx - start_idx;
		if (param_pos_idx < positional_count) continue;

		Node* param = params[idx];
		if (!param || param.kind != VAR_DECL) continue;
		VarDecl* vd = param.as(VarDecl);
		String raw_name = vd.name.text();
		if (raw_name.len == 0 || vd.var_flags.is_variadic) continue;

		String pname = raw_name.strip_prefix("#").strip_prefix("$");

		bool already_used = false;
		foreach (used : used_names)
		{
			if (used == pname)
			{
				already_used = true;
				break;
			}
		}
		if (already_used) continue;

		if (fuzzy_match(pname, ctx.prefix))
		{
			String ptype = declaration::type_text(ctx.ws.ctx, vd.type) ?: "any";
			String sort_prefix = (param_pos_idx == site.argument) ? "0002" : "0004";
			items.push(
			{
				.label = string::tformat("%s:", pname),
				.kind = FIELD,
				.detail = string::tformat("%s %s:", ptype, pname),
				.insertText = string::tformat("%s: ", pname),
				.filterText = pname,
				.sortText = string::tformat("%s_%s", sort_prefix, pname),
				.data = "property"
			}
			);
		}
	}
}

<*
 Path prefix a function, macro, global or fault declared in `decl_mod` needs at the
 completion site: none in its own module or when `@builtin`, else its last module
 segment, as c3c suggests.
*>
fn String module_qualifier(Context* ctx, Node* node, String decl_mod) @local
{
	if (decl_mod.len == 0 || decl_mod == ctx.caller_mod) return "";
	if (cursor::has_attribute(node, BUILTIN, null)) return "";
	sz start = (decl_mod.rindex_of("::") ?? -2) + 2;
	return string::tformat("%s::", decl_mod[start..]);
}

<*
 Visible modules by their last path segment, the shortest qualifier.
 @param [&in] ctx
*>
fn void provide_modules(Context* ctx, List{CompletionItem}* items) @local
{
	if (ctx.access != NONE) return;
	HashSet{String} seen;
	seen.tinit();
	foreach (name : query::visible_modules(ctx.ws.ctx, ctx.sf, ctx.loc))
	{
		String segment = name[(name.rindex_of("::") ?? -2) + 2..];
		if (!fuzzy_match(segment, ctx.prefix) || !seen.add(segment)) continue;
		items.push({
			.label = segment,
			.kind = MODULE,
			.detail = name,
			.insertText = segment,
			.filterText = segment,
			.sortText = string::tformat("0009_%s", segment),
			.data = string::tformat("module:%s", name)
		});
	}
}

<*
 After `base::`, the next path segment of each visible module whose path
 holds `base` as whole segments: `lib::|` offers `mathx` of `lib::mathx`.
 @param [&in] ctx
*>
fn void provide_submodules(Context* ctx, List{CompletionItem}* items, String base) @local
{
	if (base.len == 0) return;
	HashSet{String} seen;
	seen.tinit();
	String key = string::tformat("::%s::", base);
	foreach (name : query::visible_modules(ctx.ws.ctx, ctx.sf, ctx.loc))
	{
		// Delimited on both sides so that `key` matches whole segments only.
		String path = string::tformat("::%s::", name);
		sz at = path.index_of(key) ?? -1;
		if (at < 0) continue;
		String rest = path[at + key.len..];
		if (rest.len == 0) continue;
		String segment = rest[:rest.index_of("::") ?? rest.len];
		if (!fuzzy_match(segment, ctx.prefix) || !seen.add(segment)) continue;
		items.push({
			.label = segment,
			.kind = MODULE,
			.detail = path[2 : at + key.len + segment.len - 2],
			.insertText = segment,
			.filterText = segment,
			.sortText = string::tformat("0009_%s", segment),
			.data = string::tformat("module:%s", name)
		});
	}
}

struct GlobalMatch @local
{
	String name;
	Node* node;
	String mod;
	String qualifier_mod;
	String rank;
	bool hidden;
	bool is_type;
}

<*
 @param [&in] ctx
 @param [&inout] matches
 @param qualifier_mod : "Module the inserted name is qualified with; empty for none"
 @param is_type : "Whether `node` declares a type, whose qualifier `add_best_matches` decides"
 @require mod.len > 0 : "The tie-break in `ranked_match_before` assumes `data` has a module"
*>
fn void add_global_match(Context* ctx, List{GlobalMatch}* matches, String name, Node* node, String mod, String qualifier_mod = "", bool is_type = false) @local
{
	matches.push({
		.name = name,
		.node = node,
		.mod = mod,
		.qualifier_mod = qualifier_mod,
		.is_type = is_type,
		.rank = rank_prefix(ctx, name, ctx.expected_type ? value_type(ctx, query::aliased_declaration(ctx.ws.ctx, node)) : null),
		.hidden = !query::is_module_visible_at(ctx.ws.ctx, ctx.sf, ctx.loc, mod),
	});
}

<*
 Same order as `ranked_before` on the items the matches become.
 @param [&in] first
 @param [&in] second
*>
fn int ranked_match_before(GlobalMatch* first, GlobalMatch* second) @local
{
	int order = first.rank.compare_to(second.rank);
	if (order) return order;
	if (first.hidden != second.hidden) return first.hidden ? 1 : -1;
	order = first.name.compare_to(second.name);
	if (order) return order;
	// Same order as comparing their `data` strings, e.g. "symbol:std::io:printn": module, `:`, name.
	sz first_len = first.mod.len + 1 + first.name.len;
	sz second_len = second.mod.len + 1 + second.name.len;
	for (sz idx = 0; idx < first_len && idx < second_len; idx++)
	{
		char ca = idx < first.mod.len ? first.mod[idx] : idx == first.mod.len ? ':' : first.name[idx - first.mod.len - 1];
		char cb = idx < second.mod.len ? second.mod[idx] : idx == second.mod.len ? ':' : second.name[idx - second.mod.len - 1];
		if (ca != cb) return ca < cb ? -1 : 1;
	}
	return first_len < second_len ? -1 : (int)(first_len > second_len);
}

<*
 Global matches of one completion request. `offered` holds the names already
 offered, e.g. locals, which hide globals of that name; `seen` the keys
 matched, by module and name, since `a::init` and `b::init` are different items.
*>
struct GlobalMatches @local
{
	List{GlobalMatch} list;
	HashSet{String} offered;
	HashSet{String} seen;
}

fn void GlobalMatches.init(&self, List{CompletionItem}* items)
{
	self.list.tinit();
	self.offered.tinit();
	foreach (item : *items) self.offered.add(item.label);
	self.seen.tinit();
}

<*
 Adds `node`, declared in `mod` and checked for access as declared in
 `access_mod`, when its `name` matches what is typed, isn't offered yet, can be
 used at the cursor and its `#key` isn't seen yet; `#key` is evaluated only then.
*>
macro void GlobalMatches.@add(&self, Context* ctx, String name, Node* node, String access_mod, #key, String mod, String qualifier_mod = "", bool is_type = false)
{
	if (!name.len || !fuzzy_match(name, ctx.prefix) || self.offered.contains(name)) return;
	if (!query::is_symbol_accessible_at(ctx.ws.ctx, ctx.sf, ctx.loc, node, access_mod) || !self.seen.add(#key)) return;
	add_global_match(ctx, &self.list, name, node, mod, qualifier_mod, is_type);
}

<*
 Matches the functions or macros, `$Decl`s, of the registry table `map`, other
 than methods. Entries sharing a qualified name are chained, e.g. a function
 and a method of the same name.
*>
macro void GlobalMatches.@add_callables(&self, Context* ctx, map, NodeKind kind, $Decl)
{
	map.@each(; qname, head)
	{
		for (var info = head; info; info = info.next)
		{
			if (!info.node || info.node.kind != kind) continue;
			$Decl* decl = info.node.as($Decl);
			if (@ok(decl.associated_type.get())) continue;
			self.@add(ctx, decl.name.text(), info.node, info.mod, qname, info.mod, info.mod);
		}
	};
}

<*
 Matches the registry's types, and, unless `types_only`, its other aliases.
 Other modules must write an aliased function or variable as `module::name`.
 @param [&in] ctx
*>
fn void GlobalMatches.add_types(&self, Context* ctx, bool types_only)
{
	ctx.ws.ctx.registry.types.@each(; qname, head)
	{
		for (DeclInfo* ty_info = head; ty_info; ty_info = ty_info.next)
		{
			Node* node = ty_info.node;
			if (!node) continue;
			// The registry keeps every alias with the types.
			AliasDeclKind alias_kind = node.kind == ALIAS_DECL ? node.as(AliasDecl).alias_kind : TYPE_ALIAS;
			if (types_only && alias_kind != TYPE_ALIAS) continue;
			self.@add(ctx, cursor::spelling(node, tmem), node, ty_info.mod, qname, ty_info.mod, alias_kind == IDENT_ALIAS ? ty_info.mod : "", alias_kind == TYPE_ALIAS);
		}
	};
}

<*
 @param [&in] ctx
*>
fn void provide_global(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.access != NONE) return;

	GlobalMatches matches;
	matches.init(items);

	Registry* reg = &ctx.ws.ctx.registry;
	matches.@add_callables(ctx, reg.functions, FN_DECL, FnDecl);
	matches.add_types(ctx, false);
	matches.@add_callables(ctx, reg.macros, MACRO_DECL, MacroDecl);

	ctx.ws.ctx.files.@each(; file_path, sf)
	{
		if (sf)
		{
			foreach (stmt : sf.ast.statements)
			{
				if (stmt)
				{
					switch (stmt.kind)
					{
						// Functions, macros and types were already matched in the registry loops above; attribute definitions are not offered here.
						case FN_DECL:
						case MACRO_DECL:
						case STRUCT_DECL:
						case ENUM_DECL:
						case TYPEDEF_DECL:
						case ALIAS_DECL:
						case INTERFACE_DECL:
						case ATTRDEF_DECL:
							continue;
						default:
							break;
					}
					String stmt_mod = query::get_module_name_at_location(sf, stmt.range.start);
					String mod_ident = stmt_mod.len > 0 ? stmt_mod : "global";

					if (stmt.kind == FAULTDEF_DECL)
					{
						FaultdefDecl* fd = stmt.as(FaultdefDecl);
						foreach (fault_node : fd.faults)
						{
							if (!fault_node || fault_node.kind != FAULT_DECL) continue;
							String fname = fault_node.as(FaultDecl).name.text();
							matches.@add(ctx, fname, fault_node, stmt_mod, string::tformat("%s::%s", mod_ident, fname), mod_ident, stmt_mod);
						}
						continue;
					}
					if (stmt.kind == FAULT_DECL)
					{
						String fname = stmt.as(FaultDecl).name.text();
						matches.@add(ctx, fname, stmt, stmt_mod, string::tformat("%s::%s", mod_ident, fname), mod_ident, stmt_mod);
						continue;
					}

					String sname = cursor::spelling(stmt, tmem);
					bool needs_path = stmt.kind == VAR_DECL;
					if (needs_path && sf == ctx.sf && query::in_own_initializer(stmt.as(VarDecl), ctx.loc)) continue;
					matches.@add(ctx, sname, stmt, stmt_mod, needs_path ? string::tformat("%s::%s", mod_ident, sname) : sname, mod_ident, needs_path ? stmt_mod : "");
				}
			}
		}
	};

	add_best_matches(ctx, items, matches.list.array_view());
}

<*
 Whether c3c resolves an unqualified name to `first` rather than to `second`, both
 visible there (sema_first_is_preferred): the caller's own module first, then
 `@builtin`, then outside generic modules, then outside `std::core`. Its
 last rule, `@weak` aliases of the same type, is not modelled.
 @param [&in] first
 @param [&in] ctx
 @param [&in] second
*>
fn bool preferred_over(Context* ctx, GlobalMatch* first, GlobalMatch* second) @local
{
	bool a_own = first.mod == ctx.caller_mod;
	bool b_own = second.mod == ctx.caller_mod;
	if (a_own != b_own) return a_own;
	bool a_builtin = cursor::has_attribute(first.node, BUILTIN, null);
	bool b_builtin = cursor::has_attribute(second.node, BUILTIN, null);
	if (a_builtin && !b_builtin) return true;
	if (query::is_generic_decl(ctx.ws.ctx, second.node) && !query::is_generic_decl(ctx.ws.ctx, first.node)) return true;
	if (second.mod.starts_with("std::core")) return !b_builtin || a_builtin;
	return false;
}

<*
 Builds the items of the best `matches`. A type is written without its module
 path only when c3c would resolve its bare name to it.
*>
fn void add_best_matches(Context* ctx, List{CompletionItem}* items, GlobalMatch[] matches) @local
{
	// The declaration each type name resolves to, kept like c3c's sema_resolve_ambiguity.
	HashMap{String, GlobalMatch*} picked;
	picked.tinit();
	HashSet{String} ambiguous;
	ambiguous.tinit();
	foreach (&match : matches)
	{
		if (!match.is_type || (match.hidden && !cursor::has_attribute(match.node, BUILTIN, null))) continue;
		// A declaration the target does not compile, through `@feat`, is no candidate for c3c either.
		if (!query::feat_enabled(ctx.ws.ctx, ctx.sf, match.node)) continue;
		GlobalMatch*? current = picked.get(match.name);
		if (catch current)
		{
			picked.set(match.name, match);
		}
		else if (preferred_over(ctx, match, current))
		{
			picked.set(match.name, match);
			ambiguous.remove(match.name);
		}
		else if (!preferred_over(ctx, current, match))
		{
			ambiguous.add(match.name);
		}
	}
	foreach (&match : matches)
	{
		if (!match.is_type) continue;
		if ((picked.get(match.name) ?? null) != match || ambiguous.contains(match.name)) match.qualifier_mod = match.mod;
	}
	// Only the best `MAX_ITEMS` can survive the cap in `resolve`; built in rank order, they match what sorting all would give.
	if (matches.len > MAX_ITEMS)
	{
		quicksort(matches, &ranked_match_before);
		matches = matches[:MAX_ITEMS];
	}
	foreach (&match : matches)
	{
		add_symbol_completion(ctx, items, match.name, match.node, match.mod, ctx.prefix, module_qualifier(ctx, match.node, match.qualifier_mod));
	}
}

<*
 @param [&in] ctx
*>
fn void provide_global_types_only(Context* ctx, List{CompletionItem}* items)
{
	if (ctx.access != NONE) return;

	GlobalMatches matches;
	matches.init(items);
	matches.add_types(ctx, true);
	add_best_matches(ctx, items, matches.list.array_view());
}

// ---------------------------------------------------------------------------
// Member Access & Initializers
// ---------------------------------------------------------------------------

<*
 Whether the type access `base` of `ctx.sf` stands where a member reference
 like `Color.hex` is accepted: the initializer of `var $x`, the argument of
 `$reflect` or of an untyped `$` macro parameter.
 @param [&in] ctx
*>
fn bool takes_member_ref(Context* ctx) @local
{
	if (!ctx.base) return false;
	List{Node*} stack = query::ancestors_of(ctx.sf, ctx.base);
	if (stack.len() < 3) return false;
	Node* reference = stack[^2];
	Node* holder = stack[^3];
	switch (holder.kind)
	{
		case VAR_DECL:
			VarDecl* vd = holder.as(VarDecl);
			return vd.init_expr.is(reference) && vd.name.text().starts_with("$") && !@ok(vd.type.get());
		case CT_REFLECT_EXPR:
			return holder.as(CtReflectExpr).inner_expr == reference;
		case CALL_EXPR:
			CallExpr* call = holder.as(CallExpr);
			sz position = array::index_of(call.args, reference) ?? -1;
			if (position < 0) return false;
			CallTarget target = query::call_target(ctx.ws.ctx, ctx.sf, call);
			sz index = position + target.first_param;
			if (index >= target.params.len) return false;
			Node* param = target.params[index];
			if (!param || param.kind != VAR_DECL) return false;
			VarDecl* decl = param.as(VarDecl);
			return decl.name.text().starts_with("$") && !@ok(decl.type.get());
		default:
			return false;
	}
}

<*
 Struct, union or bitstruct whose fields the designators at the cursor
 name, or null.
 @param [&in] ctx
*>
fn Type* designated_struct_at(Context* ctx, SourceFile* sf) @local
{
	Type* type = query::initializer_slot_type(ctx.ws.ctx, sf, ctx.at);
	if (!type) return null;
	if (try type_node = query::decl_of(ctx.ws.ctx, query::canonical(ctx.ws.ctx, type), sf, ctx.loc) && type_node.kind == STRUCT_DECL) return type;
	return null;
}

<*
 Type `name` in scope at the cursor, or else the first workspace symbol of that name.
*>
fn Node*? type_or_symbol(Context* ctx, String name) @local
{
	if (try node = query::find_type_node_in_context(ctx.ws.ctx, ctx.sf, name, ctx.loc)) return node;
	return ctx.ws.find_symbol_by_name(name, ctx.sf);
}

fn void detect_access_context(Context* ctx, SourceFile* sf)
{
	ctx.access = NONE;
	ctx.base_identifier = "";
	ctx.base = null;
	ctx.designated_type = null;
	ctx.is_designated_initializer = false;
	ctx.designated_has_dot = false;

	if (!sf || ctx.offset == 0 || ctx.offset > sf.content.len) return;

	Token[] tokens = sf.lexer.tokens.array_view();
	sz before = utils::tokens_before(sf, ctx.offset - ctx.prefix.len);
	TokenKind previous = before ? tokens[before - 1].kind : EOF;
	switch (previous)
	{
		case SCOPE:
		case DOT:
			ctx.access = previous == SCOPE ? STATIC : INSTANCE;
			if (try base = access_base(ctx, before - 1))
			{
				ctx.base = base;
				// The source before the operator; of a module path, the segments before this `::`.
				sz start = utils::compute_byte_offset(sf.content, base.range.start.line, base.range.start.column);
				sz end = utils::token_offset(sf.content, tokens[before - 1]);
				ctx.base_identifier = sf.content[start:end - start].trim();
				return;
			}
			if (previous == SCOPE) return;
			// A `.` with nothing before it starts a designator; only fields fit there.
			if (Type* struct_type = designated_struct_at(ctx, sf))
			{
				ctx.access = INSTANCE;
				ctx.designated_type = struct_type;
				ctx.is_designated_initializer = true;
				ctx.designated_has_dot = true;
				return;
			}
			ctx.access = NONE;
			TokenKind open = before >= 2 ? tokens[before - 2].kind : EOF;
			if (open == LBRACE || open == COMMA) ctx.scope = NONE;
		case LBRACE:
		case COMMA:
			// The start of an initializer element, where designators fit.
			if (Type* struct_type = designated_struct_at(ctx, sf))
			{
				ctx.access = INSTANCE;
				ctx.designated_type = struct_type;
				ctx.is_designated_initializer = true;
				ctx.designated_has_dot = false;
			}
		default:
			break;
	}
}

const String[] SWIZZLES @local = { "x", "y", "z", "w", "r", "g", "b", "a", "xy", "yx", "xx", "yy", "xz", "yz", "zx", "zy", "zz", "xyz", "xzy", "yxz", "yzx", "zxy", "zyx", "xyzw", "rgba" };

<*
 Components of the vector `type`, as many as its length when that is known.
*>
fn void inject_vector_swizzles(List{CompletionItem}* items, String prefix, Type* vector)
{
	sz length = vector.len.to_int() ?? 4;
	foreach (swizzle : SWIZZLES)
	{
		bool fits = true;
		foreach (ch : swizzle)
		{
			sz index = query::SWIZZLE_SETS[0].index_of_char(ch) ?? query::SWIZZLE_SETS[1].index_of_char(ch) ?? 0;
			if (index >= length) fits = false;
		}
		if (!fits) continue;
		if (prefix.len == 0 || swizzle.starts_with(prefix))
		{
			items.push(
			{
				.label = swizzle,
				.kind = FIELD,
				.detail = "swizzle",
				.insertText = swizzle,
				.filterText = swizzle,
				.sortText = string::tformat("0001_%s", swizzle),
				.data = "property"
			}
			);
		}
	}
}

<*
 Methods an interface declares, with those of the interfaces it extends.
*>
fn void provide_interface_methods(Context* ctx, List{CompletionItem}* items, Node* iface, HashSet{String}* seen_methods, int depth = 0) @local
{
	if (depth >= query::MAX_ALIAS_DEPTH) return;
	InterfaceDecl* id = iface.as(InterfaceDecl);
	String owner = id.name.text();
	foreach (method : id.methods)
	{
		if (!method || method.kind != FN_DECL) continue;
		Ident*? method_name = method.as(FnDecl).name.get();
		if (catch method_name) continue;
		String name = method_name.text;
		if (fuzzy_match(name, ctx.prefix) && seen_methods.add(name)) add_symbol_completion(ctx, items, name, method, owner, ctx.prefix);
	}
	foreach (parent : id.interfaces)
	{
		if (try parent_node = query::decl_of(ctx.ws.ctx, query::resolve_in_place(ctx.ws.ctx, parent), ctx.sf, ctx.loc) && parent_node.kind == INTERFACE_DECL)
		{
			provide_interface_methods(ctx, items, parent_node, seen_methods, depth + 1);
		}
	}
}

<*
 @param [&in] ctx
*>
fn void provide_methods_for_type(Context* ctx, List{CompletionItem}* items, Type* type, HashSet{String}* seen_methods)
{
	if (!type) return;
	AnalyzerContext* actx = ctx.ws.ctx;
	String[][] platforms;
	foreach (source : query::method_sources(actx, ctx.sf, ctx.loc, type))
	{
		bool any_element = query::has_unknown_element(actx, source);
		List{DeclInfo*} candidates = query::method_candidates(actx, source);
		if (any_element)
		{
			foreach (head : actx.registry.vector_methods.tvalues()) query::add_chain(&candidates, head);
		}
		String owner = query::type_name(source.generic_base());
		foreach (candidate : candidates)
		{
			Node* method = candidate.node;
			String name = cursor::decl_name(method).text ?? "";
			if (name.len > 0 && fuzzy_match(name, ctx.prefix)
				&& query::receiver_matches(actx, method, source, any_element)
				&& query::is_symbol_accessible_at(actx, ctx.sf, ctx.loc, method, candidate.mod)
				&& query::compiled_for(actx, ctx.sf, ctx.loc, method, &platforms)
				&& query::if_conditions_hold(actx, method, source)
				&& seen_methods.add(name))
			{
				add_symbol_completion(ctx, items, name, method, owner, ctx.prefix, member_of_type: true);
			}
		}
	}
}

<*
 Completion data naming the declaration `node` by where it is: `decl:path:line:column`.
*>
fn String decl_data(Context* ctx, Node* node) @local
{
	SourceFile*? sf = source_file::file_of(ctx.ws.ctx, node);
	if (catch sf) return "";
	Location at = (cursor::decl_name(node).range.start) ?? node.range.start;
	return string::tformat("decl:%s:%d:%d", sf.path, at.line, at.column);
}

<*
 The values of the enum `enum_node` matching `prefix`, but those in `excluded`, such as cases a `switch` already handles.
*>
fn void provide_enum_variants(Context* ctx, List{CompletionItem}* items, Node* enum_node, String type_name, String prefix, HashSet{String}* excluded = null)
{
	if (!enum_node || enum_node.kind != ENUM_DECL) return;
	EnumDecl* enum_decl = enum_node.as(EnumDecl);

	foreach (variant : enum_decl.variants)
	{
		if (!variant || variant.kind != VAR_DECL) continue;
		VarDecl* var_decl = variant.as(VarDecl);
		String vname = var_decl.name.text();
		if (excluded && excluded.contains(vname)) continue;
		if (vname.len > 0 && fuzzy_match(vname, prefix))
		{
			items.push(
			{
				.label = vname,
				.kind = ENUMMEMBER,
				.detail = string::tformat("enum %s", type_name),
				.insertText = vname,
				.filterText = vname,
				.sortText = string::tformat("0000_%s", vname),
				.data = decl_data(ctx, variant)
			}
			);
		}
	}
}

<*
 Built-in properties of values of type `type`, such as `len` of a slice.
*>
fn void provide_value_properties(Context* ctx, List{CompletionItem}* items, Type* type) @local
{
	foreach (property : ValueProperty::values)
	{
		if (ctx.prefix.len && !property.name.starts_with(ctx.prefix)) continue;
		Type* property_type = query::value_property_type(ctx.ws.ctx, ctx.sf, type, property);
		if (!property_type) continue;
		items.push({
			.label = property.name,
			.kind = PROPERTY,
			.detail = query::type_name(property_type),
			.documentation = { .kind = MARKDOWN, .value = property.doc },
			.insertText = property.name,
			.insertTextFormat = PLAIN_TEXT,
			.filterText = property.name,
			.sortText = string::tformat("0001_%s", property.name),
			.data = "property"
		});
	}
}

fn void provide_enum_associated_params(List{CompletionItem}* items, Node* enum_node, String type_name, String prefix)
{
	if (!enum_node || enum_node.kind != ENUM_DECL) return;
	EnumDecl* enum_decl = enum_node.as(EnumDecl);

	foreach (param : enum_decl.assoc_params)
	{
		if (!param || param.kind != VAR_DECL) continue;
		VarDecl* vd = param.as(VarDecl);
		String pname = vd.name.text();
		if (pname.len > 0 && fuzzy_match(pname, prefix))
		{
			String ptype = cursor::raw_type_identifier(vd.type.get()) ?? "";
			items.push(
			{
				.label = pname,
				.kind = PROPERTY,
				.detail = ptype.len > 0 ? string::tformat("%s", ptype) : string::tformat("associated property of %s", type_name),
				.insertText = pname,
				.filterText = pname,
				.sortText = string::tformat("0001_%s", pname),
				.data = string::tformat("enum_assoc:%s:%s", type_name, pname)
			}
			);
		}
	}
}

<*
 Fields already given a designator, `.name = ...`, before the completion point in the initializer list around it.
 @param [&in] ctx
*>
fn void collect_already_set_fields(Context* ctx, HashSet{String}* out_set) @local
{
	Node*? at = query::node_at(ctx.sf, ctx.at);
	if (catch at) return;
	InitializerListExpr* list;
	foreach_r (ancestor : query::ancestors_of(ctx.sf, at))
	{
		if (ancestor.kind != INITIALIZER_LIST_EXPR) continue;
		list = ancestor.as(InitializerListExpr);
		break;
	}
	if (!list) return;
	foreach (expr : list.exprs)
	{
		if (!expr || !expr.range.end.before(ctx.at)) continue;
		Node* path = expr.kind == DESIGNATED_INITIALIZER_EXPR ? expr.as(DesignatedInitializerExpr).path : expr;
		if (!path || path.kind != DESIGNATOR_EXPR) continue;
		DesignatorExpr* designator = path.as(DesignatorExpr);
		// `.a.b` sets a member of `a`, not a field of this type.
		if (designator.designator_kind != PERIOD || @ok(designator.path.get())) continue;
		if (try field = designator.data.field.get() && field.kind == IDENT_EXPR) out_set.add(field.as(IdentExpr).ident.text);
	}
}

<*
 Offers the field `field` named `name`; in a designated initializer it inserts `.name = `.
 @param [&in] ctx
 @param [&inout] items
*>
fn void add_field(Context* ctx, List{CompletionItem}* items, Node* field, String name, String detail) @local
{
	String insert_str = name;
	InsertTextFormat format = PLAIN_TEXT;
	if (ctx.is_designated_initializer)
	{
		if (ctx.designated_has_dot)
		{
			insert_str = string::tformat("%s = $1", name);
		}
		else
		{
			insert_str = string::tformat(".%s = $1", name);
		}
		format = SNIPPET;
	}
	items.push({
		.label = name,
		.kind = FIELD,
		.detail = detail,
		.insertText = insert_str,
		.insertTextFormat = format,
		.filterText = name,
		.sortText = string::tformat("0001_%s", name),
		.data = decl_data(ctx, field)
	});
}

fn void collect_struct_fields_recursive(Context* ctx, List{CompletionItem}* items, Node* struct_node, HashSet{String}* seen_fields)
{
	if (!struct_node || struct_node.kind != STRUCT_DECL) return;

	StructDecl* sd = struct_node.as(StructDecl);
	foreach (field : sd.fields)
	{
		if (!field) continue;
		if (field.kind == VAR_DECL)
		{
			VarDecl* fdecl = field.as(VarDecl);
			while (fdecl != null)
			{
				String fname = fdecl.name.text();
				if (fname.len > 0 && fuzzy_match(fname, ctx.prefix))
				{
					if (seen_fields.add(fname)) add_field(ctx, items, fdecl, fname, declaration::type_text(ctx.ws.ctx, fdecl.type));
				}
				if (fdecl.var_flags.is_inline)
				{
					Type* inline_type = query::resolve_in_place(ctx.ws.ctx, fdecl.type.get() ?? null);
					if (try sub_node = query::decl_of(ctx.ws.ctx, inline_type, ctx.sf, ctx.loc) && sub_node.kind == STRUCT_DECL)
					{
						collect_struct_fields_recursive(ctx, items, sub_node, seen_fields);
					}
				}
				fdecl = fdecl.next ? fdecl.next.as(VarDecl) : null;
			}
		}
		else if (field.kind == STRUCT_DECL)
		{
			StructDecl* sub = field.as(StructDecl);
			if (try sub_name = sub.name.get())
			{
				String sname = sub_name.text;
				if (sname.len > 0 && fuzzy_match(sname, ctx.prefix) && seen_fields.add(sname))
				{
					String kind_str = sub.is_union ? "union" : (sub.is_bitstruct ? "bitstruct" : "struct");
					add_field(ctx, items, field, sname, string::tformat("%s %s", kind_str, sname));
				}
			}
			else
			{
				collect_struct_fields_recursive(ctx, items, field, seen_fields);
			}
		}
	}
}

macro void @add_prop(items, String label, CompletionItemKind kind, String detail, String doc_text)
{
	items.push(
	{
		.label = label,
		.kind = kind,
		.detail = detail,
		.documentation = {
			.value = doc_text,
			.kind = MARKDOWN
		},
		.insertText = label,
		.filterText = label,
		.sortText = string::tformat("0001_%s", label),
		.data = "property"
	}
	);
}

<*
 Left side of the access whose operator, `::` or `.`, ends right before the typed word, as the parser read it.
*>
fn Node*? access_base(Context* ctx, sz operator) @local
{
	if (operator < 1) return NOT_FOUND~;
	SourceFile* sf = ctx.sf;
	Token[] tokens = sf.lexer.tokens.array_view();
	// `io::` with no name after it is a module path.
	Node* at_operator = query::node_at(sf, tokens[operator].start) ?? null;
	if (at_operator && at_operator.kind == PATH_EXPR) return at_operator;
	Location base_last = tokens[operator - 1].start;
	Node* inner = query::node_at(sf, base_last)!;
	AccessKind kind = tokens[operator].kind == SCOPE ? AccessKind.STATIC : AccessKind.INSTANCE;
	foreach_r (node : query::ancestors_of(sf, inner))
	{
		if (node.kind != ACCESS_EXPR) continue;
		AccessExpr* access = node.as(AccessExpr);
		if (access.access_kind == kind && access.left.range.contains(base_last)) return access.left;
	}
	return NOT_FOUND~;
}

<*
 Offers the properties of the compile-time `value`, as `query::ct_properties` lists them, and the methods
 of a `typeid`. Returns false for any other value, whose completion follows its type.
 @param [&in] ctx
*>
fn bool provide_ct_properties(Context* ctx, List{CompletionItem}* items, CtValue value) @local
{
	List{CtProperty} props;
	props.tinit();
	AccessKind access = ctx.access == STATIC ? AccessKind.STATIC : AccessKind.INSTANCE;
	if (!query::ct_properties(ctx.ws.ctx, ctx.sf, value, access, &props)) return false;
	foreach (prop : props) @add_prop(items, prop.name, prop.takes_arguments ? METHOD : PROPERTY, prop.type_desc, prop.doc);
	if (value.kind == TYPEID)
	{
		HashSet{String} seen_methods;
		seen_methods.tinit();
		provide_methods_for_type(ctx, items, ctx.ws.ctx.lookup.builtin(TYPEID), &seen_methods);
	}
	return true;
}

<*
 Members of a value of type `type`, or of what a pointer `type` points to; of a designated initializer, its fields.
 @param [&in] ctx
 @param [&in] type
*>
fn void provide_members(Context* ctx, List{CompletionItem}* items, Type* type) @local
{
	AnalyzerContext* actx = ctx.ws.ctx;
	Node* base_expr = ctx.base;
	if (type.kind == TYPE_POINTER) type = type.inner;
	String type_label = query::type_name(type.generic_base());

	HashSet{String} seen_methods;
	seen_methods.tinit();

	Node*? type_node = query::decl_of(actx, type, ctx.sf, ctx.loc);
	if (try type_node && type_node.kind == ENUM_DECL)
	{
		// `Color.` names the enum itself: its values; a value of it has its properties.
		if (base_expr && base_expr.kind == TYPE_EXPR)
		{
			provide_enum_variants(ctx, items, type_node, type_label, ctx.prefix);
			if (takes_member_ref(ctx)) provide_enum_associated_params(items, type_node, type_label, ctx.prefix);
		}
		else
		{
			provide_value_properties(ctx, items, type);
			provide_enum_associated_params(items, type_node, type_label, ctx.prefix);
		}
		provide_methods_for_type(ctx, items, type, &seen_methods);
		return;
	}

	provide_value_properties(ctx, items, type);

	Type* flat = query::flatten(actx, type);
	if (flat && flat.kind == TYPE_VECTOR) inject_vector_swizzles(items, ctx.prefix, flat);

	if (try type_node && type_node.kind == INTERFACE_DECL) provide_interface_methods(ctx, items, type_node, &seen_methods);

	// Typedefs and aliases keep the fields of the struct they stand for; only an inline typedef keeps the methods.
	if (try fields_node = query::decl_of(actx, flat, ctx.sf, ctx.loc) && fields_node.kind == STRUCT_DECL)
	{
		HashSet{String} seen_fields;
		seen_fields.tinit();
		if (ctx.is_designated_initializer)
		{
			collect_already_set_fields(ctx, &seen_fields);
		}
		// Platform code built for several targets gets the fields of each of their variants.
		List{Node*} variants;
		variants.tinit();
		query::usable_variants(actx, ctx.sf, ctx.loc, fields_node, &variants);
		foreach (variant : variants)
		{
			if (variant.kind == STRUCT_DECL) collect_struct_fields_recursive(ctx, items, variant, &seen_fields);
		}
	}

	if (!ctx.is_designated_initializer)
	{
		provide_methods_for_type(ctx, items, type, &seen_methods);
	}
}

<*
 @param [&in] ctx
*>
fn bool provide_member_access(Context* ctx, List{CompletionItem}* items)
{
	// The base of `::` comes from the parser; that of `.` from the text before it.
	if (ctx.access == NONE || (ctx.access == INSTANCE && !ctx.base && !ctx.is_designated_initializer)) return false;

	String base_id = ctx.base_identifier;

	switch (ctx.access)
	{
		case STATIC:
			{
				Location loc = { .line = (int)ctx.position.line, .column = (int)ctx.position.character };

				// The parser reads the base of `Type::` as a type, whose kind gives the properties.
				if (ctx.base && ctx.base.kind == TYPE_EXPR)
				{
					if (try value = query::ct_value(ctx.ws.ctx, ctx.sf, ctx.base)) provide_ct_properties(ctx, items, value);
					return true;
				}
				if (base_id.len)
				{
					provide_submodules(ctx, items, base_id);
					// Nothing tells yet which module the prefix means, so every one it can name is offered.
					List{Module*} mods = query::modules_named(ctx.ws.ctx, ctx.sf, loc, base_id);
					if (!mods.len())
					{
						if (try found = analysis::find_module_by_identifier(ctx.ws, "", base_id)) mods.push(found);
					}
					foreach (mod : mods)
					{
						foreach (node : mod.nodes)
						{
							if (!node || node.kind == ERROR) continue;
							if (node.kind == FN_DECL && @ok(node.as(FnDecl).associated_type.get())) continue;
							if (node.kind == MACRO_DECL && @ok(node.as(MacroDecl).associated_type.get())) continue;

							if (node.kind == FAULTDEF_DECL)
							{
								FaultdefDecl* fd = node.as(FaultdefDecl);
								foreach (fault_node : fd.faults)
								{
									if (!fault_node || fault_node.kind != FAULT_DECL) continue;
									if (!query::is_symbol_accessible_at(ctx.ws.ctx, ctx.sf, loc, fault_node, mod.name)) continue;

									FaultDecl* fdecl = fault_node.as(FaultDecl);
									String fname = fdecl.name.text();
									if (fname.len > 0 && fuzzy_match(fname, ctx.prefix))
									{
										add_symbol_completion(ctx, items, fname, fault_node, base_id, ctx.prefix);
									}
								}
								continue;
							}

							if (!query::is_symbol_accessible_at(ctx.ws.ctx, ctx.sf, loc, node, mod.name)) continue;

							String sym_name = cursor::spelling(node, tmem);
							if (sym_name.len == 0) continue;
							if (fuzzy_match(sym_name, ctx.prefix))
							{
								add_symbol_completion(ctx, items, sym_name, node, base_id, ctx.prefix);
							}
						}
					}
				}
				return true;
			}

		case INSTANCE:
			{
				// A compile-time value has the properties of what it is; any other value those of its type.
				if (ctx.base)
				{
					if (try value = query::ct_value(ctx.ws.ctx, ctx.sf, ctx.base) && provide_ct_properties(ctx, items, value)) return true;
				}
				AnalyzerContext* actx = ctx.ws.ctx;
				Node* base_expr = ctx.base;
				Type* type = ctx.is_designated_initializer ? ctx.designated_type : base_expr ? query::type_of(actx, ctx.sf, base_expr, base_expr.range.start) : null;
				List{Type*} types = query::possible_types(actx, type);
				if (!types.len()) return false;
				HashSet{String} seen;
				seen.tinit();
				foreach (possible : types)
				{
					List{CompletionItem} members;
					members.tinit();
					provide_members(ctx, &members, possible);
					foreach (member : members)
					{
						if (!seen.contains(member.label)) items.push(member);
					}
					foreach (member : members) seen.add(member.label);
				}
				return true;
			}

		default:
			return false;
	}
}

// ---------------------------------------------------------------------------
// Context Classification
// ---------------------------------------------------------------------------

<*
 @param [&inout] ctx
*>
fn bool detect_attribute_context(Context* ctx, AttributeTargetKind* out_target)
{
	if (ctx.offset == 0 || ctx.offset > ctx.sf.content.len) return false;

	bool has_at_prefix = ctx.prefix.starts_with("@");
	bool has_at_char = !has_at_prefix && ctx.prefix.len == 0 && ctx.before && ctx.sf.lexer.tokens[ctx.before - 1].kind == AT;
	if (!has_at_prefix && !has_at_char) return false;

	sz at_pos = has_at_prefix ? (ctx.offset - ctx.prefix.len) : (ctx.offset - 1);
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	sz at = utils::tokens_before(ctx.sf, at_pos);
	if (at >= tokens.len || utils::token_offset(ctx.sf.content, tokens[at]) != at_pos) return false;

	// Inside a contract, an `@` that starts a line begins a tag.
	sz docs = at - 1;
	while (docs >= 0 && tokens[docs].kind != DOCS_START && tokens[docs].kind != DOCS_END) docs--;
	if (docs >= 0 && tokens[docs].kind == DOCS_START)
	{
		Token prev = tokens[at - 1];
		if (prev.kind == DOCS_START || prev.kind == DOCS_TEXT || prev.end().line < tokens[at].start.line)
		{
			*out_target = CONTRACT;
			return true;
		}
	}

	AttributeTargetKind target = attribute_target(ctx);
	if (target == NONE) return false;
	*out_target = target;
	return true;
}

<*
 What the attribute being typed at the completion point belongs to, by the node holding it; NONE where
 an expression goes, as a macro call: `bool r = !@ok(v)`, `switch (@f(x))`, `int x @align(@f() ? 8 : 4)`.
*>
fn AttributeTargetKind attribute_target(Context* ctx) @local
{
	Node*? at = query::node_at(ctx.sf, ctx.at);
	if (catch at) return NONE;
	List{Node*} stack = query::ancestors_of(ctx.sf, at);
	sz attr = -1;
	foreach_r (idx, ancestor : stack)
	{
		if (ancestor.kind != ATTRIBUTE_DECL) continue;
		attr = idx;
		break;
	}
	// The completion point is the attribute's own name; inside its arguments an expression goes.
	if (attr < 1 || attr != stack.len() - 1) return NONE;
	Node* owner = stack[attr - 1];
	switch (owner.kind)
	{
		case FN_DECL:
		case MACRO_DECL:
		case LAMBDA_EXPR:
			return FUNCTION;
		case STRUCT_DECL:
		case TYPEDEF_DECL:
		case ALIAS_DECL:
		case INTERFACE_DECL:
			return TYPE;
		case ENUM_DECL:
			return ENUM;
		case FAULT_DECL:
		case FAULTDEF_DECL:
			return FAULT;
		case IMPORT_DECL:
		case PATH_EXPR:
			return IMPORT;
		case MODULE_DECL:
			return MODULE;
		case CALL_EXPR:
			return CALL;
		case SWITCH_STMT:
			return SWITCH;
		case ATTRDEF_DECL:
			return ATTRDEF;
		case TYPE_EXPR:
			// Only `@simd` follows a vector type; its length must be fixed and a power of two.
			TypeExpr* te = owner.as(TypeExpr);
			if (te.type_kind != TYPE_VECTOR) return NONE;
			Node*? len = te.array.len_expr.get();
			if (catch len) return NONE;
			if (len.kind == LITERAL_EXPR && len.as(LiteralExpr).literal_kind == INT_LITERAL)
			{
				uint128 count = len.as(LiteralExpr).integer;
				if (count == 0 || (count & (count - 1)) != 0) return NONE;
			}
			return VECTOR_TYPE;
		case VAR_DECL:
			if (attr >= 2 && stack[attr - 2].kind == ENUM_DECL) return ENUM_MEMBER;
			switch (owner.as(VarDecl).var_kind)
			{
				case VAR_FIELD:
				case VAR_BITFIELD:
					return FIELD;
				case VAR_LOCAL:
				case VAR_GLOBAL:
					return VARIABLE;
				default:
					return PARAMETER;
			}
		default:
			return NONE;
	}
}

<*
 Names of the values handled by the cases of `switch_node` other than the
 one at `loc`: `RED` for `case RED:` and `case Color.RED:`.
 @param [&in] switch_node
 @param [&inout] out_set
*>
fn void collect_already_handled_cases(Node* switch_node, Location loc, HashSet{String}* out_set) @local
{
	NodeArray cases = switch_node.kind == SWITCH_STMT ? switch_node.as(SwitchStmt).cases : switch_node.as(CtSwitchStmt).cases;
	foreach (case_node : cases)
	{
		if (!case_node || case_node.kind != CASE_STMT || case_node.range.contains(loc)) continue;
		Node*? value = case_node.as(CaseStmt).expr;
		if (try unwrapped = value && unwrapped.kind == ACCESS_EXPR) value = unwrapped.as(AccessExpr).member.get();
		if (try unwrapped = value && unwrapped.kind == IDENT_EXPR) out_set.add(unwrapped.as(IdentExpr).ident.text);
	}
}

<*
 Whether the completion point is inside parentheses: a call's arguments, a group or cast, a condition,
 or the header of a `for` or `foreach`. A block, as a lambda's body, ends the search.
 @param [&in] ctx
*>
fn bool in_parentheses(Context* ctx) @local
{
	if (@ok(query::call_site_at(ctx.sf, ctx.at))) return true;
	Node*? node = query::node_at(ctx.sf, ctx.at);
	if (catch node) return false;
	foreach_r (ancestor : query::ancestors_of(ctx.sf, node))
	{
		switch (ancestor.kind)
		{
			case GROUP_EXPR:
			case CAST_EXPR:
			case COND_EXPR:
			case EXPR_LIST:
				return true;
			case FOREACH_STMT:
				return ctx.at.before(ancestor.as(ForeachStmt).body.range.start);
			case COMPOUND_STMT:
			case FN_DECL:
			case MACRO_DECL:
				return false;
			default:
				break;
		}
	}
	return false;
}

<*
 @param [&inout] ctx
*>
fn ScopeKind detect_completion_scope(Context* ctx, Type** out_expected_type, Location loc = { -1, -1 })
{
	if (ctx.offset == 0 || ctx.offset > ctx.sf.content.len) return EXECUTION;

	AttributeTargetKind attr_target = NONE;
	if (detect_attribute_context(ctx, &attr_target))
	{
		ctx.attr_target = attr_target;
		return ATTRIBUTE;
	}

	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	sz before = utils::tokens_before(ctx.sf, ctx.offset - ctx.prefix.len);

	// In a module path: the last declaration before it is an `import` or `module` not ended by `;`.
	foreach_r (stmt : ctx.sf.ast.statements)
	{
		if (!stmt || ctx.at.before(stmt.range.start)) continue;
		if (stmt.kind != IMPORT_DECL && stmt.kind != MODULE_DECL) break;
		bool ended;
		for (sz idx = ctx.sf.lexer.first_token_at(stmt.range.start); idx < before; idx++)
		{
			if (tokens[idx].kind == EOS) ended = true;
		}
		if (!ended) return IMPORT;
		break;
	}

	// After `struct`, `enum` and the like a new type is named: nothing to complete.
	if (before && constants::is_type_decl_keyword(tokens[before - 1].value())) return NONE;

	// What the expression at the cursor initializes, is assigned, compared or passed to, returns or is a case
	// of gives its expected type.
	ExpressionSlot slot = query::expression_slot_at(ctx.ws.ctx, ctx.sf, ctx.at);
	// An optional slot takes a value of what it wraps.
	Type* expected = query::value_type(slot.expected);
	if (expected && out_expected_type) *out_expected_type = expected;
	if (expected && slot.parent.kind == CASE_STMT) ctx.switch_node = ast::@nullable(query::enclosing_switch(ctx.sf, loc));
	// An argument keeps the scope of the parentheses it is in.
	if (expected && slot.parent.kind != CALL_EXPR && slot.parent.kind != NAMED_ARG_EXPR) return TYPE_ASSIGNMENT;

	// Right after a case label's own `:`, the one after its value and before its body.
	if (before && tokens[before - 1].kind == COLON && !ctx.prefix.len)
	{
		Location colon = tokens[before - 1].start;
		Node*? at_colon = query::node_at(ctx.sf, colon);
		List{Node*} colon_stack;
		if (try at_colon) colon_stack = query::ancestors_of(ctx.sf, at_colon);
		foreach_r (ancestor : colon_stack)
		{
			if (ancestor.kind == DEFAULT_STMT)
			{
				if (!ancestor.as(DefaultStmt).body.range.start.before(colon)) return NONE;
				break;
			}
			if (ancestor.kind != CASE_STMT) continue;
			CaseStmt* cs = ancestor.as(CaseStmt);
			Node* value = cs.to_expr.get() ?? cs.expr;
			if (!colon.before(value.range.end) && !cs.body.range.start.before(colon)) return NONE;
			break;
		}
	}

	bool in_parens = in_parentheses(ctx);

	if (loc.line >= 0)
	{
		foreach (stmt : ctx.sf.ast.statements)
		{
			if (stmt && stmt.range.contains(loc))
			{
				switch (stmt.kind)
				{
					case FN_DECL:
						{
							FnDecl* fd = stmt.as(FnDecl);
							if (fd.body.contains(loc)) return in_parens ? EXPRESSION : EXECUTION;
							return GLOBAL;
						}
					case MACRO_DECL:
						{
							MacroDecl* md = stmt.as(MacroDecl);
							if (md.body.contains(loc)) return in_parens ? EXPRESSION : EXECUTION;
							return GLOBAL;
						}
					case STRUCT_DECL:
						return CONTAINER;
					case ENUM_DECL:
						return ENUM;
					default:
						return GLOBAL;
				}
			}
		}
		return GLOBAL;
	}

	return EXECUTION;
}

<*
 @param [&in] ctx
*>
fn void provide_expected_type_completions(Context* ctx, List{CompletionItem}* items, Type* type, HashSet{String}* excluded_names = null)
{
	type = query::canonical(ctx.ws.ctx, type);
	if (!type) return;
	if (try node = query::decl_of(ctx.ws.ctx, type, ctx.sf, ctx.loc)) provide_enum_variants(ctx, items, node, query::type_name(type.generic_base()), ctx.prefix, excluded_names);
}

// ---------------------------------------------------------------------------
// Item Resolution
// ---------------------------------------------------------------------------

fn void resolve_item(LspProject* project, CompletionItem* item)
{
	if (!project || !item || item.label.len == 0) return;
	if (!item.detail.len) item.detail = item.labelDetails.description;

	if (item.documentation.kind.len == 0)
	{
		item.documentation.kind = MARKDOWN;
	}

	if (item.kind == KEYWORD) return;

	Node*? target_node = NOT_FOUND~;

	if (item.data.len > 0)
	{

		//if (item.data == "property") return; /// why vscode, why you do this to me

		if (item.data.starts_with("local:"))
		{
			String vname = item.data.strip_prefix("local:");
			String vtype = item.detail.len > 0 ? item.detail : "var";
			DString md_buf;
			md_buf.tinit();
			md_buf.appendf("```c3\n%s %s\n```", vtype, vname);
			item.documentation = {
				.kind = MARKDOWN,
				.value = md_buf.str_view()
			};
			return;
		}

		if (item.data.starts_with("module:"))
		{
			String mod_name = item.data.strip_prefix("module:");
			String doc_comment = "";
			if (try mod = analysis::find_module_by_identifier(&project.workspace, "", mod_name) && mod.module_decls.len() > 0)
			{
				doc_comment = declaration::docs(mod.module_decls.get(0));
			}

			DString md_buf;
			md_buf.tinit();
			md_buf.appendf("```c3\nmodule %s\n```", mod_name);
			if (doc_comment.len > 0) md_buf.appendf("\n\n%s", doc_comment);

			item.documentation = {
				.kind = MARKDOWN,
				.value = md_buf.str_view()
			};
			return;
		}

		if (item.data.starts_with("decl:"))
		{
			// `decl:path:line:column`, where only the path may hold a colon.
			String payload = item.data.strip_prefix("decl:");
			sz column_at = payload.rindex_of_char(':') ?? 0;
			sz line_at = payload[:column_at].rindex_of_char(':') ?? 0;
			Location at = { payload[line_at + 1:column_at - line_at - 1].to_int() ?? -1, payload[column_at + 1..].to_int() ?? -1 };
			if (try decl_sf = project.workspace.get_source_file_by_path(payload[:line_at]) && try node = query::node_at(decl_sf, at))
			{
				if (cursor::decl_name(node).range.start ?? (Location){ -1, -1 } == at) target_node = node;
			}
		}
		else if (item.data.starts_with("symbol:"))
		{
			String payload = item.data.strip_prefix("symbol:");
			String base = "";
			String sym = payload;
			if (try colon_idx = payload.index_of_char(':'))
			{
				base = payload[:colon_idx];
				sym = payload[colon_idx + 1..];
			}

			if (base.len > 0)
			{
				AnalyzerContext* actx = project.workspace.ctx;
				if (try mod = analysis::find_module_by_identifier(&project.workspace, "", base))
				{
					String qname = string::tformat("%s::%s", mod.name, sym);
					if (try fn_info = actx.registry.functions.get(qname))
					{
						target_node = fn_info.node;
					}
					else if (try mac_info = actx.registry.macros.get(qname))
					{
						target_node = mac_info.node;
					}
					else if (try ty_info = actx.registry.types.get(qname))
					{
						target_node = ty_info.node;
					}
					if (catch target_node)
					{
						foreach (mod_node : mod.nodes)
						{
							if (!mod_node || mod_node.kind == ERROR) continue;
							if (mod_node.kind == FAULTDEF_DECL)
							{
								FaultdefDecl* fd = mod_node.as(FaultdefDecl);
								foreach (fault_node : fd.faults)
								{
									if (!fault_node || fault_node.kind != FAULT_DECL) continue;
									FaultDecl* fdecl = fault_node.as(FaultDecl);
									if (fdecl.name.is(sym))
									{
										target_node = fault_node;
										break;
									}
								}
								if (@ok(target_node)) break;
							}
							String sname = cursor::spelling(mod_node, tmem);
							if (sname == sym || sname.strip_prefix("@") == sym.strip_prefix("@"))
							{
								target_node = mod_node;
								break;
							}
						}
					}
				}


			}
		}
	}

	if (item.kind == MODULE)
	{
		DString md_buf;
		md_buf.tinit();
		md_buf.appendf("```c3\nmodule %s\n```", item.label);
		item.documentation = {
			.kind = MARKDOWN,
			.value = md_buf.str_view()
		};
		return;
	}

	if (item.documentation.value.len > 0) return;

	String sym_name = item.label;

	if (catch target_node) target_node = project.workspace.find_symbol_by_name(sym_name);
	if (!@ok(target_node) && sym_name.starts_with("@")) target_node = project.workspace.find_symbol_by_name(sym_name.strip_prefix("@"));

	if (catch target_node) return;

	DString md_buf;
	md_buf.tinit();
	md_buf.append(declaration::header(project.workspace.ctx, target_node, sym_name));
	String doc_comment = declaration::docs(target_node);
	if (doc_comment.len > 0) md_buf.appendf("\n\n%s", doc_comment);

	item.documentation = {
		.kind = MARKDOWN,
		.value = md_buf.str_view()
	};
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

<*
 Whether `offset` is inside the text of a string, character or bytes literal, an unterminated
 one included, where nothing is completed.
 @param [&in] sf
*>
fn bool in_literal(SourceFile* sf, sz offset) @local
{
	sz count = utils::tokens_before(sf, offset);
	if (count == 0) return false;
	Token token = sf.lexer.tokens[count - 1];
	sz end = utils::token_offset(sf.content, token) + token.value().len;
	switch (token.kind)
	{
		case STRING_LITERAL:
		case CHAR_LITERAL:
		case BYTES_LITERAL:
			return offset < end;
		case ERROR:
			// An unterminated literal is still being typed at its end.
			return token.value().len > 0 && (token.value()[0] == '"' || token.value()[0] == '\'' || token.value()[0] == '`') && offset <= end;
		default:
			return false;
	}
}

<*
 Most items one completion request returns; the list is incomplete, so
 clients ask again as the typed prefix narrows it.
*>
const MAX_ITEMS = 200;

<*
 Completion items at `pos`, each showing its `detail` on its row.
*>
fn CompletionItem[]? resolve(LspProject* project, Uri uri, LspPosition pos, CompletionContext context = {})
{
	CompletionItem[] items = collect(project, uri, pos, context)!;
	if (items.len > MAX_ITEMS)
	{
		quicksort(items, &ranked_before);
		items = items[:MAX_ITEMS];
	}
	foreach (&item : items) item.labelDetails.description = item.detail;
	return items;
}

<*
 Client order: by `sortText`, the label when it has none, then by label;
 same-named symbols of different modules by `data`, which holds the module.
 @param [&in] first
 @param [&in] second
*>
fn int ranked_before(CompletionItem* first, CompletionItem* second) @local
{
	int order = (first.sortText ?: first.label).compare_to(second.sortText ?: second.label);
	if (order) return order;
	order = first.label.compare_to(second.label);
	return order ? order : first.data.compare_to(second.data);
}

<*
 Whether the cursor is in a feature list: in the parentheses of `@feat(` or
 `$feat(`, or after `$featdef NAME =`. Read from the tokens, which a list
 being typed leaves incomplete.
 @param [&in] ctx
*>
fn bool in_feature_list(Context* ctx) @local
{
	Token[] tokens = ctx.sf.lexer.tokens.array_view();
	int depth;
	for (sz idx = utils::tokens_before(ctx.sf, ctx.offset); idx > 0; idx--)
	{
		switch (tokens[idx - 1].kind)
		{
			case CONST_IDENT:
			case IDENT:
			case TYPE_IDENT:
			case BANG:
			case AMP:
			case BIT_OR:
			case COMMA:
				continue;
			case RPAREN:
				depth++;
			case LPAREN:
				if (depth-- > 0) continue;
				if (idx < 2) return false;
				Token before = tokens[idx - 2];
				return before.kind == CT_FEATURE || (before.kind == AT_IDENT && (AttributeKind::lookup_field(str, before.value()) ?? AttributeKind.NONE) == FEAT);
			case EQ:
				return depth == 0 && idx >= 3 && tokens[idx - 2].kind == CONST_IDENT && tokens[idx - 3].kind == CT_FEATDEF;
			default:
				return false;
		}
	}
	return false;
}

<*
 Feature names: those declared with `$featdef`, those set for the build, then c3c's built-in ones.
 @param [&in] ctx
*>
fn void provide_features(Context* ctx, List{CompletionItem}* items) @local
{
	AnalyzerContext* actx = ctx.ws.ctx;
	List{String} offered;
	offered.tinit();
	actx.registry.features.@each(; name, info)
	{
		if (fuzzy_match(name, ctx.prefix))
		{
			Node* node = query::featdef_of(actx, name) ?? info.node;
			offered.push(name);
			items.push({ .label = name, .kind = CONSTANT, .detail = declaration::signature(actx, node, name, true),
				.documentation = { .kind = MARKDOWN, .value = declaration::docs(node) },
				.insertText = name, .filterText = name, .sortText = string::tformat("0001_%s", name), .textEdit = replace_typed(ctx, name) });
		}
	};
	foreach (name : context::features_of(ctx.ws.ctx, ctx.sf))
	{
		if (array::contains(offered.array_view(), name) || @ok(BuiltinFeature::lookup_field(name, name)) || !fuzzy_match(name, ctx.prefix)) continue;
		offered.push(name);
		items.push({ .label = name, .kind = CONSTANT, .detail = "set for the build",
			.insertText = name, .filterText = name, .sortText = string::tformat("0001_%s", name), .textEdit = replace_typed(ctx, name) });
	}
	foreach (feature : BuiltinFeature::values)
	{
		String name = feature.name;
		if (!fuzzy_match(name, ctx.prefix)) continue;
		items.push({ .label = name, .kind = CONSTANT, .detail = "built-in feature", .documentation = { .kind = MARKDOWN, .value = feature.doc },
			.insertText = name, .filterText = name, .sortText = string::tformat("0002_%s", name), .textEdit = replace_typed(ctx, name) });
	}
}

fn CompletionItem[]? collect(LspProject* project, Uri uri, LspPosition pos, CompletionContext context) @local
{
	List{CompletionItem} items;
	items.init(tmem);

	SourceFile*? sf = project.workspace.get_source_file_by_path(uri.path);
	if (catch sf) return items.array_view();

	sz offset = utils::compute_byte_offset(sf.content, pos.line, pos.character);

	Location loc = {
		.line = (int)pos.line,
		.column = (int)pos.character
	};
	if (sf.lexer.in_comment(loc) || in_literal(sf, offset)) return items.array_view();

	String caller_mod = query::get_module_name_at_location(sf, loc);

	// No `;` follows on the cursor's line: it is a statement.
	bool is_stmt = true;
	Token[] line_tokens = sf.lexer.tokens.array_view();
	for (sz idx = utils::tokens_before(sf, offset); idx < line_tokens.len && line_tokens[idx].start.line == loc.line; idx++)
	{
		if (line_tokens[idx].kind == EOS) is_stmt = false;
	}

	Context ctx = {
		.uri = uri,
		.position = pos,
		.loc = loc,
		.offset = offset,
		.ws = &project.workspace,
		.sf = sf,
		.allocator = tmem,
		.scope = EXECUTION,
		.attr_target = NONE,
		.access = NONE,
		.base_identifier = "",
		.expected_type = null,
		.caller_mod = caller_mod,
		.is_designated_initializer = false,
		.designated_has_dot = false,
		.is_stmt = is_stmt
	};

	ctx.prefix = utils::extract_prefix(sf.content, ctx.offset);
	sz word = ctx.offset - ctx.prefix.len;
	ctx.before = utils::tokens_before(sf, word);
	ctx.at = ctx.prefix.len || !ctx.before ? core::location_at(sf.content, word) : sf.lexer.tokens[ctx.before - 1].end();
	// No name completes a number literal, such as `10` or `1.`, that the cursor is in.
	if (sz before = utils::tokens_before(sf, ctx.offset))
	{
		Token last = sf.lexer.tokens[before - 1];
		bool is_number = last.kind.is_int_literal() || last.kind.is_float_literal();
		if (is_number && utils::token_offset(sf.content, last) + last.value().len >= ctx.offset) return items.array_view();
	}

	// After `<.` only a declaration starting a generic group of the module fits.
	Token[] before_word = sf.lexer.tokens.array_view()[:ctx.before];
	if (before_word.len >= 2 && before_word[^1].kind == DOT && before_word[^2].kind == LESS)
	{
		Module* mod = project.workspace.ctx.modules.get(caller_mod) ?? null;
		if (!mod) return items.array_view();
		Node* section = query::section_node_at(sf, loc) ?? null;
		foreach (node : mod.nodes)
		{
			String name = cursor::decl_name(node).text ?? "";
			if (!fuzzy_match(name, ctx.prefix) || !query::is_generic_root(project.workspace.ctx, sf, section, node)) continue;
			add_symbol_completion(&ctx, &items, name, node, "", ctx.prefix);
		}
		return items.array_view();
	}

	// After `$$` only the compiler's builtins fit.
	if (ctx.prefix.starts_with("$$"))
	{
		foreach (builtin : Builtin::values)
		{
			String label = string::tformat("$$%s", builtin.name);
			if (!fuzzy_match(label, ctx.prefix)) continue;
			InsertTextFormat format = PLAIN_TEXT;
			String insert_text = label;
			if (!has_lparen_ahead(&ctx))
			{
				List{CallParam} required;
				required.tinit();
				foreach (param : builtin.params.tsplit(", "))
				{
					if (param.len && !param.contains("...") && !param.contains("=")) required.push({ param, false });
				}
				insert_text = string::tformat("%s()", label);
				if (required.len())
				{
					DString out;
					out.tinit();
					append_snippet_text(&out, label);
					out.append_char('(');
					append_placeholders(&out, required.array_view());
					out.append_char(')');
					format = SNIPPET;
					insert_text = out.str_view();
				}
			}
			items.push({ .label = label, .kind = FUNCTION, .detail = builtin.signature(), .documentation = { .kind = MARKDOWN, .value = builtin.doc },
				.insertText = insert_text, .insertTextFormat = format, .filterText = label, .sortText = string::tformat("0001_%s", builtin.name),
				.textEdit = replace_typed(&ctx, insert_text) });
		}
		foreach (constant : BuiltinConstant::values)
		{
			String label = string::tformat("$$%s", constant.name);
			if (!fuzzy_match(label, ctx.prefix)) continue;
			items.push({ .label = label, .kind = CONSTANT, .detail = "compiler builtin constant", .documentation = { .kind = MARKDOWN, .value = constant.doc },
				.insertText = label, .filterText = label, .sortText = string::tformat("0001_%s", constant.name), .textEdit = replace_typed(&ctx, label) });
		}
		return items.array_view();
	}

	if (in_feature_list(&ctx))
	{
		provide_features(&ctx, &items);
		return items.array_view();
	}

	Type* expected_type;
	ScopeKind scope = detect_completion_scope(&ctx, &expected_type, loc);
	ctx.scope = scope;
	ctx.expected_type = expected_type;

	detect_access_context(&ctx, sf);

	sz word_start = sf.lexer.first_token_at({ loc.line, loc.column - (int)ctx.prefix.len });
	TokenKind jump = word_start ? sf.lexer.tokens[word_start - 1].kind : EOF;
	bool space_triggered = context.triggerKind == TRIGGER_CHARACTER && context.triggerCharacter == " ";
	if (space_triggered && ctx.scope != IMPORT && !expected_type && jump != BREAK && jump != CONTINUE && jump != NEXTCASE)
	{
		return items.array_view();
	}

	// A typed `.` after another starts a range or `...`, not a member.
	bool dot_triggered = context.triggerKind == TRIGGER_CHARACTER && context.triggerCharacter == ".";
	if (dot_triggered && ctx.before && (sf.lexer.tokens[ctx.before - 1].kind == DOTDOT || sf.lexer.tokens[ctx.before - 1].kind == ELLIPSIS)) return items.array_view();
	// A typed `:` completes only `::`.
	bool colon_triggered = context.triggerKind == TRIGGER_CHARACTER && context.triggerCharacter == ":";
	if (colon_triggered && ctx.access != STATIC) return items.array_view();

	if (jump == NEXTCASE) provide_labels(&ctx, &items, loc, jump);

	if (ctx.scope == NONE)
	{
		return items.array_view();
	}
	else if (jump == BREAK || jump == CONTINUE)
	{
		provide_labels(&ctx, &items, loc, jump);
	}
	else if (ctx.scope == ATTRIBUTE && ctx.attr_target == CONTRACT)
	{
		provide_contract_tags(&ctx, &items);
	}
	else if (ctx.scope == ATTRIBUTE)
	{
		provide_builtin_attributes_for_target(&ctx, &items, ctx.attr_target);
		if (ctx.attr_target != IMPORT && ctx.attr_target != MODULE && ctx.attr_target != CALL && ctx.attr_target != SWITCH && ctx.attr_target != ATTRDEF && ctx.attr_target != VECTOR_TYPE)
		{
			provide_attrmacros(&ctx, &items);
		}
	}
	else if (ctx.scope == IMPORT)
	{
		provide_module_paths(&ctx, &items);
	}
	else if ((jump == IDENT || jump == CONST_IDENT || jump == CT_IDENT) && sf.lexer.tokens[word_start - 1].end().line == loc.line)
	{
		// No identifier follows an identifier on its line; a declared name takes only attributes.
		return items.array_view();
	}
	else if (ctx.access != NONE)
	{
		provide_member_access(&ctx, &items);
	}
	else
	{
		bool is_enum_expected = false;
		if (try node = query::decl_of(ctx.ws.ctx, query::canonical(ctx.ws.ctx, expected_type), sf, loc) && node.kind == ENUM_DECL) is_enum_expected = true;

		if (is_enum_expected)
		{
			Node*? switch_node = ctx.switch_node.get();
			bool in_switch = @ok(switch_node);
			HashSet{String} seen_cases;
			seen_cases.tinit();
			if (try switch_node)
			{
				collect_already_handled_cases(switch_node, ctx.loc, &seen_cases);
			}
			provide_named_args(&ctx, &items);
			provide_expected_type_completions(&ctx, &items, expected_type, in_switch ? &seen_cases : null);
			provide_locals(&ctx, &items);
			provide_global(&ctx, &items);
			provide_modules(&ctx, &items);
		}
		else
		{
			bool in_type_pos = is_type_position(&ctx);
			if (in_type_pos)
			{
				provide_builtin_types(&ctx, &items);
				provide_global_types_only(&ctx, &items);
				provide_modules(&ctx, &items);
				provide_generic_params(&ctx, &items);

				if (ctx.before && ctx.sf.lexer.tokens[ctx.before - 1].kind == COLON)
				{
					if (fuzzy_match("inline", ctx.prefix))
					{
						items.push(
						{
							.label = "inline",
							.kind = KEYWORD,
							.detail = "Keyword",
							.insertText = "inline",
							.filterText = "inline",
							.sortText = "0000_inline"
						}
						);
					}
				}
			}
			else
			{
				provide_named_args(&ctx, &items);
				provide_expected_type_completions(&ctx, &items, expected_type);
				provide_locals(&ctx, &items);
				provide_generic_params(&ctx, &items);
				provide_global(&ctx, &items);
				provide_modules(&ctx, &items);
				provide_builtin_types(&ctx, &items);
				provide_keywords(&ctx, &items);
			}
		}
	}

	// Clients do not count `$` or `#` as part of the word, so they would keep the typed sigil.
	bool sigil_typed = ctx.prefix.starts_with("$") || ctx.prefix.starts_with("#");
	foreach (&item : items)
	{
		if (item.documentation.value.len && !item.documentation.kind.len)
		{
			item.documentation.kind = MARKDOWN;
		}
		if (sigil_typed && !item.textEdit) item.textEdit = replace_typed(&ctx, item.insertText ?: item.label);
	}

	return items.array_view();
}