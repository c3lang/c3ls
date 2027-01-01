module analyzer::sema::query;
import analyzer, std::collections::list;

<*
 Generic parameters and the types bound to them.
*>
struct GenericBinding
{
	Type*[] params;
	Type*[] args;
}

<*
 Module `decl` is declared in.
*>
fn String module_of(AnalyzerContext* context, Node* decl)
{
	SourceFile*? sf = source_file::file_of(context, decl);
	if (catch sf) return "";
	return get_module_name_at_location(sf, decl.range.start);
}

<*
 `module::name` of the declaration `decl`.
 @param [&in] decl
*>
fn String qualified_name(AnalyzerContext* context, Node* decl)
{
	Ident*? name = cursor::decl_name(decl);
	if (catch name) return "";
	return string::tformat("%s::%s", module_of(context, decl), name.text);
}

<*
 The generic parameters of `decl` as types; none when it is not generic.
*>
fn Type*[] generic_param_types(AnalyzerContext* context, Node* decl)
{
	ScopedGenerics? group = generic_params(context, decl);
	if (catch group) return {};
	String owner = group.owner_name(context);
	List{Type*} params;
	params.tinit();
	foreach (param : group.generics.params)
	{
		params.push(context.lookup.generic_param(owner, generic_param_name(param)));
	}
	return params.array_view();
}

<*
 The generic parameters of the instance `type` bound to its arguments.
 @param [&in] type
*>
fn GenericBinding binding_of(AnalyzerContext* context, Type* type)
{
	if (type.kind != TYPE_NAMED || !type.args.len) return {};
	Node*? decl = decl_of(context, type);
	if (catch decl) return {};
	return { generic_param_types(context, decl), type.args };
}

<*
 The generic arguments of `owner`, bound to the parameter names `member` uses. A method can name them differently than
 its type, when it is declared on an alias with its own parameters.
 @param [&in] member
 @param [&in] owner
*>
fn GenericBinding member_binding_of(AnalyzerContext* context, Node* member, Type* owner)
{
	Node*? receiver = receiver_type_expr(member);
	if (catch receiver) return binding_of(context, owner);
	Type* target = canonical(context, owner);
	if (!target || (target.kind == TYPE_NAMED && !target.args.len)) return {};
	foreach (declared : possible_types(context, resolve_in_place(context, receiver)))
	{
		if (!receiver_fits(context, declared, target, any_element: true)) continue;
		List{Type*} params;
		List{Type*} args;
		params.tinit();
		args.tinit();
		bind_params(context, declared, target, &params, &args);
		return { params.array_view(), args.array_view() };
	}
	return {};
}

<*
 Matches `pattern` against `type`, and collects each generic parameter with its argument.
 @param [&inout] params
 @param [&inout] args
*>
fn void bind_params(AnalyzerContext* context, Type* pattern, Type* type, List{Type*}* params, List{Type*}* args) @local
{
	pattern = canonical(context, pattern);
	if (!pattern || !type) return;
	if (pattern.kind == TYPE_GENERIC_PARAM)
	{
		if (params.contains(pattern)) return;
		params.push(pattern);
		args.push(type);
		return;
	}
	type = canonical(context, type);
	if (!type || pattern.kind != type.kind) return;
	if (pattern.kind != TYPE_NAMED) bind_params(context, pattern.inner, type.inner, params, args);
	foreach (idx, arg : pattern.args)
	{
		if (idx < type.args.len) bind_params(context, arg, type.args[idx], params, args);
	}
}

<*
 `len` in the form `Type` stores it.
*>
fn String len_text(sz len) => string::tformat("%d", len);

<*
 `type` with the parameters of `binding` replaced by their arguments; null when it is built on an unknown one.
*>
fn Type* substitute(AnalyzerContext* context, Type* type, GenericBinding binding)
{
	if (!type || !binding.params.len) return type;
	Lookup* lookup = &context.lookup;
	switch (type.kind)
	{
		case TYPE_GENERIC_PARAM:
			foreach (idx, param : binding.params)
			{
				if (param == type) return idx < binding.args.len ? binding.args[idx] : type;
			}
			return type;
		case TYPE_NAMED:
			if (!type.args.len) return type;
			return lookup.instance(type.inner, substitute_all(context, type.args, binding));
		case TYPE_POINTER:
		case TYPE_SLICE:
		case TYPE_OPTIONAL:
		case TYPE_ARRAY:
		case TYPE_VECTOR:
		case TYPE_FUNCTION:
			break;
		default:
			return type;
	}
	Type* inner = substitute(context, type.inner, binding);
	if (!inner) return null;
	switch (type.kind)
	{
		case TYPE_POINTER:  return lookup.pointer_to(inner);
		case TYPE_SLICE:    return lookup.slice_of(inner);
		case TYPE_OPTIONAL: return lookup.optional_of(inner);
		case TYPE_ARRAY:    return lookup.array_of(inner, type.len);
		case TYPE_VECTOR:   return lookup.vector_of(inner, type.len, type.simd);
		default:            return lookup.function(inner, substitute_all(context, type.args, binding), type.variadic);
	}
}

fn Type*[] substitute_all(AnalyzerContext* context, Type*[] types, GenericBinding binding)
{
	Type*[] out = alloc::new_array(tmem, Type*, types.len);
	foreach (idx, type : types) out[idx] = substitute(context, type, binding);
	return out;
}

<*
 The generic parameter `name` in scope at `loc`, or null.
*>
fn Type* generic_param_at(AnalyzerContext* context, SourceFile* sf, Location loc, String name) @local
{
	foreach (scoped : generics_in_scope(context, sf, loc))
	{
		if (!@ok(find_generic_param(scoped.generics, name))) continue;
		return context.lookup.generic_param(scoped.owner_name(context), name);
	}
	return null;
}

<*
 The type `decl` declares, named at `loc` of `sf`. A generic type named without arguments where its own
 parameters are in scope, as `Box` inside `module box <Type>`, is its instance on those parameters.
 @param [&in] decl
*>
fn Type* type_of_decl(AnalyzerContext* context, Node* decl, SourceFile* sf = null, Location loc = { -1, -1 })
{
	Ident*? name = cursor::decl_name(decl);
	if (catch name) return null;
	Type* named = context.lookup.named(qualified_name(context, decl), name.text);
	ScopedGenerics? group = generic_params(context, decl);
	if (catch group) return named;
	foreach (scoped : generics_in_scope(context, sf, loc))
	{
		if (scoped.generics == group.generics) return context.lookup.instance(named, generic_param_types(context, decl));
	}
	return named;
}

<*
 The type the type expression `node` names at `loc` of `sf`; null when unknown.
*>
fn Type* resolve(AnalyzerContext* context, SourceFile* sf, Node* node, Location loc = { -1, -1 })
{
	if (!node || node.kind != TYPE_EXPR) return null;
	TypeExpr* te = node.as(TypeExpr);
	if (loc.line < 0) loc = node.range.start;
	Type* shape = resolve_shape(context, sf, te, loc);
	if (te.type_kind == TYPE_IDENTIFIER && context.expansion && context.expansion.covers(sf, loc)) shape = in_use(context, shape);
	return shape && te.optional ? context.lookup.optional_of(shape) : shape;
}

<*
 The type of `node`, resolved where it is written.
*>
fn Type* resolve_in_place(AnalyzerContext* context, Node* node)
{
	if (!node) return null;
	return resolve(context, source_file::file_of(context, node) ?? null, node, node.range.start);
}

fn Type* resolve_shape(AnalyzerContext* context, SourceFile* sf, TypeExpr* te, Location loc) @local
{
	Lookup* lookup = &context.lookup;
	switch (te.type_kind)
	{
		case TYPE_IDENTIFIER:
			Ident*? name = te.unresolved.name.get();
			if (catch name) return null;
			Node*? path    = te.unresolved.path.get();
			String written = name.text;
			if (try path)
			{
				written = string::tformat("%s%s", path.as(PathExpr).path.text, name.text);
			}
			else
			{
				if (try builtin = lookup.types.get(name.text)) return builtin;
				if (Type* param = generic_param_at(context, sf, loc, name.text)) return param;
				// A compile-time type parameter, `$Type`, belongs to the macro declaring it.
				if (name.text.starts_with("$") && sf)
				{
					if (context.expansion && context.expansion.covers(sf, loc))
					{
						CtEvaluator evaluator = { .context = context, .sf = sf };
						return evaluator.variable(name.text, loc).named_type() ?? null;
					}
					if (try owner = enclosing_top_level(sf, loc)) return lookup.generic_param(qualified_name(context, owner), name.text);
				}
			}
			if (try decl = find_type_node_in_context(context, sf, written, loc)) return type_of_decl(context, decl, sf, loc);
			// An unknown type keeps its name for display.
			return lookup.named(written, name.text);
		case TYPE_POINTER:
			Type* inner = resolve(context, sf, te.modify.base, loc);
			return inner ? lookup.pointer_to(inner) : null;
		case TYPE_SLICE:
			Type* inner = resolve(context, sf, te.modify.base, loc);
			return inner ? lookup.slice_of(inner) : null;
		case TYPE_ARRAY:
			Type* inner = resolve(context, sf, te.array.base, loc);
			return inner ? lookup.array_of(inner, te.array.len_expr.spelling(tmem) ?: "*") : null;
		case TYPE_VECTOR:
			Type* inner = resolve(context, sf, te.array.base, loc);
			return inner ? lookup.vector_of(inner, te.array.len_expr.spelling(tmem) ?: "*", te.array.simd) : null;
		case TYPE_GENERIC:
			Type* base = resolve(context, sf, te.generic.base, loc);
			if (!base) return null;
			Type*[] args = alloc::new_array(tmem, Type*, te.generic.params.len);
			foreach (idx, arg : te.generic.params) args[idx] = resolve_argument(context, sf, arg, loc);
			return lookup.instance(base.generic_base(), args);
		case TYPE_TYPEOF:
			return type_of(context, sf, te.expr, loc);
		case TYPE_TYPEFROM:
			return ct_value(context, sf, te.expr).named_type() ?? null;
		case TYPE_FUNCTION:
			return function_type_of(context, sf, te.func.ret_type, te.func.params, loc);
	}
}

<*
 The function type returning `ret_type` and taking `params`, as written at `loc` of `sf`; null when a
 parameter's type is unknown.
*>
fn Type* function_type_of(AnalyzerContext* context, SourceFile* sf, Node* ret_type, NodeArray params, Location loc)
{
	Type* ret = resolve(context, sf, ret_type, loc) ?: context.lookup.builtin(VOID);
	List{Type*} param_types;
	param_types.tinit();
	foreach (param : params)
	{
		if (!param || param.kind != VAR_DECL) continue;
		Type* param_type = resolve(context, sf, param.as(VarDecl).type.get() ?? null, loc);
		if (!param_type) return null;
		param_types.push(param_type);
	}
	return context.lookup.function(ret, param_types.array_view(), false);
}

<*
 A generic argument: a type, or a value as written.
*>
fn Type* resolve_argument(AnalyzerContext* context, SourceFile* sf, Node* arg, Location loc)
{
	if (!arg) return null;
	if (arg.kind == TYPE_EXPR) return resolve(context, sf, arg, loc);
	return context.lookup.constant(cursor::spelling(arg, tmem));
}

<*
 The declaration of the named type `type`, or of the generic type `type` is an instance of; null for any other
 type. Among platform variants, the one `sf` compiles at `loc` comes first.
 @return? NOT_FOUND
*>
fn Node*? decl_of(AnalyzerContext* context, Type* type, SourceFile* sf = null, Location loc = { -1, -1 })
{
	if (!type) return NOT_FOUND~;
	Type* base = type.generic_base();
	if (base.kind != TYPE_NAMED) return NOT_FOUND~;
	if (Type* outer = base.outer())
	{
		Node* holder = decl_of(context, outer, sf, loc)!;
		Node* child  = cursor::find_member_in_type(holder, base.name)!;
		return child.kind == STRUCT_DECL ? child : NOT_FOUND~;
	}
	foreach (entry : ranked(context, sf, loc, context.registry.types.get(base.qname) ?? null))
	{
		if (entry.node) return entry.node;
	}
	return NOT_FOUND~;
}

<*
 Types the alias or typedef `type` stands for at `loc` of `sf`, generic arguments bound. For a ternary, the
 chosen type is first, then any other possible one.
*>
fn List{Type*} alias_target_types(AnalyzerContext* context, Type* type, SourceFile* sf = null, Location loc = { -1, -1 })
{
	List{Type*} out;
	out.tinit(2);
	Node*? decl = decl_of(context, type, sf, loc);
	if (catch decl) return out;
	GenericBinding binding = binding_of(context, type);
	switch (decl.kind)
	{
		case TYPEDEF_DECL:
			Type* base = resolve_in_place(context, decl.as(TypedefDecl).base_type.get() ?? null);
			if (Type* target = substitute(context, base, binding)) out.push(target);
		case ALIAS_DECL:
			Node*? target = decl.as(AliasDecl).target.get();
			if (catch target) break;
			if (decl.flags.is_choosing) break;
			@scope(decl.flags.is_choosing)
			{
				decl.flags.is_choosing = true;
				bool varies;
				if (Type* chosen = alias_target(context, target, binding, &varies)) out.push(chosen);
				if (out.len() && !varies) return out;
				List{Node*} branches;
				branches.tinit();
				cursor::add_alias_targets(target, &branches);
				foreach (branch : branches)
				{
					Type* possible = alias_target(context, branch, binding, null);
					if (possible && !out.contains(possible)) out.push(possible);
				}
			};
		default:
			break;
	}
	return out;
}

<*
 The type an alias's target `target` names, with `binding` applied: a type, or a compile-time value that
 is one, as a macro returning a `typeid`. Sets `varies`, if given, when it depends on the compilation target.
 @param [&in] target
*>
fn Type* alias_target(AnalyzerContext* context, Node* target, GenericBinding binding, bool* varies) @local
{
	if (target.kind == TYPE_EXPR) return substitute(context, resolve_in_place(context, target), binding);
	Expansion use = new_expansion(target, binding);
	use.varies = varies;
	use.@follow(context) { return ct_value(context, source_file::file_of(context, target) ?? null, target).named_type() ?? null; };
	return null;
}

<*
 What the typedef or alias `type` stands for, one step; with `inline_only`, typedefs that are not inline
 are not followed. Null when `type` is no such type.
*>
fn Type* aliased(AnalyzerContext* context, Type* type, bool inline_only = false, SourceFile* sf = null, Location loc = { -1, -1 })
{
	if (!type) return null;
	if (type.kind == TYPE_STRING) return context.lookup.slice_of(context.lookup.builtin(CHAR));
	if (type.kind != TYPE_NAMED) return null;
	Node*? decl = decl_of(context, type, sf, loc);
	if (catch decl) return null;
	if (decl.kind != TYPEDEF_DECL && decl.kind != ALIAS_DECL) return null;
	if (inline_only && decl.kind == TYPEDEF_DECL && !decl.as(TypedefDecl).is_inline) return null;
	List{Type*} targets = alias_target_types(context, type, sf, loc);
	return targets.len() ? targets[0] : null;
}

<*
 Whether `type` is declared by an alias.
*>
fn bool is_alias(AnalyzerContext* context, Type* type, SourceFile* sf = null, Location loc = { -1, -1 }) => (decl_of(context, type, sf, loc).kind ?? NodeKind.ERROR) == ALIAS_DECL;

<*
 How many typedefs and aliases deep a type is followed, so that an
 invalid cycle cannot hang.
*>
const int MAX_ALIAS_DEPTH = 16;

<*
 `type` through its aliases: the type it is.
*>
fn Type* canonical(AnalyzerContext* context, Type* type)
{
	for (int depth = 0; depth < MAX_ALIAS_DEPTH && type && is_alias(context, type); depth++)
	{
		type = aliased(context, type);
	}
	return type;
}

<*
 Types a value of `type` can have, aliases followed, also behind a pointer. The target's own choice is first.
*>
fn List{Type*} possible_types(AnalyzerContext* context, Type* type, SourceFile* sf = null, Location loc = { -1, -1 })
{
	List{Type*} out;
	out.tinit();
	foreach (each : expand_aliases(context, value_type(type), sf, loc))
	{
		if (each.kind != TYPE_POINTER)
		{
			out.push(each);
			continue;
		}
		foreach (inner : expand_aliases(context, each.inner, sf, loc)) out.push(context.lookup.pointer_to(inner));
	}
	return out;
}

<*
 Types `type` stands for at `loc` of `sf`, aliases followed.
*>
fn List{Type*} expand_aliases(AnalyzerContext* context, Type* type, SourceFile* sf = null, Location loc = { -1, -1 })
{
	List{Type*} out;
	out.tinit();
	List{Type*} followed;
	followed.tinit();
	if (type) add_unaliased(context, sf, loc, type, &out, &followed);
	return out;
}

<*
 Adds what `type` stands for to `out`; `followed` holds the aliases already seen.
 @param [&in] type
 @param [&inout] out
 @param [&inout] followed
*>
fn void add_unaliased(AnalyzerContext* context, SourceFile* sf, Location loc, Type* type, List{Type*}* out, List{Type*}* followed) @local
{
	if (out.contains(type) || followed.contains(type)) return;
	List{Type*} targets;
	if (followed.len() < MAX_ALIAS_DEPTH && is_alias(context, type, sf, loc)) targets = alias_target_types(context, type, sf, loc);
	if (!targets.len())
	{
		out.push(type);
		return;
	}
	followed.push(type);
	foreach (target : targets) add_unaliased(context, sf, loc, target, out, followed);
}

<*
 Whether `first` and `second` are the same known type, aliases followed. An unknown type is the same as none.
 With `is_open`, unknown types, generic parameters and missing arguments match anything.
*>
fn bool same_type(AnalyzerContext* context, Type* first, Type* second, bool is_open = false)
{
	first = canonical(context, first);
	second = canonical(context, second);
	if (!first || !second) return is_open;
	if (first == second) return true;
	if (is_open && (first.kind == TYPE_GENERIC_PARAM || second.kind == TYPE_GENERIC_PARAM)) return true;
	if (first.kind != second.kind || first.variadic != second.variadic || first.simd != second.simd) return false;
	if (first.kind == TYPE_CONSTANT) return is_open && may_be_equal(first.name, second.name);
	if (first.kind == TYPE_NAMED)
	{
		if (first.generic_base() != second.generic_base()) return false;
		if (!first.args.len || !second.args.len) return is_open;
	}
	else
	{
		if (!first.inner || !second.inner || !same_type(context, first.inner, second.inner, is_open)) return false;
		if (first.len != second.len && !(is_open && may_be_equal(first.len, second.len))) return false;
	}
	if (first.args.len != second.args.len) return false;
	foreach (idx, arg : first.args)
	{
		if (!same_type(context, arg, second.args[idx], is_open)) return false;
	}
	return true;
}

<*
 Whether the constants written `first` and `second` can be equal: only two integers are known not to be.
*>
fn bool may_be_equal(String first, String second) @local
{
	if (try first_value = first.to_int128() && try second_value = second.to_int128()) return first_value == second_value;
	return true;
}

<*
 `type` through its aliases, typedefs and the type backing a constdef: the type it is built on.
*>
fn Type* flatten(AnalyzerContext* context, Type* type)
{
	for (int depth = 0; depth < MAX_ALIAS_DEPTH && type; depth++)
	{
		Type* next = aliased(context, type);
		if (!next && is_constdef(context, type)) next = resolve_in_place(context, decl_of(context, type).as(EnumDecl).backing_type.get() ?? null);
		if (!next) return type;
		type = next;
	}
	return type;
}

<*
 Type of the `inline` member of the struct `decl`, or null. `type` provides the generic arguments.
*>
fn Type* inline_member_type(AnalyzerContext* context, Node* decl, Type* type)
{
	foreach (field : decl.as(StructDecl).fields)
	{
		if (!field || field.kind != VAR_DECL || !field.as(VarDecl).var_flags.is_inline) continue;
		return substitute(context, resolve_in_place(context, field.as(VarDecl).type.get() ?? null), binding_of(context, type));
	}
	return null;
}

<*
 The type `type` embeds with `inline`: the base type of a typedef or constdef, or the member of a struct. Null when there
 is none.
*>
fn Type* parent_type(AnalyzerContext* context, Type* type)
{
	if (Type* base = aliased(context, type, inline_only: true)) return base;
	Node*? decl = decl_of(context, type);
	if (catch decl) return null;
	switch (decl.kind)
	{
		case ENUM_DECL: return decl.as(EnumDecl).is_inline_backing ? resolve_in_place(context, decl.as(EnumDecl).backing_type.get() ?? null) : null;
		case STRUCT_DECL: return inline_member_type(context, decl, type);
		default: return null;
	}
}

<*
 Whether `type` is a `constdef` or an alias of one.
*>
fn bool is_constdef(AnalyzerContext* context, Type* type)
{
	Node*? decl = decl_of(context, canonical(context, value_type(type)));
	if (catch decl) return false;
	return decl.kind == ENUM_DECL && decl.as(EnumDecl).is_constdef;
}

<*
 `type` without its optional.
*>
fn Type* value_type(Type* type) => type && type.kind == TYPE_OPTIONAL ? type.inner : type;

<*
 `text`, code naming the parameters of `binding`, with each type identifier naming one replaced by the
 parameter's argument: `List{int}` for `List{Type}`. Literals and comments are left as they are.
*>
fn String bind_text(AnalyzerContext* context, String text, GenericBinding binding)
{
	if (!binding.params.len) return text;
	Lexer lexer;
	lexer.init(context, text);
	defer lexer.free();
	lexer::tokenize(&lexer);
	DString out;
	out.tinit();
	sz copied = 0;
	foreach (tok : lexer.tokens)
	{
		if (tok.kind != TYPE_IDENT && tok.kind != CT_TYPE_IDENT) continue;
		foreach (idx, param : binding.params)
		{
			if (idx >= binding.args.len || !binding.args[idx] || param.name != tok.value()) continue;
			sz at = tok.text - text.ptr;
			out.append(text[copied:at - copied]);
			out.appendf("%s", binding.args[idx]);
			copied = at + tok.value().len;
			break;
		}
	}
	out.append(text[copied..]);
	return out.str_view();
}

<*
 `type` as shown to the user, or empty when unknown.
*>
fn String type_name(Type* type) => type ? string::tformat("%s", type) : "";
