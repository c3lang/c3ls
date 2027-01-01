module analyzer::sema;

import analyzer::core;
import analyzer::cursor;
import analyzer::core::constants;
import analyzer::sema::lookup;
import analyzer::sema::query;

import std::collections::list;
import std::collections::map;
import std::io::path;

fn void run_variable_pass(SemaContext* ctx) => @pool()
{
	SourceFile* sf = ctx.context.current_source_file;
	if (!sf) return;

	Range range = { .end = core::location_at(sf.content, sf.content.len) };

	String current_mod_name = "";
	if (sf.path.len > 0)
	{
		current_mod_name = query::file_stem_from_path(sf.path);
	}
	if (current_mod_name.len == 0) current_mod_name = "default";

	HashMap{String, Scope*} module_scopes;
	module_scopes.tinit();

	String current_scope_key = current_mod_name;
	Scope* initial_mod_scope = scope::create(ctx.allocator, range);
	module_scopes.set(current_scope_key, initial_mod_scope);
	Scope* current_section_scope = scope::create(ctx.allocator, range, initial_mod_scope);
	ctx.scope = current_section_scope;

	foreach (root_node : sf.ast.statements) @pool()
	{
		if (!root_node) continue;

		if (root_node.kind == MODULE_DECL)
		{
			ModuleDecl* mod_decl = root_node.as(ModuleDecl);
			if (try path = mod_decl.path.get())
			{
				PathExpr* pe = path.as(PathExpr);
				if (pe.path.text.len > 0)
				{
					current_mod_name = pe.path.text;

					String feat_suffix = "";
					foreach (attr : mod_decl.attributes)
					{
						if (attr && attr.kind == ATTRIBUTE_DECL)
						{
							AttributeDecl* ad = attr.as(AttributeDecl);
							if (ad.attribute_kind == AttributeKind.FEAT || ad.attribute_kind == AttributeKind.IF)
							{
								feat_suffix = string::format(ctx.allocator, "%s@%s", feat_suffix, ad.name.get().text ?? "feat");
								foreach (expr : ad.exprs)
								{
									feat_suffix = string::format(ctx.allocator, "%s(%s)", feat_suffix, cursor::spelling(expr, tmem));
								}
							}
						}
					}

					String gen_suffix = "";
					if (try generics = mod_decl.generics.get() && generics.kind == GENERIC_DECL)
					{
						GenericDecl* gd = generics.as(GenericDecl);
						gen_suffix = "<";
						foreach (idx, p_node : gd.params)
						{
							if (idx > 0) gen_suffix = string::format(ctx.allocator, "%s,", gen_suffix);
							String pname = query::generic_param_name(p_node);
							gen_suffix = string::format(ctx.allocator, "%s%s", gen_suffix, pname);
						}
						gen_suffix = string::format(ctx.allocator, "%s>", gen_suffix);
					}

					String full_suffix = string::format(ctx.allocator, "%s%s", feat_suffix, gen_suffix);
					current_scope_key = full_suffix.len > 0 ? string::format(ctx.allocator, "%s#%s", current_mod_name, full_suffix) : current_mod_name;

					Scope* mod_scope;
					if (try existing = module_scopes.get(current_scope_key))
					{
						mod_scope = existing;
					}
					else
					{
						mod_scope = scope::create(ctx.allocator, range);
						module_scopes.set(current_scope_key, mod_scope);
					}
					current_section_scope = scope::create(ctx.allocator, range, mod_scope);
					ctx.scope = current_section_scope;
				}
			}
			continue;
		}

		ctx.scope = current_section_scope;

		switch (root_node.kind)
		{
			case CT_IF_STMT:
			case VAR_DECL:
			case FN_DECL:
			case MACRO_DECL:
				cursor::visit(root_node, null, {&sema_on_enter, &sema_on_exit }, ctx);
			default:
				continue;
		}
	};
}

fn void push_scope(SemaContext* ctx, Node* node)
{
	diagnostics::log_debug("[VariablePass]: Pushed new scope for %s at %s", node.kind.description, node.range);

	Scope* new_scope = scope::create(ctx.allocator, node.range, ctx.scope);

	ctx.scope.children.push(new_scope);
	ctx.scope = new_scope;
}

fn void pop_scope(SemaContext* ctx)
{
	if (ctx.scope.parent)
	{
		ctx.scope = ctx.scope.parent;
	}
}

fn bool has_conditional_feat_or_if(Node* node) @local => cursor::has_attribute(node, FEAT, null) || cursor::has_attribute(node, IF, null);

fn ChildVisitResult sema_on_enter(Node* node, Node* parent, void* user_data) @local
{
	SemaContext* ctx = user_data;

	switch (node.kind)
	{
		case GENERIC_DECL:
			return CONTINUE;
		case MACRO_DECL:
		case FN_DECL:
			push_scope(ctx, node);
			break;
		case CT_IF_STMT:
			{
				CtIfStmt* if_stmt = node.as(CtIfStmt);
				cursor::visit(if_stmt.expr, node, {&sema_on_enter, &sema_on_exit }, ctx);
				if (if_stmt.then_stmts.len > 0)
				{
					push_scope(ctx, node);
					foreach (child : if_stmt.then_stmts)
					{
						cursor::visit(child, node, {&sema_on_enter, &sema_on_exit }, ctx);
					}
					pop_scope(ctx);
				}
				if (if_stmt.else_stmts.len > 0)
				{
					push_scope(ctx, node);
					foreach (child : if_stmt.else_stmts)
					{
						cursor::visit(child, node, {&sema_on_enter, &sema_on_exit }, ctx);
					}
					pop_scope(ctx);
				}
				return CONTINUE;
			}
		case IF_STMT:
		case SWITCH_STMT:
		case CT_SWITCH_STMT:
		case CASE_STMT:
		case DEFAULT_STMT:
		case CT_DEFINED_EXPR:
		case LAMBDA_EXPR:
		case MACRO_BODY_EXPR:
		case BODY_PARAM_DECL:
		case FOR_STMT:
		case CT_FOR_STMT:
		case FOREACH_STMT:
		case CT_FOREACH_STMT:
		case WHILE_STMT:
		case DO_WHILE_STMT:
		case COMPOUND_STMT:
			push_scope(ctx, node);
			break;
		default:
			break;
	}

	if (node.kind == TRY_EXPR)
	{
		TryExpr* te = node.as(TryExpr);
		if (te.variable.kind == IDENT_EXPR)
		{
			IdentExpr* ie = te.variable.as(IdentExpr);
			if (ie.ident.text.len > 0)
			{
				scope::add_variable(ctx.scope, ctx.allocator, ie.ident.text, node);
			}
		}
	}

	if (node.kind == CATCH_EXPR)
	{
		CatchExpr* ce = node.as(CatchExpr);
		if (try variable = ce.variable.get() && variable.kind == IDENT_EXPR)
		{
			IdentExpr* ie = variable.as(IdentExpr);
			if (ie.ident.text.len > 0)
			{
				scope::add_variable(ctx.scope, ctx.allocator, ie.ident.text, node);
			}
		}
	}

	if VAR: (node.kind == VAR_DECL)
	{
		VarDecl* decl = node.as(VarDecl);

		Ident*? name = decl.name.get();
		if (catch name) break VAR;
		if (decl.var_kind == VAR_FIELD || decl.var_kind == VAR_BITFIELD) break VAR;

		Scope* target_scope = ctx.scope;
		bool is_section_local = (node.visibility == Visibility.LOCAL);
		if (!is_section_local)
		{
			foreach (attr : decl.attributes)
			{
				if (attr && attr.kind == ATTRIBUTE_DECL && attr.as(AttributeDecl).attribute_kind == AttributeKind.LOCAL)
				{
					is_section_local = true;
					break;
				}
			}
		}

		if (decl.var_kind == VAR_GLOBAL && ctx.scope.parent != null && !is_section_local)
		{
			target_scope = ctx.scope.parent;
		}

		if (try info = target_scope.variables.get(name.text) && info.node != node)
		{
			// A weak global gives way to another definition with the same visibility, before or after it.
			bool can_give_way = decl.var_kind == VAR_GLOBAL && info.node.visibility == node.visibility;
			if (can_give_way && query::is_marked(ctx.context, node, WEAK)) break VAR;
			if (!can_give_way || !query::is_marked(ctx.context, info.node, WEAK))
			{
				if (!has_conditional_feat_or_if(node) && !has_conditional_feat_or_if(info.node))
				{
					diagnostics::note(ctx.context, info.node.range, "Previous definition of '%s' was here", info.name);
					diagnostics::error(ctx.context, decl.range, "Variable '%s' is being redefined in the same scope", name.text);
				}
				break VAR;
			}
		}

		diagnostics::log_debug("[VariablePass]: Added local variable: %s", name.text);

		scope::add_variable(target_scope, ctx.allocator, name.text, node);
	}

	return RECURSE;
}

fn ChildVisitResult sema_on_exit(Node* node, Node* parent, void* user_data) @local
{
	SemaContext* ctx = user_data;

	switch (node.kind)
	{
		case IF_STMT:
		case SWITCH_STMT:
		case CT_SWITCH_STMT:
		case CASE_STMT:
		case DEFAULT_STMT:
		case CT_DEFINED_EXPR:
		case MACRO_DECL:
		case FN_DECL:
		case LAMBDA_EXPR:
		case MACRO_BODY_EXPR:
		case BODY_PARAM_DECL:
		case FOR_STMT:
		case CT_FOR_STMT:
		case FOREACH_STMT:
		case CT_FOREACH_STMT:
		case WHILE_STMT:
		case DO_WHILE_STMT:
		case COMPOUND_STMT:
			pop_scope(ctx);
		default:
			break;
	}

	return CONTINUE;
}
