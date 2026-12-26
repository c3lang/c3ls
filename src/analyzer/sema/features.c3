module analyzer::sema::query;
import analyzer, std::collections::list;

<*
 Module section declaration of `sf` that contains `loc`, or null before the first one.
*>
fn Node*? section_node_at(SourceFile* sf, Location loc)
{
	sz index = section_at(sf, loc);
	return index >= 0 ? sf.ast.statements[sf.ast.module_decls[index]] : NOT_FOUND~;
}

<*
 Whether `decl` or its module section carries a `@feat`.
*>
fn bool has_feat(AnalyzerContext* context, Node* decl)
{
	return cursor::has_attribute(decl, FEAT, null) || (cursor::has_attribute(section_node_at(source_file::file_of(context, decl), decl.range.start), FEAT, null) ?? false);
}

<*
 The `@feat` attributes deciding whether `decl` is compiled: its own and its module section's.
*>
fn void feat_attributes(AnalyzerContext* context, Node* decl, List{AttributeDecl*}* out)
{
	Node*? section = section_node_at(source_file::file_of(context, decl), decl.range.start);
	if (try section && section != decl) push_feat_attributes(section, out);
	push_feat_attributes(decl, out);
}

fn void push_feat_attributes(Node* owner, List{AttributeDecl*}* out) @local
{
	foreach (attr : cursor::attributes(owner))
	{
		if (attr && attr.kind == ATTRIBUTE_DECL && attr.as(AttributeDecl).attribute_kind == FEAT) out.push(attr.as(AttributeDecl));
	}
}

<*
 Whether `feature` is in `features`, enabled for code in `caller`, or derived
 by its `$featdef` from features that hold.
 `resolving` holds the derived features being evaluated; a cycle never holds.
*>
fn bool has_feature(AnalyzerContext* context, String[] features, SourceFile* caller, String feature, List{String}* resolving = null)
{
	if (array::contains(features, feature) || array::contains(context::features_of(context, caller), feature)) return true;
	Node*? def = featdef_of(context, feature);
	if (catch def) return false;
	FeatdefDecl* fd = def.as(FeatdefDecl);
	Node*? value = fd.value.get();
	if (catch value) return false;
	List{String} chain;
	if (!resolving)
	{
		chain.tinit();
		resolving = &chain;
	}
	if (array::contains(resolving.array_view(), feature)) return false;
	resolving.push(feature);
	defer (void)resolving.pop();
	return feature_list_holds(context, features, caller, value, resolving) ?? false;
}

excuse { NOT_A_FEATURE_LIST }

<*
 The first `$featdef` of `name`.
*>
fn Node*? featdef_of(AnalyzerContext* context, String name)
{
	DeclInfo* def = context.registry.features.get(name) ?? null;
	if (!def) return NOT_FOUND~;
	while (def.next) def = def.next;
	return def.node;
}

<*
 Whether `node` is in a feature list: the arguments of `@feat` or `$feat`,
 or the value of a derived `$featdef`.
*>
fn bool in_feature_list(SourceFile* sf, Node* node)
{
	foreach_r (ancestor : ancestors_of(sf, node))
	{
		switch (ancestor.kind)
		{
			case CT_FEATURE_EXPR: return true;
			case ATTRIBUTE_DECL: return ancestor.as(AttributeDecl).attribute_kind == FEAT;
			case FEATDEF_DECL: return ancestor.as(FeatdefDecl).value.contains(node.range.start);
			default: break;
		}
	}
	return false;
}

<*
 Whether `name` is a c3c built-in feature or declared with `$featdef`.
*>
fn bool is_declared_feature(AnalyzerContext* context, String name)
{
	return @ok(BuiltinFeature::lookup_field(name, name)) || context.registry.features.has_key(name);
}

<*
 What evaluating a feature list reports, in the context's current file.
 - `errors`: c3c's errors on what is no feature list
 - `notes`: c3c's deprecation of names neither built in, set nor declared
*>
bitstruct FeatureReport : char
{
	bool errors;
	bool notes;
}

<*
 Value of the feature list `expr` of a `@feat` or `$feat`, as c3c evaluates
 it: uppercase feature names without a path, combined with `&`, `|`, `!` and
 parentheses. Anything else is an error in c3c, `report`ed as c3c does, and
 NOT_A_FEATURE_LIST here.
*>
fn bool? feature_list_holds(AnalyzerContext* context, String[] features, SourceFile* caller, Node* expr, List{String}* resolving = null, FeatureReport report = {})
{
	if (!expr) return NOT_A_FEATURE_LIST~;
	switch (expr.kind)
	{
		case IDENT_EXPR:
			IdentExpr* ie = expr.as(IdentExpr);
			String name = ie.ident.text;
			if (!name.len || !name[0].is_upper() || !lexer::is_all_upper(name))
			{
				if (report.errors) diagnostics::error(context, expr.range, "A feature name was expected here, features are all uppercase, like 'FOO'.");
				return NOT_A_FEATURE_LIST~;
			}
			if (@ok(ie.path_expr.get()))
			{
				if (report.errors) diagnostics::error(context, expr.range, "A feature name cannot have a path, did you want to use `@if` instead?");
				return NOT_A_FEATURE_LIST~;
			}
			bool holds = has_feature(context, features, caller, name, resolving);
			if (report.notes && !holds && !is_declared_feature(context, name))
			{
				diagnostics::diagnose(context, expr.range, NOTE, "This feature has not been defined, use $featdef to define it. Checking for a feature without defining it is deprecated.");
			}
			return holds;
		case UNARY_EXPR:
			UnaryExpr* ue = expr.as(UnaryExpr);
			if (ue.operator != UNARYOP_NOT) break;
			return !feature_list_holds(context, features, caller, ue.expr, resolving, report)!;
		case BINARY_EXPR:
			BinaryExpr* be = expr.as(BinaryExpr);
			if (be.op != OP_BIT_AND && be.op != OP_BIT_OR) break;
			bool left = feature_list_holds(context, features, caller, be.left, resolving, report)!;
			bool right = feature_list_holds(context, features, caller, be.right, resolving, report)!;
			return be.op == OP_BIT_AND ? left && right : left || right;
		case GROUP_EXPR:
			return feature_list_holds(context, features, caller, expr.as(GroupExpr).inner, resolving, report);
		default:
			break;
	}
	if (report.errors) diagnostics::error(context, expr.range, "One or more feature names were expected here, like '@feat(MY_FEATURE)'. Arbitrary expressions are only valid when using `@if`.");
	return NOT_A_FEATURE_LIST~;
}

<*
 Whether one of the feature lists `exprs`, alternatives as in `@feat(A, B)`,
 holds. Like c3c, the first list that holds decides, and an invalid list
 before it makes the whole attribute fail.
*>
fn bool any_feature_list_holds(AnalyzerContext* context, String[] features, SourceFile* caller, NodeArray exprs, FeatureReport report = {})
{
	foreach (expr : exprs)
	{
		bool? holds = feature_list_holds(context, features, caller, expr, null, report);
		if (catch holds) return false;
		if (holds) return true;
	}
	return false;
}

<*
 Whether `decl` is compiled with `features` for code in `caller`: every
 `@feat` on it and on its module section holds. Arguments of one `@feat` are
 alternatives.
*>
fn bool feat_enabled_with(AnalyzerContext* context, String[] features, SourceFile* caller, Node* decl)
{
	List{AttributeDecl*} attrs;
	attrs.tinit();
	feat_attributes(context, decl, &attrs);
	foreach (attr : attrs)
	{
		if (!any_feature_list_holds(context, features, caller, attr.exprs)) return false;
	}
	return true;
}

<*
 Whether `decl` is compiled for the context's target, for code in `caller`.
 @param [&in] context
*>
fn bool feat_enabled(AnalyzerContext* context, SourceFile* caller, Node* decl) => feat_enabled_with(context, context.features, caller, decl);

struct FeatureName
{
	IdentExpr* ident;
	bool negated;
}

<*
 Names in the feature list `expr`, each with whether it is negated, added to `out`.
*>
fn void feature_names(Node* expr, List{FeatureName}* out, bool negated = false)
{
	if (!expr) return;
	switch (expr.kind)
	{
		case IDENT_EXPR:
			IdentExpr* ie = expr.as(IdentExpr);
			if (ie.ident) out.push({ ie, negated });
		case UNARY_EXPR:
			feature_names(expr.as(UnaryExpr).expr, out, !negated);
		case BINARY_EXPR:
			feature_names(expr.as(BinaryExpr).left, out, negated);
			feature_names(expr.as(BinaryExpr).right, out, negated);
		case GROUP_EXPR:
			feature_names(expr.as(GroupExpr).inner, out, negated);
		default:
			break;
	}
}

<*
 Feature lists of the `$if $feat(...)` and `$case $feat(...)` branches around `loc`, added to `out`.
*>
fn void branch_features(SourceFile* sf, Location loc, List{CtFeatureExpr*}* out)
{
	Node*? at = node_at(sf, loc);
	if (catch at) return;
	foreach (node : ancestors_of(sf, at))
	{
		switch (node.kind)
		{
			case CT_IF_STMT:
				CtIfStmt* ct_if = node.as(CtIfStmt);
				if (ct_if.expr.kind != CT_FEATURE_EXPR) break;
				foreach (stmt : ct_if.then_stmts)
				{
					if (stmt && stmt.range.contains(loc)) out.push(ct_if.expr.as(CtFeatureExpr));
				}
			case CT_SWITCH_STMT:
				foreach (case_node : node.as(CtSwitchStmt).cases)
				{
					if (!case_node || case_node.kind != CASE_STMT || !case_node.range.contains(loc)) continue;
					Node* expr = case_node.as(CaseStmt).expr;
					if (expr && expr.kind == CT_FEATURE_EXPR) out.push(expr.as(CtFeatureExpr));
				}
			default:
				break;
		}
	}
}

<*
 Whether `code` is compiled with `features` for `sf`, inside the `$feat` branches `branches`.
*>
fn bool code_holds(AnalyzerContext* context, String[] features, SourceFile* sf, Node* code, CtFeatureExpr*[] branches)
{
	if (!feat_enabled_with(context, features, sf, code)) return false;
	foreach (branch : branches)
	{
		if (!any_feature_list_holds(context, features, sf, branch.expr_list)) return false;
	}
	return true;
}

<*
 Feature sets the code at `loc` in `sf` may be compiled with: the target's
 when that code is compiled for it, else those of every c3c target that
 compiles it, as Linux and macOS for AARCH64 code seen on x86_64. Features
 the code's `@feat`, and the `$if $feat`/`$case $feat` branches around it,
 ask for that no c3c target defines, such as WAYLAND, are assumed set, the
 target being tried first.
*>
fn String[][] platform_feature_sets(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	List{String[]} sets;
	sets.tinit();
	// A module declaration stands for its section.
	Node*? code = enclosing_top_level(sf, loc);
	if (try top = code && top.kind == MODULE_DECL) code = NOT_FOUND~;
	code = code ?? section_node_at(sf, loc);
	List{CtFeatureExpr*} branches;
	branches.tinit();
	if (catch code)
	{
		sets.push(context.features);
		return sets.array_view();
	}
	branch_features(sf, loc, &branches);
	if (code_holds(context, context.features, sf, code, branches.array_view()))
	{
		sets.push(context.features);
		return sets.array_view();
	}
	List{AttributeDecl*} attrs;
	attrs.tinit();
	feat_attributes(context, code, &attrs);
	List{FeatureName} named;
	named.tinit();
	foreach (attr : attrs)
	{
		foreach (expr : attr.exprs) feature_names(expr, &named);
	}
	foreach (branch : branches)
	{
		foreach (expr : branch.expr_list) feature_names(expr, &named);
	}
	List{String} custom;
	custom.tinit();
	foreach (name : named)
	{
		if (name.negated) continue;
		String feature = name.ident.ident.text;
		bool defined;
		foreach (target_info : arch::C3C_TARGETS)
		{
			if (array::contains(target_info.features, feature))
			{
				defined = true;
				break;
			}
		}
		if (!defined && !array::contains(custom.array_view(), feature)) custom.push(feature);
	}

	List{String} with_custom;
	with_custom.tinit();
	with_custom.push_all(context.features);
	with_custom.push_all(custom.array_view());
	if (custom.len() && code_holds(context, with_custom.array_view(), sf, code, branches.array_view()))
	{
		sets.push(with_custom.array_view());
		return sets.array_view();
	}
	foreach (assume : (bool[2]){ true, false })
	{
		foreach (target_info : arch::C3C_TARGETS)
		{
			List{String} features;
			features.tinit();
			features.push_all(target_info.features);
			if (assume) features.push_all(custom.array_view());
			if (code_holds(context, features.array_view(), sf, code, branches.array_view())) sets.push(features.array_view());
		}
		if (sets.len()) return sets.array_view();
	}
	sets.push(context.features);
	return sets.array_view();
}

<*
 Entries of the variant chain `head` best first for code at `loc` in `sf`:
 variants compiled for a platform that code is written for, then those
 compiled for the target, then the rest, each group in chain order.
*>
fn DeclInfo*[] ranked(AnalyzerContext* context, SourceFile* sf, Location loc, DeclInfo* head)
{
	List{DeclInfo*} entries;
	entries.tinit();
	add_chain(&entries, head);
	return rank_entries(context, sf, loc, entries.array_view());
}

fn void add_chain(List{DeclInfo*}* out, DeclInfo* head)
{
	for (DeclInfo* entry = head; entry; entry = entry.next) out.push(entry);
}

<*
 `entries` in the order `ranked` gives.
*>
fn DeclInfo*[] rank_entries(AnalyzerContext* context, SourceFile* sf, Location loc, DeclInfo*[] entries)
{
	bool conditional;
	foreach (entry : entries)
	{
		conditional = entry.node && has_feat(context, entry.node);
		if (conditional) break;
	}
	if (!conditional || !sf) return entries;
	List{DeclInfo*} out;
	out.tinit(entries.len);
	String[][] platforms = platform_feature_sets(context, sf, loc);
	for (int rank = 2; rank >= 0; rank--)
	{
		foreach (entry : entries)
		{
			if (variant_rank(context, sf, platforms, entry.node) == rank) out.push(entry);
		}
	}
	return out.array_view();
}

<*
 2 when `node` is compiled with one of the feature sets `platforms` of
 platform code, 1 when compiled for the target, 0 otherwise.
*>
fn int variant_rank(AnalyzerContext* context, SourceFile* sf, String[][] platforms, Node* node)
{
	if (!node) return 0;
	if (platforms[0].ptr != context.features.ptr)
	{
		foreach (features : platforms)
		{
			if (feat_enabled_with(context, features, sf, node)) return 2;
		}
	}
	return feat_enabled(context, sf, node) ? 1 : 0;
}

<*
 Whether `decl` is compiled for a platform the code at `loc` in `sf` is built
 for. `platforms` keeps the platform feature sets of that code once computed.
*>
fn bool compiled_for(AnalyzerContext* context, SourceFile* sf, Location loc, Node* decl, String[][]* platforms)
{
	if (!has_feat(context, decl)) return true;
	if (!platforms.len) *platforms = platform_feature_sets(context, sf, loc);
	return variant_rank(context, sf, *platforms, decl) > 0;
}

<*
 The variants of the platform-specific declaration `decl`, itself first,
 that the code at `loc` in `sf` may be compiled with; `decl` alone when
 that code is compiled for the target.
 @param [&inout] out
*>
fn void usable_variants(AnalyzerContext* context, SourceFile* sf, Location loc, Node* decl, List{Node*}* out)
{
	out.push(decl);
	if (!sf || !has_feat(context, decl)) return;
	String[][] platforms = platform_feature_sets(context, sf, loc);
	if (platforms[0].ptr == context.features.ptr) return;
	List{Node*} variants;
	variants.tinit();
	platform_variants(context, decl, &variants);
	foreach (variant : variants)
	{
		if (variant != decl && variant_rank(context, sf, platforms, variant) == 2) out.push(variant);
	}
}

<*
 Runs `body` for each declaration registered in `map` under `name`, following the entries' `next` chain.
*>
macro @each_declaration(#map, String name; @body(entry))
{
	for (var entry = #map.get(name) ?? ($Typeof(#map.get(name)!!))null; entry; entry = entry.next) @body(entry);
}

<*
 Every platform variant of `decl`: the declarations of the same name in its
 module, of the same kind, and for a method of the same receiver type. Adds
 nothing when `decl` has no other variant.
 @param [&in] context
*>
fn void platform_variants(AnalyzerContext* context, Node* decl, List{Node*}* out)
{
	if (!decl) return;
	SourceFile*? sf = source_file::file_of(context, decl);
	if (catch sf) return;
	String name = cursor::spelling(decl, tmem);
	if (!name.len) return;
	String qname = string::tformat("%s::%s", get_module_name_at_location(sf, decl.range.start), name.strip_prefix("@"));
	List{Node*} found;
	found.tinit();
	if (try receiver = receiver_type_expr(decl))
	{
		String receiver_name = cursor::raw_type_identifier(receiver) ?? "";
		@each_declaration(context.registry.methods_by_type, receiver_name; DeclInfo* m)
		{
			if (m.node.kind == decl.kind && cursor::spelling(m.node, tmem) == name && (cursor::raw_type_identifier(receiver_type_expr(m.node)) ?? "") == receiver_name) found.push(m.node);
		};
	}
	else
	{
		switch (decl.kind)
		{
			case FN_DECL:
				@each_declaration(context.registry.functions, qname; DeclInfo* f)
				{
					if (!@ok(receiver_type_expr(f.node))) found.push(f.node);
				};
			case MACRO_DECL:
				@each_declaration(context.registry.macros, qname; DeclInfo* f)
				{
					if (!@ok(receiver_type_expr(f.node))) found.push(f.node);
				};
			default:
				@each_declaration(context.registry.types, qname; DeclInfo* t)
				{
					if (t.node.kind == decl.kind) found.push(t.node);
				};
		}
	}
	if (found.len() > 1) out.push_all(found.array_view());
}

<*
 Whether every `@if` on the method `decl` holds for a receiver of type
 `target`, such as `List{int}`. A condition that cannot be evaluated holds.
*>
fn bool if_conditions_hold(AnalyzerContext* context, Node* decl, Type* target)
{
	Type*[] args = target && target.kind == TYPE_NAMED ? target.args : {};
	CtCondition condition = { context, decl, { generic_param_types(context, decl), args } };
	foreach (attr : cursor::attributes(decl))
	{
		if (!attr || attr.kind != ATTRIBUTE_DECL || attr.as(AttributeDecl).attribute_kind != IF) continue;
		foreach (expr : attr.as(AttributeDecl).exprs)
		{
			if (!(condition.value(expr, 0) ?? true)) return false;
		}
	}
	return true;
}

<*
 An `@if` condition of `decl`, with the generic parameters of `decl` bound to `args`.
*>
struct CtCondition
{
	AnalyzerContext* context;
	Node* decl;
	GenericBinding binding;
}

<*
 Value of the condition `expr`: booleans, `!`, `&&`, `||`, constants of the
 module section of `decl` and `Type::kind` compared with a kind name.
*>
fn bool? CtCondition.value(&self, Node* expr, int depth)
{
	if (depth > MAX_ALIAS_DEPTH) return NOT_FOUND~;
	switch (expr.kind)
	{
		case LITERAL_EXPR:
			LiteralExpr* lit = expr.as(LiteralExpr);
			if (lit.literal_kind != BOOL_LITERAL) return NOT_FOUND~;
			return lit.boolean;
		case GROUP_EXPR:
			return self.value(expr.as(GroupExpr).inner, depth);
		case UNARY_EXPR:
			UnaryExpr* ue = expr.as(UnaryExpr);
			if (ue.operator != UNARYOP_NOT) return NOT_FOUND~;
			return !self.value(ue.expr, depth)!;
		case BINARY_EXPR:
			BinaryExpr* be = expr.as(BinaryExpr);
			switch (be.op)
			{
				case OP_AND:
				case OP_OR:
					// `true` decides `||` and `false` decides `&&`, even when the other side is unknown.
					bool decisive = be.op == OP_OR;
					bool? left = self.value(be.left, depth);
					bool? right = self.value(be.right, depth);
					if ((left ?? !decisive) == decisive || (right ?? !decisive) == decisive) return decisive;
					if (!@ok(left) || !@ok(right)) return NOT_FOUND~;
					return !decisive;
				case OP_EQ:
				case OP_NE:
					if (be.right.kind != IDENT_EXPR) return NOT_FOUND~;
					String kind = self.kind_of(be.left)!;
					return (kind == be.right.as(IdentExpr).ident.text) == (be.op == OP_EQ);
				default:
					return NOT_FOUND~;
			}
		case IDENT_EXPR:
			IdentExpr* ie = expr.as(IdentExpr);
			if (@ok(ie.path_expr.get())) return NOT_FOUND~;
			return self.value(self.constant(ie.ident.text)!, depth + 1);
		default:
			return NOT_FOUND~;
	}
}

<*
 `TypeKind` name of `T` in the condition `T::kind`.
 @param [&in] expr
*>
fn String? CtCondition.kind_of(&self, Node* expr)
{
	if (expr.kind != ACCESS_EXPR) return NOT_FOUND~;
	AccessExpr* acc = expr.as(AccessExpr);
	if (acc.access_kind != STATIC || acc.member.spelling() != "kind" || acc.left.kind != TYPE_EXPR) return NOT_FOUND~;
	return type_kind_name(self.context, substitute(self.context, resolve_in_place(self.context, acc.left), self.binding));
}

<*
 Value of the constant `name` declared in the module section of `decl`.
*>
fn Node*? CtCondition.constant(&self, String name)
{
	SourceFile* sf = source_file::file_of(self.context, self.decl)!;
	sz section = section_at(sf, self.decl.range.start);
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind != VAR_DECL || section_at(sf, stmt.range.start) != section) continue;
		VarDecl* vd = stmt.as(VarDecl);
		if (vd.var_flags.is_const && vd.name.is(name)) return vd.init_expr.get();
	}
	return NOT_FOUND~;
}

<*
 `TypeKind` name of `type`, as `Type::kind` gives it, when known.
*>
fn String? type_kind_name(AnalyzerContext* context, Type* type) @local
{
	Type* canonical_type = canonical(context, type);
	if (!canonical_type) return NOT_FOUND~;
	switch (canonical_type.kind)
	{
		case TYPE_POINTER: return "POINTER";
		case TYPE_OPTIONAL: return "OPTIONAL";
		case TYPE_SLICE: return "SLICE";
		case TYPE_VECTOR: return "VECTOR";
		case TYPE_ARRAY: return "ARRAY";
		case TYPE_VOID: return "VOID";
		case TYPE_BOOL: return "BOOL";
		case TYPE_I8: case TYPE_I16: case TYPE_I32: case TYPE_I64: case TYPE_I128:
		case TYPE_SZ: case TYPE_IPTR: return "SIGNED_INT";
		case TYPE_U8: case TYPE_U16: case TYPE_U32: case TYPE_U64: case TYPE_U128:
		case TYPE_USZ: case TYPE_UPTR: return "UNSIGNED_INT";
		case TYPE_F16: case TYPE_BF16: case TYPE_F32: case TYPE_F64: return "FLOAT";
		case TYPE_TYPEID: return "TYPEID";
		case TYPE_ANY: return "ANY";
		case TYPE_FAULT: return "FAULT";
		case TYPE_STRING: return "TYPEDEF";
		case TYPE_NAMED:
			Node* decl = decl_of(context, canonical_type)!;
			switch (decl.kind)
			{
				case STRUCT_DECL:
					StructDecl* sd = decl.as(StructDecl);
					return sd.is_union ? "UNION" : sd.is_bitstruct ? "BITSTRUCT" : "STRUCT";
				case ENUM_DECL: return decl.as(EnumDecl).is_constdef ? "CONSTDEF" : "ENUM";
				case TYPEDEF_DECL: return "TYPEDEF";
				case INTERFACE_DECL: return "INTERFACE";
				default: return NOT_FOUND~;
			}
		default:
			return NOT_FOUND~;
	}
}
