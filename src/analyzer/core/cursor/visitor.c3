module analyzer::cursor;

import analyzer::core;
import analyzer::core::ast;

enum ChildVisitResult : int
{
	BREAK,
	CONTINUE,
	RECURSE
}

struct VisitorHooks
{
	CursorVisitor on_enter;
	CursorVisitor on_exit;
}

alias CursorVisitor = fn ChildVisitResult (Node* cursor, Node* parent, void* user_data);
<*
 @require hooks.on_enter != null
*>
fn bool visit(Node* child, Node* parent, VisitorHooks hooks, void* data)
{
	ChildVisitResult res = hooks.on_enter(child, parent, data);
	if (res == ChildVisitResult.BREAK) return false;

	if (res == ChildVisitResult.RECURSE)
	{
		if (!visit_children(child, hooks, data)) return false;
	}

	if (hooks.on_exit)
	{
		hooks.on_exit(child, parent, data);
	}

	// `int a, b;` chains `b` through `next`, a sibling of `a` outside its range.
	if (child.kind == VAR_DECL && child.as(VarDecl).next) return visit(child.as(VarDecl).next, parent, hooks, data);
	return true;
}

excuse { VISIT_BREAK }

<*
 The children of `parent` being visited; each method fails with VISIT_BREAK when a hook asks to stop.
*>
struct Walk
{
	Node* parent;
	VisitorHooks hooks;
	void* data;
}

fn void? Walk.node(&self, Node* child)
{
	if (!visit(child, self.parent, self.hooks, self.data)) return VISIT_BREAK~;
}

fn void? Walk.opt(&self, NullableNode child)
{
	if (try node = child.get()) self.node(node)!;
}

fn void? Walk.all(&self, NodeArray children)
{
	foreach (child : children)
	{
		if (child) self.node(child)!;
	}
}

<*
 Visit children
 returns false if a break was requested
 @param parent : "The Cursor to visit children on"
 @param hooks : "callback functions that will be invoked for all children of 'parent'"
 @param data : "user data to be passed around"
*>
fn bool visit_children(Node* parent, VisitorHooks hooks, void* data)
{
	if (!parent || parent.kind == ERROR) return true;
	Walk walk = { parent, hooks, data };
	switch
	{
		case parent.kind.is_decl(): return @ok(visit_decls(parent, &walk));
		case parent.kind.is_stmt(): return @ok(visit_stmts(parent, &walk));
		case parent.kind.is_expr(): return @ok(visit_exprs(parent, &walk));
		default: return true;
	}
}

fn void? visit_decls(Node* node, Walk* walk) @private
{
	if (try contract = contract(node)) walk.node(contract)!;
	if (node.kind.has_decl_header())
	{
		// `a` in `int a, b @private;` shares the generics and attributes of `b`.
		Node* generics = node.header().generics.get() ?? null;
		NodeArray attributes = node.header().attributes;
		if (generics && node.range.contains_range(generics.range)) walk.node(generics)!;
		if (attributes && node.range.contains_range(attributes[0].range)) walk.all(attributes)!;
	}
	switch (node.kind)
	{
		case MODULE_DECL:
			{
				ModuleDecl* md = node.as(ModuleDecl);
				walk.opt(md.path)!;
				break;
			}
		case IMPORT_DECL:
			{
				ImportDecl* id = node.as(ImportDecl);
				foreach (path : id.paths)
				{
					walk.node(path)!;
					// Each path's attributes follow it, outside its range.
					if (path && path.kind == PATH_EXPR)
					{
						walk.all(path.as(PathExpr).attributes)!;
					}
				}
				break;
			}
		case FN_DECL:
			{
				FnDecl* fndecl = node.as(FnDecl);
				walk.opt(fndecl.associated_type)!;
				walk.node(fndecl.ret_type)!;
				walk.all(fndecl.params)!;
				walk.opt(fndecl.body)!;
				break;
			}
		case MACRO_DECL:
			{
				MacroDecl* mac = node.as(MacroDecl);
				walk.opt(mac.associated_type)!;
				walk.opt(mac.ret_type)!;
				walk.all(mac.params)!;
				walk.opt(mac.body_params)!;
				walk.opt(mac.body)!;
				break;
			}
		case STRUCT_DECL:
			{
				StructDecl* structdecl = node.as(StructDecl);
				walk.all(structdecl.interfaces)!;
				walk.all(structdecl.fields)!;
				walk.opt(structdecl.type)!;
				break;
			}
		case ATTRIBUTE_DECL:
			{
				AttributeDecl* attr = node.as(AttributeDecl);
				walk.opt(attr.path)!;

				walk.all(attr.exprs)!;

				break;
			}
		case ENUM_DECL:
			{
				EnumDecl* ed = node.as(EnumDecl);
				walk.opt(ed.backing_type)!;
				walk.all(ed.interfaces)!;
				walk.all(ed.variants)!;
				walk.all(ed.assoc_params)!;
				break;
			}
		case VAR_DECL:
			{
				VarDecl* vardecl = node.as(VarDecl);
				// The type of an implicit self parameter is the method's associated
				// type node, and `b` in `int a, b;` shares the type node of `a`.
				bool owns_type = node.range.contains_range(vardecl.type.get().range) ?? false;
				if (owns_type) walk.opt(vardecl.type)!;
				walk.opt(vardecl.init_expr)!;
				walk.opt(vardecl.assoc_values)!;
				break;
			}
		case TYPEDEF_DECL:
			{
				TypedefDecl* td = node.as(TypedefDecl);
				walk.opt(td.base_type)!;
				walk.all(td.interfaces)!;
				break;
			}
		case ALIAS_DECL:
			{
				AliasDecl* ad = node.as(AliasDecl);
				walk.opt(ad.target)!;
				break;
			}
		case FAULTDEF_DECL:
			{
				FaultdefDecl* fd = node.as(FaultdefDecl);
				walk.all(fd.faults)!;
				break;
			}
		case INTERFACE_DECL:
			{
				InterfaceDecl* inter = node.as(InterfaceDecl);
				walk.all(inter.interfaces)!;
				walk.all(inter.methods)!;
				break;
			}
		case GENERIC_DECL:
			{
				GenericDecl* gd = node.as(GenericDecl);
				walk.all(gd.params)!;
				break;
			}
		case BODY_PARAM_DECL:
			{
				BodyParamDecl* bpd = node.as(BodyParamDecl);
				walk.all(bpd.params)!;
				break;
			}
		case ATTRDEF_DECL:
			{
				AttrdefDecl* ad = node.as(AttrdefDecl);
				walk.all(ad.params)!;
				walk.all(ad.defined_attributes)!;
				break;
			}
		case FEATDEF_DECL:
			walk.opt(node.as(FeatdefDecl).value)!;
		case CT_ASSERT_DECL:
			{
				CtAssertDecl* ca = node.as(CtAssertDecl);
				walk.node(ca.stmt)!;
				break;
			}
		case CT_INCLUDE_DECL:
			walk.all(node.as(CtIncludeDecl).args)!;
		case CT_EXPAND_DECL:
			{
				CtExpandDecl* ce = node.as(CtExpandDecl);
				walk.node(ce.expr)!;
				break;
			}
		case CONTRACT_DECL:
			{
				ContractDecl* cd = node.as(ContractDecl);
				walk.all(cd.params)!;
				walk.all(cd.requires)!;
				walk.all(cd.ensures)!;
				walk.all(cd.returns)!;
				walk.opt(cd.return_desc)!;
				walk.opt(cd.deprecated)!;
				break;
			}
		default:
			break;
	}
}

fn void? visit_stmts(Node* node, Walk* walk) @private
{
	switch (node.kind)
	{
		case COMPOUND_STMT:
			{
				CompoundStmt* comp = node.as(CompoundStmt);
				walk.all(comp.statements)!;
				break;
			}

		case IF_STMT:
			{
				IfStmt* if_stmt = node.as(IfStmt);

				walk.node(if_stmt.condition)!;
				walk.node(if_stmt.then_body)!;
				walk.opt(if_stmt.else_body)!;

				break;
			}

		case CT_IF_STMT:
			{
				CtIfStmt* if_stmt = node.as(CtIfStmt);

				walk.node(if_stmt.expr)!;
				walk.all(if_stmt.then_stmts)!;
				walk.all(if_stmt.else_stmts)!;
				break;
			}

		case SWITCH_STMT:
			{
				SwitchStmt* swi = node.as(SwitchStmt);
				walk.all(swi.attributes)!;
				walk.opt(swi.cond)!;
				walk.all(swi.cases)!;
				break;
			}

		case DEFAULT_STMT:
			{
				DefaultStmt* def = node.as(DefaultStmt);
				walk.node(def.body)!;
				break;
			}

		case CASE_STMT:
			{
				CaseStmt* cs = node.as(CaseStmt);
				walk.node(cs.expr)!;
				walk.opt(cs.to_expr)!;
				walk.node(cs.body)!;
				break;
			}

		case NEXTCASE_STMT:
			{
				NextcaseStmt* next = node.as(NextcaseStmt);
				walk.opt(next.expr)!;
				break;
			}

		case RETURN_STMT:
			{
				ReturnStmt* ret = node.as(ReturnStmt);
				walk.opt(ret.expr)!;
				break;
			}

		case CT_SWITCH_STMT:
			{
				CtSwitchStmt* cts = node.as(CtSwitchStmt);
				walk.opt(cts.cond)!;
				walk.all(cts.cases)!;
				break;
			}
		case EXPR_STMT:
			{
				ExprStmt* exst = node.as(ExprStmt);
				walk.node(exst.expr_stmt)!;
				break;
			}
		case FOR_STMT:
			{
				ForStmt* fs = node.as(ForStmt);
				walk.opt(fs.init)!;
				walk.opt(fs.cond)!;
				walk.opt(fs.incr)!;
				walk.node(fs.body)!;
				break;
			}
		case CT_FOR_STMT:
			{
				CtForStmt* fs = node.as(CtForStmt);
				walk.opt(fs.init)!;

				walk.opt(fs.cond)!;

				walk.opt(fs.incr)!;
				walk.node(fs.body)!;
				break;
			}
		case WHILE_STMT:
			{
				WhileStmt* ws = node.as(WhileStmt);
				walk.node(ws.cond)!;
				walk.node(ws.body)!;
				break;
			}
		case DO_WHILE_STMT:
			{
				DoWhileStmt* dws = node.as(DoWhileStmt);
				walk.node(dws.body)!;
				walk.opt(dws.cond)!;
				break;
			}
		case FOREACH_STMT:
			{
				ForeachStmt* st = node.as(ForeachStmt);
				walk.opt(st.index)!;
				walk.node(st.variable)!;
				walk.node(st.enumeration)!;
				walk.node(st.body)!;
				break;
			}
		case CT_FOREACH_STMT:
			{
				CtForeachStmt* st = node.as(CtForeachStmt);
				walk.opt(st.index)!;
				walk.node(st.value)!;
				walk.node(st.expr)!;
				walk.node(st.body)!;
				break;
			}
		case DEFER_STMT:
			{
				DeferStmt* st = node.as(DeferStmt);
				walk.opt(st.ident)!;
				walk.node(st.body)!;
				break;
			}
		case CT_EXPAND_STMT:
			{
				CtExpandStmt* st = node.as(CtExpandStmt);
				walk.node(st.expr)!;
				break;
			}
		case ASSERT_STMT:
			{
				AssertStmt* st = node.as(AssertStmt);
				walk.node(st.expr)!;
				walk.opt(st.message)!;
				walk.all(st.args)!;
				break;
			}
		case CT_ASSERT_STMT:
			{
				CtAssertStmt* st = node.as(CtAssertStmt);
				walk.node(st.expr)!;
				walk.opt(st.msg_expr)!;
				walk.all(st.args)!;
				break;
			}
		case CT_ERROR_STMT:
			{
				CtErrorStmt* st = node.as(CtErrorStmt);
				walk.node(st.expr)!;
				break;
			}
		case CT_ECHO_STMT:
			{
				CtEchoStmt* st = node.as(CtEchoStmt);
				walk.node(st.expr)!;
				break;
			}
		default:
			break;
	}
}

fn void? visit_exprs(Node* node, Walk* walk) @private
{
	switch (node.kind)
	{
		case IDENT_EXPR:
			{
				IdentExpr* ident = node.as(IdentExpr);
				walk.opt(ident.path_expr)!;
				break;
			}
		case CALL_EXPR:
			{
				CallExpr* call = node.as(CallExpr);
				walk.node(call.callee)!;
				walk.all(call.args)!;
				walk.all(call.attributes)!;
				walk.opt(call.macro_body_expr)!;
				break;
			}
		case ACCESS_EXPR:
			{
				AccessExpr* access = node.as(AccessExpr);
				walk.node(access.left)!;
				walk.opt(access.member)!;
				break;
			}
		case BINARY_EXPR:
			{
				BinaryExpr* bin = node.as(BinaryExpr);
				walk.node(bin.left)!;
				walk.node(bin.right)!;
				break;
			}
		case TYPE_EXPR:
			{
				TypeExpr* te = node.as(TypeExpr);
				switch (te.type_kind)
				{
				case TYPE_IDENTIFIER:
					{
						walk.opt(te.unresolved.path)!;
						break;
					}
				case TYPE_POINTER:
				case TYPE_SLICE:
					{
						walk.node(te.modify.base)!;
						break;
					}
				case TYPE_ARRAY:
				case TYPE_VECTOR:
					{
						walk.node(te.array.base)!;
						walk.opt(te.array.len_expr)!;
						walk.opt(te.array.simd)!;
						break;
					}
				case TYPE_GENERIC:
					{
						walk.node(te.generic.base)!;
						walk.all(te.generic.params)!;
						break;
					}
				case TYPE_TYPEOF:
				case TYPE_TYPEFROM:
					{
						walk.node(te.expr)!;
						break;
					}
				case TYPE_FUNCTION:
					{
						walk.node(te.func.ret_type)!;
						walk.all(te.func.params)!;
						walk.all(te.func.attributes)!;
						break;
					}
			}
			break;
		}
		case EXPR_LIST:
			{
				ExprList* list = node.as(ExprList);
				walk.all(list.exprs)!;
				break;
			}
		case UNARY_EXPR:
			{
				UnaryExpr* expr = node.as(UnaryExpr);
				walk.node(expr.expr)!;
				break;
			}
		case POST_UNARY_EXPR:
			{
				PostUnaryExpr* expr = node.as(PostUnaryExpr);
				walk.node(expr.expr)!;
				break;
			}
		case COND_EXPR:
			{
				CondExpr* list = node.as(CondExpr);
				walk.all(list.exprs)!;
				break;
			}
		case TRY_UNWRAP_CHAIN_EXPR:
			{
				TryUnwrapChainExpr* chain = node.as(TryUnwrapChainExpr);
				walk.all(chain.exprs)!;
				break;
			}
		case MACRO_BODY_EXPR:
			{
				MacroBodyExpr* expr = node.as(MacroBodyExpr);
				walk.all(expr.args)!;
				walk.opt(expr.body)!;
				break;
			}
		case CAST_EXPR:
			{
				CastExpr* cast = node.as(CastExpr);
				walk.node(cast.inner)!;
				walk.node(cast.operand)!;
				break;
			}
		case GROUP_EXPR:
			{
				GroupExpr* group = node.as(GroupExpr);
				walk.node(group.inner)!;
				break;
			}
		case TERNARY_EXPR:
			{
				TernaryExpr* ternary = node.as(TernaryExpr);
				walk.node(ternary.cond)!;
				walk.node(ternary.then_expr)!;
				walk.node(ternary.else_expr)!;
				break;
			}
		case TRY_EXPR:
			{
				TryExpr* try_expr = node.as(TryExpr);
				walk.opt(try_expr.type)!;
				walk.node(try_expr.variable)!;
				walk.opt(try_expr.init)!;
				break;
			}
		case CATCH_EXPR:
			{
				CatchExpr* catch_expr = node.as(CatchExpr);
				walk.opt(catch_expr.type)!;
				walk.opt(catch_expr.variable)!;
				walk.all(catch_expr.exprs)!;
				break;
			}
		case INITIALIZER_LIST_EXPR:
			{
				InitializerListExpr* init = node.as(InitializerListExpr);
				walk.all(init.exprs)!;
				break;
			}
		case COMPOUND_LITERAL_EXPR:
			{
				CompoundLiteralExpr* lit = node.as(CompoundLiteralExpr);
				walk.node(lit.type_expr)!;
				walk.node(lit.initializer_expr)!;
				break;
			}
		case DESIGNATED_INITIALIZER_EXPR:
			{
				DesignatedInitializerExpr* des = node.as(DesignatedInitializerExpr);
				walk.node(des.path)!;
				walk.node(des.value)!;
				break;
			}
		case DESIGNATOR_EXPR:
			{
				DesignatorExpr* des = node.as(DesignatorExpr);
				walk.opt(des.path)!;
				switch (des.designator_kind)
				{
					case PERIOD: walk.opt(des.data.field)!;
					default: walk.node(des.data.range)!;
				}
				break;
			}
		case NAMED_ARG_EXPR:
			{
				NamedArgExpr* named = node.as(NamedArgExpr);
				walk.node(named.value)!;
				break;
			}
		case SPLAT_EXPR:
			{
				SplatExpr* splat = node.as(SplatExpr);
				walk.node(splat.inner)!;
				break;
			}
		case LAMBDA_EXPR:
			{
				LambdaExpr* lambda = node.as(LambdaExpr);
				walk.opt(lambda.return_type)!;
				walk.all(lambda.params)!;
				walk.all(lambda.attributes)!;
				walk.node(lambda.body)!;
				break;
			}
		case RANGE_EXPR:
			{
				RangeExpr* range = node.as(RangeExpr);
				walk.opt(range.start)!;
				walk.opt(range.end)!;
				break;
			}
		case CT_DEFINED_EXPR:
			{
				CtDefinedExpr* def = node.as(CtDefinedExpr);
				walk.all(def.expr_list)!;
				break;
			}
		case CT_REFLECT_EXPR:
			{
				CtReflectExpr* ref = node.as(CtReflectExpr);
				walk.node(ref.inner_expr)!;
				break;
			}
		case CT_STRINGIFY_EXPR:
			{
				CtStringifyExpr* str = node.as(CtStringifyExpr);
				walk.node(str.inner_expr)!;
				break;
			}
		case CT_EMBED_EXPR:
			{
				CtEmbedExpr* embed = node.as(CtEmbedExpr);
				walk.node(embed.path)!;
				walk.opt(embed.limit)!;
				break;
			}
		case CT_FEATURE_EXPR:
			{
				CtFeatureExpr* feat = node.as(CtFeatureExpr);
				walk.all(feat.expr_list)!;
				break;
			}
		case CT_EVAL_EXPR:
			{
				CtEvalExpr* ev = node.as(CtEvalExpr);
				walk.node(ev.inner_expr)!;
				break;
			}
		case LENGTHOF_EXPR:
			{
				LengthofExpr* len = node.as(LengthofExpr);
				walk.node(len.inner_expr)!;
				break;
			}
		case OPTIONAL_EXPR:
			{
				OptionalExpr* opt = node.as(OptionalExpr);
				walk.node(opt.inner_expr)!;
				break;
			}
		case MAYBE_DEREF_EXPR:
			{
				MaybeDerefExpr* md = node.as(MaybeDerefExpr);
				walk.node(md.left)!;
				break;
			}
		case GENERIC_IDENT_EXPR:
			{
				GenericIdentExpr* gi = node.as(GenericIdentExpr);
				walk.node(gi.left)!;
				walk.all(gi.exprs)!;
				break;
			}
		case EVAL_NAMED_ARG_EXPR:
			{
				EvalNamedArgExpr* ena = node.as(EvalNamedArgExpr);
				walk.node(ena.name)!;
				walk.node(ena.value)!;
				break;
			}
		case CONTRACT_EXPR:
			{
				ContractExpr* ce = node.as(ContractExpr);
				walk.opt(ce.pinpoint)!;
				walk.node(ce.exprs)!;
				walk.opt(ce.expr_string)!;
				break;
			}
		case VASPLAT_EXPR:
			{
				VasplatExpr* ve = node.as(VasplatExpr);
				walk.opt(ve.range_expr)!;
				break;
			}
		case VAARG_EXPR:
			{
				VaargExpr* ve = node.as(VaargExpr);
				walk.opt(ve.expr)!;
				break;
			}
		default:
			break;
	}
}
