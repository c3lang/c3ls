module analyzer::sema::query;
import analyzer, std::collections::list, std::collections::fixedlist, std::collections::map, std::io, std::io::path, std::sort;

<*
 A local binding: a variable or parameter, a `try` or `catch` binding, or a `foreach` variable;
 `parent` is the node holding it.
*>
struct LocalBinding
{
	Node* node;
	Node* parent;
}

struct LocalScopeSearch @local
{
	AnalyzerContext* context;
	SourceFile* sf;
	<* Only bindings in scope here count; every one when the line is negative. *>
	Location loc;
	bool skip_try_bindings;
	List{LocalBinding}* out;
}

<*
 Whether declarations inside a node of `kind` are invisible outside it. Compile-time blocks are not scopes.
*>
fn bool opens_scope(NodeKind kind)
{
	switch (kind)
	{
		case FN_DECL:
		case MACRO_DECL:
		case LAMBDA_EXPR:
		case MACRO_BODY_EXPR:
		case COMPOUND_STMT:
		case IF_STMT:
		case SWITCH_STMT:
		case CASE_STMT:
		case DEFAULT_STMT:
		case FOR_STMT:
		case FOREACH_STMT:
		case WHILE_STMT:
		case DO_WHILE_STMT:
			return true;
		default:
			return false;
	}
}

<*
 Runs `@body` with `decl` marked as resolving, unless it already is.
*>
macro @resolving(Node* decl; @body)
{
	if (decl.flags.is_resolving) return;
	@scope(decl.flags.is_resolving)
	{
		decl.flags.is_resolving = true;
		@body();
	};
}

<*
 Whether `loc` is in the initializer of `vd`, where the variable is not yet visible: c3c reports it circular.
 @param [&in] vd
*>
fn bool in_own_initializer(VarDecl* vd, Location loc)
{
	Ident*? name = vd.name.get();
	if (catch name) return false;
	if (!name.range.end.before(loc)) return false;
	// A missing value is an empty error right after `=`.
	Node*? init = vd.init_expr.get();
	if (try init && init.kind == ERROR && !init.range.start.before(loc)) return true;
	return vd.range.contains(loc) || (init.range.touches(loc) ?? false);
}

fn ChildVisitResult collect_scope_bindings(Node* child, Node* parent, void* user_data) @local
{
	if (!child || child.kind == ERROR) return CONTINUE;
	LocalScopeSearch* search = user_data;
	if (search.loc.line >= 0)
	{
		// Parameters are in scope in the whole declaration, its contract included; other bindings only after it.
		if (search.loc.before(child.range.start))
		{
			bool is_param = child.kind == VAR_DECL && child.as(VarDecl).var_kind >= VAR_PARAM;
			bool is_fn_type = child.kind == TYPE_EXPR && parent && parent.kind == ALIAS_DECL;
			if (!is_param && !is_fn_type) return CONTINUE;
		}
		// A short lambda has no closing token, so a cursor right after it still counts as inside.
		bool is_short = child.kind == LAMBDA_EXPR && child.as(LambdaExpr).body.kind != COMPOUND_STMT;
		if (opens_scope(child.kind) && !(is_short ? child.range.touches(search.loc) : child.range.contains(search.loc))) return CONTINUE;
		if (child.kind == IF_STMT && child.as(IfStmt).else_body.contains(search.loc))
		{
			// The `else` branch sees `catch` bindings of the condition, not `try` ones.
			IfStmt* if_stmt = child.as(IfStmt);
			search.skip_try_bindings = true;
			cursor::visit(if_stmt.condition, child, { .on_enter = &collect_scope_bindings }, search);
			search.skip_try_bindings = false;
			cursor::visit(if_stmt.else_body.get()!!, child, { .on_enter = &collect_scope_bindings }, search);
			return CONTINUE;
		}
	}
	// Inside a macro call, only the branches it takes declare something.
	if ((child.kind == CT_IF_STMT || child.kind == CT_SWITCH_STMT) && search.context.expansion)
	{
		if (try taken = search.context.expansion.taken(search.context, search.sf, child))
		{
			foreach (stmt : taken)
			{
				if (stmt) cursor::visit(stmt, child, { .on_enter = &collect_scope_bindings }, search);
			}
			return CONTINUE;
		}
	}
	switch (child.kind)
	{
		case GENERIC_DECL:
			return CONTINUE;
		case VAR_DECL:
			if (search.loc.line < 0 || !in_own_initializer(child.as(VarDecl), search.loc)) search.out.push({ child, parent });
		case TRY_EXPR:
			// `try x = value` declares `x`; `try x` unwraps the variable `x`.
			TryExpr* te = child.as(TryExpr);
			if (!search.skip_try_bindings && te.variable.kind == IDENT_EXPR && @ok(te.init.get())) search.out.push({ child, parent });
		case CATCH_EXPR:
			if (try variable = child.as(CatchExpr).variable.get() && variable.kind == IDENT_EXPR) search.out.push({ child, parent });
		default:
			break;
	}
	return RECURSE;
}

<*
 The local bindings of `root` in scope at `loc`, by the rules c3c applies: none before its declaration
 or in its own initializer, a `try` binding only in its branch, a `catch` one in both.
*>
fn List{LocalBinding} locals_in_scope(AnalyzerContext* context, SourceFile* sf, Node* root, Location loc)
{
	List{LocalBinding} out;
	out.tinit();
	LocalScopeSearch search = { .context = context, .sf = sf, .loc = loc, .out = &out };
	cursor::visit(root, null, { .on_enter = &collect_scope_bindings }, &search);
	return out;
}

fn String LocalBinding.name(self)
{
	switch (self.node.kind)
	{
		case VAR_DECL: return self.node.as(VarDecl).name.get().text ?? "";
		case TRY_EXPR: return self.node.as(TryExpr).variable.as(IdentExpr).ident.text;
		case CATCH_EXPR: return self.node.as(CatchExpr).variable.get().as(IdentExpr).ident.text ?? "";
		default: return "";
	}
}

<*
 The type written for the binding, if any.
*>
fn Node*? LocalBinding.type_node(self)
{
	switch (self.node.kind)
	{
		case VAR_DECL: return self.node.as(VarDecl).type.get();
		case TRY_EXPR: return self.node.as(TryExpr).type.get();
		case CATCH_EXPR: return self.node.as(CatchExpr).type.get();
		default: return NOT_FOUND~;
	}
}

<*
 Type of the binding: as written, else inferred from its value, the argument given to a parameter of the macro being
 followed or what `foreach` iterates; `fault` for an untyped `catch`. Null when unknown.
*>
fn Type* LocalBinding.type(self, AnalyzerContext* context, SourceFile* sf)
{
	Type* type;
	if (try written = self.type_node())
	{
		type = resolve(context, sf, written);
		// `Type... args` is a slice inside the function.
		bool is_variadic = self.node.kind == VAR_DECL && self.node.as(VarDecl).var_flags.is_variadic;
		if (type && is_variadic) return context.lookup.slice_of(type);
	}
	if (context.expansion)
	{
		if (try argument = context.expansion.argument_of(self.node))
		{
			if (!argument) return type;
			type = type ? argument.typed_as(context, type) : argument.typed(context);
			return type && argument.may_fail && self.node.as(VarDecl).var_kind == VAR_PARAM_EXPR ? context.lookup.optional_of(type) : type;
		}
	}
	if (type) return self.node.kind == VAR_DECL ? with_length_of(context, sf, type, self.node.as(VarDecl).init_expr.get() ?? null) : type;
	switch (self.node.kind)
	{
		case VAR_DECL:
			if (self.parent && self.parent.kind == FOREACH_STMT) return foreach_binding_type(context, sf, self.parent.as(ForeachStmt), self.node);
			if (self.parent && self.parent.kind == MACRO_BODY_EXPR)
			{
				@resolving(self.node) { return body_binding_type(context, sf, self.parent.as(MacroBodyExpr), self.node); };
				return null;
			}
			if (try init = self.node.as(VarDecl).init_expr.get())
			{
				@resolving(self.node) { return type_of(context, sf, init); };
			}
		case TRY_EXPR:
			if (try init = self.node.as(TryExpr).init.get())
			{
				@resolving(self.node) { return value_type(type_of(context, sf, init)); };
			}
		case CATCH_EXPR:
			return context.lookup.builtin(FAULT);
		default:
			break;
	}
	return null;
}

<*
 Type of `binding`, the index or value variable of `fst`: as written, else the index its overload for indexing takes,
 `sz` for a built-in type, and the element, a pointer to it when bound by reference. One pointer is dereferenced.
*>
fn Type* foreach_binding_type(AnalyzerContext* context, SourceFile* sf, ForeachStmt* fst, Node* binding)
{
	VarDecl* vd = binding.as(VarDecl);
	if (try type = vd.type.get()) return resolve(context, sf, type);
	@resolving(binding)
	{
		Location loc = fst.enumeration.range.start;
		Type* iterated = canonical(context, value_type(type_of(context, sf, fst.enumeration)));
		if (iterated && iterated.kind == TYPE_POINTER) iterated = iterated.inner;
		if (fst.index.is(binding)) return overload_param_type(context, index_overload(context, sf, iterated, loc), 1) ?: context.lookup.builtin(SZ);
		Type* element = own_element_type(context, sf, iterated, loc);
		return fst.value_by_ref && element ? context.lookup.pointer_to(element) : element;
	};
	return null;
}

<*
 The local named `name` in scope at `loc` in `sf`, its type in `out_type`; any local of `sf` so named when the line is negative.
 @param [&in] context
*>
fn Node*? find_local_decl_in_file(SourceFile* sf, String name, Type** out_type, AnalyzerContext* context, Location loc = { -1, -1 })
{
	if (!sf || name.len == 0) return NOT_FOUND~;
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR || (loc.line >= 0 && !stmt.range.contains(loc))) continue;
		if (try binding = find_local(locals_in_scope(context, sf, stmt, loc), name))
		{
			if (out_type) *out_type = binding.type(context, sf);
			return binding.node;
		}
		if (loc.line >= 0) break;
	}
	return NOT_FOUND~;
}

<*
 The first of `locals` named `name`: C3 has no shadowing, so a second one is in another branch of a `$if`.
*>
fn LocalBinding? find_local(List{LocalBinding} locals, String name) @local
{
	foreach (binding : locals)
	{
		if (binding.name() == name) return binding;
	}
	return NOT_FOUND~;
}

<*
 The value `name` of the enum the bare `expr` is expected to be, by `expected_type`.
*>
fn Node*? enum_value_by_target(AnalyzerContext* context, SourceFile* sf, Node*[] chain, String name, Location loc) @local
{
	if (!chain.len) return NOT_FOUND~;
	return enum_member(context, sf, expected_type(context, sf, chain, chain.len - 1), name, loc, false);
}

<*
 The value, or with `associated` the associated value, `name` of the enum `type`, through aliases.
 @return? NOT_FOUND
*>
fn Node*? enum_member(AnalyzerContext* context, SourceFile* sf, Type* type, String name, Location loc, bool associated = false)
{
	Node* decl = decl_of(context, canonical(context, value_type(type)), sf, loc)!;
	if (decl.kind != ENUM_DECL) return NOT_FOUND~;
	EnumDecl* ed = decl.as(EnumDecl);
	foreach (member : associated ? ed.assoc_params : ed.variants)
	{
		if (member && member.kind == VAR_DECL && member.as(VarDecl).name.is(name)) return member;
	}
	return NOT_FOUND~;
}

<*
 Letters naming vector components; a swizzle takes all of its letters from one set.
*>
const String[2] SWIZZLE_SETS = { "xyzw", "rgba" };

<*
 Whether `name` picks vector components: only letters of `xyzw`, or only of `rgba`.
*>
fn bool is_swizzle(String name)
{
	if (!name.len) return false;
	foreach (set : SWIZZLE_SETS)
	{
		bool all = true;
		foreach (character : name)
		{
			if (!@ok(set.index_of_char(character)))
			{
				all = false;
				break;
			}
		}
		if (all) return true;
	}
	return false;
}

fn String get_source_file_module_name(SourceFile* sf)
{
	if (!sf) return "";
	if (sf.ast.module_decls.len())
	{
		String name = module_decl_name(sf.ast.statements[sf.ast.module_decls[0]]);
		if (name.len) return name;
	}
	return file_stem_from_path(sf.path);
}

fn String module_decl_name(Node* stmt)
{
	ModuleDecl* md = stmt.as(ModuleDecl);
	return md.path.get().as(PathExpr).path.text ?? "";
}

<*
 Index into `sf.ast.module_decls` of the last module section starting on or
 before the line of `loc`, or -1. A negative line means the end of the file.
*>
fn sz section_at(SourceFile* sf, Location loc)
{
	sz[] decls = sf.ast.module_decls.array_view();
	if (loc.line < 0) return decls.len - 1;
	sz low = 0;
	sz high = decls.len;
	while (low < high)
	{
		sz mid = (low + high) / 2;
		if (sf.ast.statements[decls[mid]].range.start.line <= loc.line)
		{
			low = mid + 1;
		}
		else
		{
			high = mid;
		}
	}
	return low - 1;
}

<*
 Module of `sf` at `loc`, or its first module when `loc` has no line.
*>
fn String caller_module(SourceFile* sf, Location loc)
{
	if (!sf) return "";
	return loc.line >= 0 ? get_module_name_at_location(sf, loc) : get_source_file_module_name(sf);
}

fn String get_module_name_at_location(SourceFile* sf, Location loc)
{
	if (!sf) return "";
	for (sz section = section_at(sf, loc); section >= 0; section--)
	{
		String name = module_decl_name(sf.ast.statements[sf.ast.module_decls[section]]);
		if (name.len) return name;
	}
	return get_source_file_module_name(sf);
}

fn void get_module_section_stmt_range(SourceFile* sf, Location loc, sz* out_start, sz* out_end)
{
	*out_start = 0;
	*out_end = sf ? sf.ast.statements.len() : 0;
	if (!sf || loc.line < 0) return;
	sz[] decls = sf.ast.module_decls.array_view();
	sz section = section_at(sf, loc);
	if (section >= 0) *out_start = decls[section];
	if (section + 1 < decls.len) *out_end = decls[section + 1];
}

<*
 Indices in `sf.ast.statements` of the imports in the module section at
 `loc`, found by binary search in the file's sorted import index.
*>
fn sz[] section_imports(SourceFile* sf, Location loc) @local
{
	sz start_idx;
	sz end_idx;
	get_module_section_stmt_range(sf, loc, &start_idx, &end_idx);
	sz[] all = sf.ast.import_decls.array_view();
	sz from = sort::binarysearch(all, start_idx);
	sz to = sort::binarysearch(all, end_idx);
	return all[from:to - from];
}

<*
 Whether importing `imp_path` makes `target_mod` visible: the module itself and,
 unless the import is `@norecurse`, its sub-modules and parent modules.
*>
fn bool import_reaches(String imp_path, bool is_recursive, String target_mod) @local
{
	if (imp_path == target_mod) return true;
	if (!is_recursive) return false;
	return module_is_within(target_mod, imp_path) || module_is_within(imp_path, target_mod);
}

fn bool module_is_within(String mod, String ancestor) @local
{
	return mod.len > ancestor.len + 2 && mod.starts_with(ancestor) && mod[ancestor.len:2] == "::";
}

struct SectionImport @local
{
	String path;
	bool is_public;
	bool is_recursive;
}

<*
 Runs `body` for each module path imported by the module section at `loc`.
*>
macro @each_import(SourceFile* sf, Location loc; @body(imp)) @local
{
	foreach (stmt_idx : section_imports(sf, loc))
	{
		ImportDecl* decl = sf.ast.statements[stmt_idx].as(ImportDecl);
		bool stmt_is_public = cursor::has_attribute(decl, PUBLIC, null);
		bool stmt_is_recursive = !cursor::has_attribute(decl, NORECURSE, null);
		foreach (path : decl.paths)
		{
			if (!path || path.kind != PATH_EXPR) continue;
			SectionImport imp = {
				.path = path.as(PathExpr).path.text.strip_suffix("::"),
				.is_public = stmt_is_public || cursor::has_attribute(path, PUBLIC, null),
				.is_recursive = stmt_is_recursive && !cursor::has_attribute(path, NORECURSE, null),
			};
			if (imp.path.len) @body(imp);
		}
	}
}

<*
 Whether an import in the module section at `loc` reaches `target_mod`, and is
 `@public` when `require_public` is set.
*>
fn bool section_imports_reach(SourceFile* sf, Location loc, String target_mod, bool require_public) @local
{
	@each_import(sf, loc; SectionImport imp)
	{
		if ((imp.is_public || !require_public) && import_reaches(imp.path, imp.is_recursive, target_mod)) return true;
	};
	return false;
}

fn bool is_imported_as_public_at(SourceFile* sf, Location loc, String target_mod)
{
	if (!sf || target_mod.len == 0) return false;
	return section_imports_reach(sf, loc, target_mod, require_public: true);
}

<*
 Modules usable as a qualifier at `loc` of `sf`.
 @param [&in] context
*>
fn List{String} visible_modules(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	List{String} visible;
	visible.tinit();
	context.modules.@each(; name, mod)
	{
		if (is_module_visible_at(context, sf, loc, name)) visible.push(name);
	};
	return visible;
}

<*
 First entry of the `head` list that `sf` can see at `loc`, best ranked first.
*>
macro Node*? @first_accessible(AnalyzerContext* context, SourceFile* sf, Location loc, head, bool $skip_methods = false)
{
	foreach (curr : ranked(context, sf, loc, head))
	{
		if (!curr.node) continue;
		$if $skip_methods:
			if (@ok(receiver_type_expr(curr.node))) continue;
		$endif
		if (!sf || is_symbol_accessible_at(context, sf, loc, curr.node, curr.mod)) return curr.node;
	}
	return NOT_FOUND~;
}

fn bool is_module_visible_at(AnalyzerContext* context, SourceFile* sf, Location loc, String target_mod)
{
	if (!sf || target_mod.len == 0) return false;

	String sf_mod = caller_module(sf, loc);
	if (sf_mod.len > 0 && sf_mod == target_mod) return true;

	if (target_mod == "std::core" || target_mod.starts_with("std::core::")) return true;

	if (module_is_within(sf_mod, target_mod) || module_is_within(target_mod, sf_mod)) return true;

	return section_imports_reach(sf, loc, target_mod, require_public: false);
}

fn bool is_symbol_accessible_at(AnalyzerContext* context, SourceFile* sf, Location loc, Node* target_node, String target_mod)
{
	if (!target_node || !sf) return false;

	switch (target_node.visibility)
	{
		case PUBLIC:
			return true;

		case LOCAL:
			if (!sf.contains_node(target_node)) return false;
			if (loc.line < 0) return true;
			sz start_idx = 0;
			sz end_idx = 0;
			get_module_section_stmt_range(sf, loc, &start_idx, &end_idx);
			for (sz stmt_idx = start_idx; stmt_idx < end_idx; stmt_idx++)
			{
				Node* sec_stmt = sf.ast.statements.get(stmt_idx);
				if (!sec_stmt) continue;
				if (sec_stmt == target_node || sec_stmt.range.contains_range(target_node.range))
				{
					return true;
				}
			}
			return false;

		case PRIVATE:
			String caller_mod = caller_module(sf, loc);
			if (caller_mod.len > 0 && target_mod.len > 0 && caller_mod == target_mod) return true;
			if (caller_mod.len == 0 && target_mod.len == 0 && sf.contains_node(target_node)) return true;
			if (is_imported_as_public_at(sf, loc, target_mod)) return true;
			return false;
	}
}

<*
 The module alias `name` declared in the module section of `sf` at `loc`.
*>
fn AliasDecl*? module_alias_at(SourceFile* sf, Location loc, String name)
{
	if (!sf) return NOT_FOUND~;
	sz start_idx = 0;
	sz end_idx = 0;
	get_module_section_stmt_range(sf, loc, &start_idx, &end_idx);
	for (sz stmt_idx = start_idx; stmt_idx < end_idx; stmt_idx++)
	{
		Node* stmt = sf.ast.statements.get(stmt_idx);
		if (!stmt || stmt.kind != ALIAS_DECL) continue;
		AliasDecl* ad = stmt.as(AliasDecl);
		if (try target = ad.target.get() && ad.alias_kind == MODULE_ALIAS && ad.name.is(name) && target.kind == PATH_EXPR) return ad;
	}
	return NOT_FOUND~;
}

<*
 Name of the module `ad` stands for.
 @param [&in] ad
*>
fn String module_alias_target(AliasDecl* ad) => ad.target.get()!!.as(PathExpr).path.text.strip_suffix("::");

<*
 Full name of the module when `path` is a module alias at `loc`, else `path`.
*>
fn String unaliased_path(SourceFile* sf, Location loc, String path) @local
{
	AliasDecl*? alias_decl = module_alias_at(sf, loc, path);
	if (catch alias_decl) return path;
	return module_alias_target(alias_decl);
}

<*
 Whether `path` is the name of the module `mod_name` or its last parts, as `os::env` of `std::os::env`.
*>
fn bool path_names_module(String path, String mod_name) @local
{
	return path == mod_name || (mod_name.ends_with(path) && mod_name[:mod_name.len - path.len].ends_with("::"));
}

<*
 Modules visible at `loc` that `path` can name.
 @param [&in] context
*>
fn List{Module*} modules_named(AnalyzerContext* context, SourceFile* sf, Location loc, String path)
	=> visible_modules_ending(context, sf, loc, unaliased_path(sf, loc, path));

fn List{Module*} visible_modules_ending(AnalyzerContext* context, SourceFile* sf, Location loc, String path) @local
{
	List{Module*} named;
	named.tinit();
	if (!path.len) return named;
	context.modules.@each(; mod_name, mod)
	{
		if (path_names_module(path, mod_name) && (!sf || is_module_visible_at(context, sf, loc, mod_name))) named.push(mod);
	};
	return named;
}

faultdef AMBIGUOUS;

struct ModuleSymbol
{
	Module* mod;
	Node* decl;
}

<*
 A search for the declaration `path::name`, or without a path the bare `name`, refers to at `loc` of `sf`.
*>
struct NameSearch @local
{
	AnalyzerContext* context;
	SourceFile* sf;
	Location loc;
	String path;
	String name;
	<* `path` as written, before the module alias it names is followed. *>
	String written_path;
	String[][] platforms;
	<* Lowest `variant_rank` a declaration with `@feat` needs to be found. *>
	int min_rank;
	bool rejected_variant;
	<* The equally good declarations found, one per module; more than one is ambiguous. *>
	List{ModuleSymbol} found;
}

<*
 Whether `decl` is compiled for a good enough variant to be found.
*>
fn bool NameSearch.accepts(&self, Node* decl)
{
	if (!self.sf || !has_feat(self.context, decl)) return true;
	if (!self.platforms.len) self.platforms = platform_feature_sets(self.context, self.sf, self.loc);
	if (variant_rank(self.context, self.sf, self.platforms, decl) >= self.min_rank) return true;
	self.rejected_variant = true;
	return false;
}

fn Node*? NameSearch.find_in(&self, Module* mod)
{
	Node* decl = find_symbol_in_module(self.context, mod, self.name, self.sf, self.loc)!;
	return self.accepts(decl) ? decl : NOT_FOUND~;
}

<*
 Keeps `candidate` if nothing found is preferred over it, and drops what it is preferred over.
*>
fn void NameSearch.add(&self, ModuleSymbol candidate)
{
	foreach (symbol : self.found)
	{
		if (symbol.mod == candidate.mod) return;
	}
	if (self.found.len())
	{
		ModuleSymbol best = self.found[0];
		bool has_path = self.path.len > 0;
		if (candidate.preferred_over(self.context, best, has_path))
		{
			self.found.clear();
		}
		else if (best.preferred_over(self.context, candidate, has_path))
		{
			return;
		}
	}
	self.found.push(candidate);
}

<*
 The caller's own module comes first, even before a module alias of its name, then the modules it imports by
 name, then every visible one.
*>
fn void NameSearch.run_path(&self)
{
	if (self.sf)
	{
		String caller_mod = caller_module(self.sf, self.loc);
		if (path_names_module(self.written_path, caller_mod))
		{
			if (try own = self.context.modules.get(caller_mod) && try decl = self.find_in(own))
			{
				self.found.push({ own, decl });
				return;
			}
		}
		@each_import(self.sf, self.loc; SectionImport imp)
		{
			if (try mod = self.context.modules.get(imp.path) && path_names_module(self.path, imp.path) && try decl = self.find_in(mod))
			{
				if (decl.visibility == PUBLIC || (imp.is_public && !self.found.len())) self.found.push({ mod, decl });
			}
		};
		if (self.found.len()) return;
	}
	foreach (mod : visible_modules_ending(self.context, self.sf, self.loc, self.path))
	{
		if (try decl = self.find_in(mod)) self.add({ mod, decl });
	}
}

<*
 The modules imported by name as `@public` come first, then every visible one.
*>
fn void NameSearch.run_bare(&self)
{
	DeclInfo* declared = self.context.registry.unqualified.get(self.name) ?? null;
	if (self.sf)
	{
		@each_import(self.sf, self.loc; SectionImport imp)
		{
			for (DeclInfo* entry = imp.is_public ? declared : null; entry; entry = entry.next)
			{
				if (entry.mod != imp.path || !is_symbol_accessible_at(self.context, self.sf, self.loc, entry.node, entry.mod) || !self.accepts(entry.node)) continue;
				self.found.push({ self.context.modules.get(entry.mod) ?? null, entry.node });
				return;
			}
		};
	}
	for (DeclInfo* entry = declared; entry; entry = entry.next)
	{
		if (self.sf && !(is_module_visible_at(self.context, self.sf, self.loc, entry.mod) && is_symbol_accessible_at(self.context, self.sf, self.loc, entry.node, entry.mod))) continue;
		if (self.accepts(entry.node)) self.add({ self.context.modules.get(entry.mod) ?? null, entry.node });
	}
}

<*
 The symbol searched for. One not compiled for the target is found only when no other is. When several are
 equally good, `ambiguous`, if given, receives them all and the first is returned.
 @return? NOT_FOUND, AMBIGUOUS
*>
fn ModuleSymbol? NameSearch.find(&self, List{Node*}* ambiguous)
{
	self.found.tinit();
	for (self.min_rank = 2; self.min_rank >= 0; self.min_rank--)
	{
		self.rejected_variant = false;
		if (self.path.len)
		{
			self.run_path();
		}
		else
		{
			self.run_bare();
		}
		if (self.found.len() || !self.rejected_variant) break;
	}
	if (!self.found.len()) return NOT_FOUND~;
	if (self.found.len() > 1)
	{
		if (!ambiguous) return AMBIGUOUS~;
		quicksort(self.found.array_view(), fn int(ModuleSymbol first, ModuleSymbol second) => declared_before(first.decl, second.decl));
		foreach (symbol : self.found) ambiguous.push(symbol.decl);
	}
	return self.found[0];
}

<*
 Whether a name both symbols match refers to `self`. With a path, a `@builtin` declaration yields to any other;
 without one, any other yields to it.
*>
fn bool ModuleSymbol.preferred_over(&self, AnalyzerContext* context, ModuleSymbol other, bool has_path)
{
	bool is_builtin = cursor::has_attribute(self.decl, BUILTIN, null);
	bool other_is_builtin = cursor::has_attribute(other.decl, BUILTIN, null);
	if (is_builtin != other_is_builtin && is_builtin != has_path) return true;
	if (is_generic_decl(context, other.decl) && !is_generic_decl(context, self.decl)) return true;
	if (other.mod.name.starts_with("std::core")) return has_path || is_builtin || !other_is_builtin;
	if (!is_weak_alias(other.decl)) return false;
	Type* other_type = through_weak_aliases(context, other.decl);
	return other_type && (other_type == type_of_decl(context, self.decl) || (is_weak_alias(self.decl) && other_type == through_weak_aliases(context, self.decl)));
}

fn bool is_weak_alias(Node* decl) @local => decl.kind == ALIAS_DECL && decl.as(AliasDecl).alias_kind == TYPE_ALIAS && cursor::has_attribute(decl, WEAK, null);

<*
 Type the `@weak` type alias `decl` names, through other `@weak` aliases only.
 @param [&in] decl
*>
fn Type* through_weak_aliases(AnalyzerContext* context, Node* decl) @local
{
	Type* type = type_of_decl(context, decl);
	for (int depth = 0; depth < MAX_ALIAS_DEPTH && type; depth++)
	{
		Node*? named = decl_of(context, type);
		if (catch named) break;
		if (!is_weak_alias(named)) break;
		type = aliased(context, type);
	}
	return type;
}

<*
 The symbol `path::name` refers to at `loc` of `sf`. When several are equally good, `ambiguous`, if given,
 receives them all and the first is returned.
 @param [&in] context
 @return? NOT_FOUND, AMBIGUOUS
*>
fn ModuleSymbol? find_path_symbol(AnalyzerContext* context, SourceFile* sf, Location loc, String path, String name, List{Node*}* ambiguous = null)
{
	if (!path.len || !name.len) return NOT_FOUND~;
	NameSearch search = { .context = context, .sf = sf, .loc = loc, .path = unaliased_path(sf, loc, path), .written_path = path, .name = name };
	return search.find(ambiguous);
}

<*
 The declaration of another module the bare `name` refers to at `loc` of `sf`: a type, an attribute or a
 `@builtin` declaration. Without `sf`, one of any module. See `find_path_symbol` for `ambiguous`.
 @param [&in] context
 @return? NOT_FOUND, AMBIGUOUS
*>
fn Node*? find_unqualified(AnalyzerContext* context, SourceFile* sf, Location loc, String name, List{Node*}* ambiguous = null) @local
{
	NameSearch search = { .context = context, .sf = sf, .loc = loc, .name = name };
	return search.find(ambiguous).decl;
}

<*
 Declaration of the module or module alias `path` names in `path::name` at `loc`.
 @param [&in] context
*>
fn Node*? path_decl(AnalyzerContext* context, SourceFile* sf, Location loc, String path, String name) @local
{
	ModuleSymbol? found = find_path_symbol(context, sf, loc, path, name);
	if (try found && found.mod.name == caller_module(sf, loc) && path_names_module(path, found.mod.name)) return first_section(found.mod);
	if (try alias_decl = module_alias_at(sf, loc, path)) return alias_decl;
	if (try found) return first_section(found.mod);
	List{Module*} named = modules_named(context, sf, loc, path);
	return named.len() ? first_section(named[0]) : NOT_FOUND~;
}

fn Node*? first_section(Module* mod) @local => mod.module_decls.len() ? mod.module_decls[0] : NOT_FOUND~;

<*
 Declaration of the type the type expression `type`, written in `sf`, is built on.
*>
fn Node*? named_type_decl(AnalyzerContext* context, SourceFile* sf, Node* type)
{
	TypeExpr* named = cursor::named_type(type)!;
	Ident* name = named.unresolved.name.get()!;
	Location loc = name.range.start;
	if (try path = named.unresolved.path.get()) return find_path_symbol(context, sf, loc, path.as(PathExpr).path.text.strip_suffix("::"), name.text).decl;
	return find_type_node_in_context(context, sf, name.text, loc);
}

<*
 Declaration of the type named `type_name`, `Name` or `mod::Name`, at `loc` of `sf`.
 @param [&in] context
*>
fn Node*? find_type_node_in_context(AnalyzerContext* context, SourceFile* sf, String type_name, Location loc = { -1, -1 })
{
	if (type_name.len == 0) return NOT_FOUND~;

	if (constants::is_primitive(type_name)) return NOT_FOUND~;

	if (try colons = type_name.rindex_of("::")) return find_path_symbol(context, sf, loc, type_name[:colons], type_name[colons + 2..]).decl;

	String caller_mod = caller_module(sf, loc);
	if (caller_mod.len > 0)
	{
		String local_qname = string::tformat("%s::%s", caller_mod, type_name);
		if (try accessible = @first_accessible(context, sf, loc, context.registry.types.get(local_qname) ?? null)) return accessible;
	}

	Node* found = find_unqualified(context, sf, loc, type_name)!;
	return is_type_decl(found) ? found : NOT_FOUND~;
}

<*
 Whether the method `method` applies to a value of type `target`: its receiver is that type, or an array
 or vector of inferred length, as `int[*]`, taking those of its element of any length. With `any_element`,
 the elements are not compared. A method of one instance, as `List{int}`, applies to that instance only.
*>
fn bool receiver_matches(AnalyzerContext* context, Node* method, Type* target, bool any_element = false)
{
	target = canonical(context, target);
	if (!target) return false;
	foreach (receiver : possible_types(context, resolve_in_place(context, receiver_type_expr(method) ?? null)))
	{
		if (receiver_fits(context, receiver, target, any_element)) return true;
	}
	return false;
}

<*
 Whether methods declared on `receiver` apply to `target`; see `receiver_matches`.
 @param [&in] receiver
 @param [&in] target
*>
fn bool receiver_fits(AnalyzerContext* context, Type* receiver, Type* target, bool any_element)
{
	if (receiver.generic_base() == target.generic_base()) return same_type(context, receiver, target, is_open: true);
	if (receiver.kind != target.kind || (receiver.kind != TYPE_ARRAY && receiver.kind != TYPE_VECTOR)) return false;
	if (receiver.len != "*" && (receiver.len != target.len || receiver.simd != target.simd)) return false;
	return any_element || same_type(context, receiver.inner, target.inner);
}

<*
 Methods that may apply to `type`, by its name or an alias's; check with `receiver_matches`.
*>
fn List{DeclInfo*} method_candidates(AnalyzerContext* context, Type* type)
{
	Registry* registry = &context.registry;
	List{DeclInfo*} out;
	out.tinit();
	List{String} names;
	names.tinit();
	names.push(method_key(type));
	// Aliases whose type only evaluation tells may lead to any type.
	names.push("");
	for (sz idx = 0; idx < names.len(); idx++)
	{
		add_chain(&out, registry.methods_by_type.get(names[idx]) ?? null);
		@each_declaration(registry.type_aliases, names[idx]; DeclInfo* entry)
		{
			String alias_name = cursor::decl_name(entry.node).text ?? "";
			bool leads_on = registry.methods_by_type.has_key(alias_name) || registry.type_aliases.has_key(alias_name);
			if (leads_on && !names.contains(alias_name)) names.push(alias_name);
		};
	}
	return out;
}

fn Node*? first_callable(AnalyzerContext* context, DeclInfo* head, SourceFile* sf = null, Location loc = { -1, -1 })
	=> @first_accessible(context, sf, loc, head, $skip_methods: true);

<*
 @param [&in] context
*>
fn Node*? find_callable_in_module(AnalyzerContext* context, Module* mod, String name, SourceFile* sf = null, Location loc = { -1, -1 })
{
	if (!mod) return NOT_FOUND~;
	String qname = string::tformat("%s::%s", mod.name, name);
	if (try fn_info = context.registry.functions.get(qname))
	{
		if (try callable = first_callable(context, fn_info, sf, loc)) return callable;
	}
	if (try mac_info = context.registry.macros.get(qname))
	{
		if (try callable = first_callable(context, mac_info, sf, loc)) return callable;
	}
	return NOT_FOUND~;
}

<*
 The declaration of `mod` that `mod::symbol_name` names: a function, macro, global, constant, fault,
 type or attribute. Never a method, a member of a type or an enum value, which are named through their type.
 @param [&in] context
*>
fn Node*? find_symbol_in_module(AnalyzerContext* context, Module* mod, String symbol_name, SourceFile* sf = null, Location loc = { -1, -1 })
{
	if (!mod || symbol_name.len == 0) return NOT_FOUND~;

	if (try callable = find_callable_in_module(context, mod, symbol_name, sf, loc)) return callable;

	String qname = string::tformat("%s::%s", mod.name, symbol_name);
	if (try accessible = @first_accessible(context, sf, loc, context.registry.types.get(qname) ?? null)) return accessible;

	foreach (stmt : mod.nodes)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		if (sf && !is_symbol_accessible_at(context, sf, loc, stmt, mod.name)) continue;
		switch (stmt.kind)
		{
			case FN_DECL:
			case MACRO_DECL:
				// `find_callable_in_module` has them, but methods.
				continue;
			case FAULTDEF_DECL:
				foreach (fault_node : stmt.as(FaultdefDecl).faults)
				{
					if (!fault_node || fault_node.kind != FAULT_DECL) continue;
					if (sf && !is_symbol_accessible_at(context, sf, loc, fault_node, mod.name)) continue;
					if (fault_node.as(FaultDecl).name.is(symbol_name)) return fault_node;
				}
			default:
				String sname = cursor::spelling(stmt, tmem);
				if (sname.len > 0 && sname == symbol_name) return stmt;
		}
	}
	return NOT_FOUND~;
}

<*
 Whether the element type of the vector `type` is no known type, as in
 generic code where it is a parameter.
*>
fn bool has_unknown_element(AnalyzerContext* context, Type* type)
{
	if (!type || type.kind != TYPE_VECTOR) return false;
	Type* element = canonical(context, type.inner);
	return !element || element.kind == TYPE_GENERIC_PARAM || (element.kind == TYPE_NAMED && !@ok(decl_of(context, element)));
}

<*
 Method `name` of `type` among `candidates`, preferring one declared in the module at `loc`, or null. With `all`,
 every such method is added to it in declaration order and the first is returned.
*>
fn Node* pick_method(AnalyzerContext* context, DeclInfo*[] candidates, String name, Type* type, SourceFile* sf, Location loc, List{Node*}* all = null, bool any_element = false) @local
{
	List{DeclInfo*} named;
	named.tinit();
	foreach (candidate : candidates)
	{
		if ((cursor::decl_name(candidate.node).text ?? "").strip_prefix("@") == name) named.push(candidate);
	}
	Node* found = null;
	foreach (candidate : rank_entries(context, sf, loc, named.array_view()))
	{
		if (!receiver_matches(context, candidate.node, type, any_element)) continue;
		if (all)
		{
			all.push(candidate.node);
			continue;
		}
		if (candidate.mod == caller_module(sf, loc)) return candidate.node;
		if (!found) found = candidate.node;
	}
	if (!all || !all.len()) return found;
	quicksort(all.array_view(), &declared_before);
	return all.get(0);
}

fn int declared_before(Node* first, Node* second) @local
{
	if (first.file_id != second.file_id) return first.file_id < second.file_id ? -1 : 1;
	if (first.range.start.before(second.range.start)) return -1;
	return second.range.start.before(first.range.start) ? 1 : 0;
}

<*
 A type whose members a value has.
*>
struct MemberSource
{
	Type* type;
	<* Empty when only the built-in members apply. *>
	Node*[] decls;
	<* False for the base type of a typedef without `inline`: only its fields and built-in members are passed on. *>
	bool has_methods;
	<* Reached through an `inline`, or as the parent of an interface. *>
	bool is_inherited;
	<* Reached as the parent of an interface. *>
	bool is_parent;
}

<*
 Stops at types that embed themselves.
*>
const sz MAX_MEMBER_SOURCES @local = 64;

<*
 All types that contribute members to a value of `type`, or of the type it points to. Earlier ones win when names clash.
 With `in_initializer`, only those contributing fields, including the ones behind a typedef.
*>
fn List{MemberSource} member_sources(AnalyzerContext* context, SourceFile* sf, Location loc, Type* type, bool in_initializer = false)
{
	List{MemberSource} sources;
	sources.tinit();
	foreach (possible : possible_types(context, type, sf, loc))
	{
		// Methods can be declared on `void*` itself.
		Type* own = possible.kind == TYPE_POINTER && possible.inner.kind != TYPE_VOID ? possible.inner : possible;
		add_member_sources(context, sf, loc, { .type = own, .has_methods = !in_initializer }, in_initializer, &sources);
	}
	return sources;
}

<*
 Adds `source`, then what a typedef wraps, a struct's `inline` member, the `inline` backing type of a constdef
 and the interfaces an interface extends.
 @param [&inout] sources
*>
fn void add_member_sources(AnalyzerContext* context, SourceFile* sf, Location loc, MemberSource source, bool in_initializer, List{MemberSource}* sources) @local
{
	foreach (type : expand_aliases(context, source.type, sf, loc))
	{
		if (sources.len() >= MAX_MEMBER_SOURCES) return;
		source.type = type;
		source.decls = usable_variants(context, sf, loc, type).array_view();
		sources.push(source);
		List{Type*} embedded;
		embedded.tinit();
		if (Type* wrapped = aliased(context, type, sf: sf, loc: loc))
		{
			// Every typedef passes on the fields of its base type; only an `inline` one passes on the rest.
			add_member_sources(context, sf, loc, { .type = wrapped, .is_inherited = source.is_inherited }, in_initializer, sources);
			if (source.has_methods && aliased(context, type, inline_only: true, sf: sf, loc: loc)) embedded.push(wrapped);
		}
		foreach (decl : source.decls)
		{
			switch (decl.kind)
			{
				case STRUCT_DECL:
					if (!source.has_methods && !in_initializer) break;
					if (Type* inner = inline_member_type(context, decl, type)) embedded.push(inner);
				case ENUM_DECL:
					EnumDecl* values = decl.as(EnumDecl);
					if (source.has_methods && values.is_inline_backing)
					{
						embedded.push(resolve_in_place(context, values.backing_type.get() ?? null));
						break;
					}
					if (!values.is_constdef) break;
					// Without `inline` only the built-in members are passed on, and in an initializer the fields.
					MemberSource backing = { .type = flatten(context, type), .is_inherited = source.is_inherited };
					if (in_initializer)
					{
						add_member_sources(context, sf, loc, backing, true, sources);
					}
					else if (backing.type)
					{
						sources.push(backing);
					}
				case INTERFACE_DECL:
					// Declared functions pass through all levels; methods added to an interface only reach its direct children.
					foreach (parent : decl.as(InterfaceDecl).interfaces)
					{
						MemberSource extended = { .type = resolve_in_place(context, parent), .has_methods = source.has_methods && !source.is_parent, .is_inherited = true, .is_parent = true };
						add_member_sources(context, sf, loc, extended, in_initializer, sources);
					}
				default:
					break;
			}
		}
		foreach (each : embedded) add_member_sources(context, sf, loc, { .type = each, .has_methods = source.has_methods, .is_inherited = true }, in_initializer, sources);
	}
}

<*
 A member of a value: a field, method or nested type, or one built into its type.
*>
struct Member
{
	<* Null for a built-in member. *>
	Node* node;
	<* The type it was found in, needed to resolve generic parameters. *>
	Type* owner;
	<* Type of a built-in member, like `len` of a slice or `xy` of a vector; null for the others. *>
	Type* builtin;
}

<*
 Member `name` of a value of `type`, or of what a pointer `type` points to; in an initializer only a field. When the
 type is a vector of a generic element, any vector method of that name fits; `overloads`, if given, receives
 all of them.
 @param [&in] context
 @return? NOT_FOUND
*>
fn Member? find_member(AnalyzerContext* context, Type* type, String name, SourceFile* sf = null, Location loc = { -1, -1 }, List{Node*}* overloads = null, bool in_initializer = false)
{
	if (!type || !name.len) return NOT_FOUND~;
	String method_name = name.strip_prefix("@");
	foreach (source : member_sources(context, sf, loc, type, in_initializer))
	{
		foreach (decl : source.decls)
		{
			if (try node = cursor::find_member_in_type(decl, name)) return { .node = node, .owner = source.type };
		}
		// `v.x` is a single element, `v.xy` a new vector.
		if (source.type.kind == TYPE_VECTOR && is_swizzle(name))
		{
			return { .owner = source.type, .builtin = name.len == 1 ? source.type.inner : context.lookup.vector_of(source.type.inner, len_text(name.len), source.type.simd) };
		}
		if (try property = ValueProperty::lookup_field(name, name))
		{
			if (Type* builtin = value_property_type(context, sf, source.type, property)) return { .owner = source.type, .builtin = builtin };
		}
		if (!source.has_methods) continue;
		if (Node* method = pick_method(context, method_candidates(context, source.type).array_view(), method_name, source.type, sf, loc)) return { .node = method, .owner = source.type };
		if (!has_unknown_element(context, source.type)) continue;
		List{DeclInfo*} on_vectors;
		on_vectors.tinit();
		add_chain(&on_vectors, context.registry.vector_methods.get(method_name) ?? null);
		if (Node* method = pick_method(context, on_vectors.array_view(), method_name, source.type, sf, loc, overloads, true)) return { .node = method, .owner = source.type };
	}
	return NOT_FOUND~;
}

fn Type* type_of_symbol(AnalyzerContext* context, SourceFile* sf, Node* sym, Location loc = { -1, -1 })
{
	if (!sym) return null;
	switch (sym.kind)
	{
		case FN_DECL:
			FnDecl* fd = sym.as(FnDecl);
			SourceFile* fn_file = source_file::file_of(context, sym) ?? sf;
			return function_type_of(context, fn_file, fd.ret_type, fd.params, sym.range.start);
		case FAULT_DECL:
			return context.lookup.builtin(FAULT);
		case VAR_DECL:
			VarDecl* vd = sym.as(VarDecl);
			if (try type = vd.type.get())
			{
				return with_length_of(context, source_file::file_of(context, sym) ?? sf, resolve_in_place(context, type), vd.init_expr.get() ?? null);
			}
			if (try init_expr = vd.init_expr.get())
			{
				@resolving(sym) { return type_of(context, source_file::file_of(context, sym) ?? sf, init_expr, init_expr.range.start); };
			}
		case STRUCT_DECL:
		case ENUM_DECL:
		case TYPEDEF_DECL:
		case INTERFACE_DECL:
			return type_of_decl(context, sym, sf, loc);
		case ALIAS_DECL:
			AliasDecl* ad = sym.as(AliasDecl);
			if (ad.alias_kind != IDENT_ALIAS) return type_of_decl(context, sym, sf, loc);
			// `alias tmem = current_temp;` has the type of what it names, with the arguments it writes.
			Node* target = ad.target.get() ?? null;
			if (target)
			{
				@resolving(sym) { return type_of(context, source_file::file_of(context, sym) ?? sf, target, target.range.start); };
			}
		default:
			break;
	}
	return null;
}

<*
 The declaration an alias of a function or variable names, through aliases of
 aliases; `node` itself for anything else. An alias whose target can't be
 resolved is returned as is, and a cycle of aliases ends after `MAX_ALIAS_DEPTH` of them.
 @param [&in] node
*>
fn Node* aliased_declaration(AnalyzerContext* context, Node* node)
{
	CallTarget target = { .decl = node };
	target.follow_aliases(context);
	return target.decl;
}

<*
 The declaration `symbol_name` names at `loc` of `sf` by C3's rules: `mod::name` one of that module; a bare
 name one of the current module, or a type or `@builtin` declaration of a module visible here. Other modules'
 functions, macros, globals, constants and faults need their module named. See `find_path_symbol` for `ambiguous`.
 @param [&in] context
*>
fn Node*? find_symbol_in_context(AnalyzerContext* context, SourceFile* sf, String symbol_name, Location loc = { -1, -1 }, List{Node*}* ambiguous = null)
{
	if (symbol_name.len == 0) return NOT_FOUND~;

	if (try colons = symbol_name.rindex_of("::")) return find_path_symbol(context, sf, loc, symbol_name[:colons], symbol_name[colons + 2..], ambiguous).decl;

	String caller_mod = caller_module(sf, loc);
	if (try mod = context.modules.get(caller_mod))
	{
		if (try sym = find_symbol_in_module(context, mod, symbol_name, sf, loc)) return sym;
	}

	return find_unqualified(context, sf, loc, symbol_name, ambiguous);
}

<*
 Whether `decl` declares a type, which other modules name without their module.
 @param [&in] decl
*>
fn bool is_type_decl(Node* decl)
{
	switch (decl.kind)
	{
		case STRUCT_DECL:
		case ENUM_DECL:
		case TYPEDEF_DECL:
		case INTERFACE_DECL:
			return true;
		case ALIAS_DECL:
			return decl.as(AliasDecl).alias_kind == TYPE_ALIAS;
		default:
			return false;
	}
}

struct TypedNode
{
	Node* node;
	Type* type;
}

<*
 Type of the expression `expr` at `loc` of `sf`; null when unknown. It is optional too when an operand is.
 A call or access is typed once: its compile-time value and its type both ask for what it is made on, at every level.
 @param [&inout] context
*>
fn Type* type_of(AnalyzerContext* context, SourceFile* sf, Node* expr, Location loc = { -1, -1 })
{
	if (!expr || expr.kind == ERROR) return null;
	List{TypedNode} started;
	bool is_outermost = !context.expansion && !context.typed;
	if (is_outermost) context.typed = started.tinit(0);
	defer if (is_outermost) context.typed = null;

	List{TypedNode}* typed = context.expansion ? &context.expansion.typed : context.typed;
	bool is_kept = expr.kind == CALL_EXPR || expr.kind == ACCESS_EXPR;
	if (is_kept)
	{
		foreach (known : *typed)
		{
			if (known.node == expr) return known.type;
		}
	}
	bool may_fail;
	Type* type = composed_type(context, sf, expr, loc.line >= 0 ? loc : expr.range.start, &may_fail);
	if (type && may_fail) type = context.lookup.optional_of(type);
	if (is_kept) typed.push({ expr, type });
	return type;
}

<*
 Type of the operand `expr`, never an optional one. Sets `may_fail` instead, as an optional operand makes the whole
 expression optional.
 @param [&inout] context
 @param [&inout] may_fail
*>
fn Type* operand_type(AnalyzerContext* context, SourceFile* sf, Node* expr, Location loc, bool* may_fail)
{
	if (expr && expr.kind == INITIALIZER_LIST_EXPR)
	{
		foreach (value : expr.as(InitializerListExpr).exprs)
		{
			operand_type(context, sf, value && value.kind == DESIGNATED_INITIALIZER_EXPR ? value.as(DesignatedInitializerExpr).value : value, loc, may_fail);
		}
	}
	Type* type = type_of(context, sf, expr, loc);
	if ((type && type.kind == TYPE_OPTIONAL) || (expr && expr.kind == OPTIONAL_EXPR)) *may_fail = true;
	return value_type(type);
}

<*
 Type of an expression built from operands. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&in] expr
 @param [&inout] may_fail
*>
fn Type* composed_type(AnalyzerContext* context, SourceFile* sf, Node* expr, Location effective_loc, bool* may_fail) @local
{
	Lookup* lookup = &context.lookup;

	switch (expr.kind)
	{
		case LITERAL_EXPR:
			switch (expr.as(LiteralExpr).literal_kind)
			{
				case INT_LITERAL:
				case REAL_LITERAL: return lookup.builtin(expr.as(LiteralExpr).number);
				case STRING_LITERAL: return lookup.string;
				case BOOL_LITERAL: return lookup.builtin(BOOL);
				case BYTES_LITERAL: return lookup.array_of(lookup.builtin(CHAR), len_text(expr.as(LiteralExpr).bytes.len));
				case NULL_LITERAL: return lookup.pointer_to(lookup.builtin(VOID));
				default: return null;
			}
		case GROUP_EXPR:
			return type_of(context, sf, expr.as(GroupExpr).inner, effective_loc);
		case COND_EXPR:
			// A condition, `if (int x = f(), x > 0)`, has the value of its last expression.
			NodeArray exprs = expr.as(CondExpr).exprs;
			return exprs.len ? type_of(context, sf, exprs[^1], effective_loc) : null;
		case TRY_UNWRAP_CHAIN_EXPR:
		case CT_DEFINED_EXPR:
		case CT_FEATURE_EXPR:
			return lookup.builtin(BOOL);
		case CT_STRINGIFY_EXPR:
			return lookup.string;
		case CT_EMBED_EXPR:
			return lookup.slice_of(lookup.builtin(CHAR));
		case COMPILER_CONST_EXPR:
			return constant_type(context, sf, expr.as(CompilerConstExpr));
		case LAMBDA_EXPR:
			LambdaExpr* lambda = expr.as(LambdaExpr);
			Node*? returned = lambda.return_type.get();
			if (catch returned) return null;
			return function_type_of(context, sf, returned, lambda.params, effective_loc);
		case LENGTHOF_EXPR:
			Type* measured = operand_type(context, sf, expr.as(LengthofExpr).inner_expr, effective_loc, may_fail);
			OperatorMatch length = operator_method(context, sf, measured, OV_LEN, loc: effective_loc);
			return length.method ? method_return_type(context, length.method, length.owner) : lookup.builtin(SZ);
		case TERNARY_EXPR:
			TernaryExpr* choice = expr.as(TernaryExpr);
			if (!choice.is_const) return joined_type(context, sf, choice.then_expr, choice.else_expr, effective_loc, may_fail);
			// Only the taken side of `???` is compiled.
			Type* taken = type_of(context, sf, choice.then_expr, effective_loc);
			Type* other = type_of(context, sf, choice.else_expr, effective_loc);
			if (try cond = ct_value(context, sf, choice.cond).as_bool()) return cond ? taken : other;
			return taken == other ? taken : null;
		case CAST_EXPR:
			operand_type(context, sf, expr.as(CastExpr).operand, effective_loc, may_fail);
			return with_length_of(context, sf, resolve(context, sf, expr.as(CastExpr).inner), expr.as(CastExpr).operand);
		case INITIALIZER_LIST_EXPR:
			return lookup.builtin(UNTYPEDLIST);
		case TYPE_EXPR:
			return resolve(context, sf, expr, effective_loc);
		case UNARY_EXPR:
			return unary_type(context, sf, expr.as(UnaryExpr), effective_loc, may_fail);
		case BINARY_EXPR:
			return binary_type(context, sf, expr.as(BinaryExpr), effective_loc, may_fail);
		case POST_UNARY_EXPR:
			UnaryExpr* postfix = &expr.as(PostUnaryExpr).unary;
			Type* operand = type_of(context, sf, postfix.expr, effective_loc);
			// `value!` and `value!!` unwrap.
			return postfix.operator == UNARYOP_RETHROW || postfix.operator == UNARYOP_FORCE_UNWRAP ? value_type(operand) : operand;
		case DESIGNATOR_EXPR:
			DesignatorExpr* des = expr.as(DesignatorExpr);
			Type* collection = indexed_operand(context, sf, des, effective_loc, may_fail);
			if (!collection) return null;
			switch (des.designator_kind)
			{
				case INDEX: return own_element_type(context, sf, indexed_type(context, sf, collection, effective_loc), effective_loc);
				case RANGE: return slice_type(context, sf, collection, effective_loc);
				case PERIOD: return collection;
			}
		case GENERIC_IDENT_EXPR:
			GenericIdentExpr* generic = expr.as(GenericIdentExpr);
			if (generic.left.kind != IDENT_EXPR) return null;
			Node* decl = resolve_name(context, sf, generic.left, generic.left.as(IdentExpr).ident.range.start) ?? null;
			if (!decl) return null;
			Type* declared = canonical(context, type_of_symbol(context, sf, decl, effective_loc));
			return substitute(context, declared, explicit_binding(context, sf, decl, generic));
		case MAYBE_DEREF_EXPR:
			Type* pointer = operand_type(context, sf, expr.as(MaybeDerefExpr).left, effective_loc, may_fail);
			return pointer && pointer.kind == TYPE_POINTER ? pointer.inner : pointer;
		case IDENT_EXPR:
			IdentExpr* ident = expr.as(IdentExpr);
			String id_name = ident.ident.text;
			if (id_name.len == 0) return null;
			if (try path = ident.path_expr.get())
			{
				String mod_name = path.as(PathExpr).path.text.strip_suffix("::");
				return type_of_symbol(context, sf, find_path_symbol(context, sf, effective_loc, mod_name, id_name).decl ?? null, effective_loc);
			}
			Type* local_type;
			if (sf && @ok(find_local_decl_in_file(sf, id_name, &local_type, context, effective_loc))) return local_type;
			foreach (param : generic_params_at(context, sf, effective_loc))
			{
				if (generic_param_name(param) == id_name) return type_of_symbol(context, sf, param, effective_loc);
			}
			if (try sym = find_symbol_in_context(context, sf, id_name, effective_loc)) return in_use(context, type_of_symbol(context, sf, sym, effective_loc));
			return null;
		case ACCESS_EXPR:
			AccessExpr* acc = expr.as(AccessExpr);
			// A property of a type or of a reflected symbol folds at compile time; `len` also of a list.
			String member = acc.member.spelling();
			if (@ok(TypeProperty::lookup_field(name, member)) || @ok(ReflectProperty::lookup_field(name, member)) || member == ValueProperty.LEN.name)
			{
				if (try value = ct_value(context, sf, expr)) return value.runtime_type(context);
			}
			Type* parent_type = operand_type(context, sf, acc.left, effective_loc, may_fail);
			if (!parent_type) return null;
			return member_type(context, sf, parent_type, acc.member.spelling(), effective_loc);
		case CALL_EXPR:
			CallExpr* call = expr.as(CallExpr);
			if (call.callee.kind == ACCESS_EXPR && call.callee.as(AccessExpr).access_kind == STATIC)
			{
				AccessExpr* acc = call.callee.as(AccessExpr);
				switch (TypeProperty::lookup_field(name, acc.member.spelling()) ?? TypeProperty.TYPEID)
				{
					case FROM_ORDINAL: return type_of(context, sf, acc.left, effective_loc);
					case LOOKUP_FIELD:
						Type* type = type_of(context, sf, acc.left, effective_loc);
						return type ? lookup.optional_of(type) : null;
					default: break;
				}
			}
			if (call.callee.kind == BUILTIN_EXPR) return builtin_type(context, sf, call, effective_loc, may_fail);
			CallTarget target = call_target(context, sf, call);
			if (target.receiver && target.receiver.kind == TYPE_OPTIONAL) *may_fail = true;
			if (target.decl && target.decl.kind == MACRO_DECL) return macro_type(context, sf, call, &target, effective_loc, may_fail);
			foreach (arg : call.args)
			{
				operand_type(context, sf, arg && arg.kind == NAMED_ARG_EXPR ? arg.as(NamedArgExpr).value : arg, effective_loc, may_fail);
			}
			// A variable is called through the function type of its value.
			if (!target.decl || target.decl.kind == VAR_DECL)
			{
				AccessExpr* held = call.callee.kind == ACCESS_EXPR ? call.callee.as(AccessExpr) : null;
				Type* callee = held ? member_type(context, sf, target.receiver, held.member.spelling(), effective_loc) : operand_type(context, sf, call.callee, effective_loc, may_fail);
				callee = canonical(context, callee);
				if (callee && callee.kind == TYPE_POINTER) callee = canonical(context, callee.inner);
				return callee && callee.kind == TYPE_FUNCTION ? callee.inner : null;
			}
			return substitute(context, resolve_in_place(context, return_type(target.decl) ?? null), target.binding);
		case VAARG_EXPR:
			VaargExpr* vaarg = expr.as(VaargExpr);
			if (!@ok(vaarg.expr.get())) return lookup.builtin(SZ);
			return context.expansion ? context.expansion.vaarg_type(context, sf, vaarg, may_fail) : null;
		default:
			return null;
	}
}

<*
 Fills in an open length like `int[*]` from `value`, an array, constant string or initializer list. `given` is the type of
 `value`, when already known. Other types are returned as they are.
*>
fn Type* with_length_of(AnalyzerContext* context, SourceFile* sf, Type* type, Node* value, Type* given = null)
{
	if (!type || type.len != "*" || !value) return type;
	@resolving(value)
	{
		Lookup* lookup = &context.lookup;
		if (value.kind != INITIALIZER_LIST_EXPR)
		{
			if (!given) given = type_of(context, sf, value);
			given = flatten(context, value_type(given));
			if (!given) return type;
			// Constant strings are the only slices of known length.
			if (given.kind == TYPE_SLICE) return lookup.with_len(type, len_text(ct_value(context, sf, value).as_string().len)) ?? type;
			return given.kind == TYPE_ARRAY || given.kind == TYPE_VECTOR ? lookup.with_len(type, given.len) : type;
		}
		InitializerListExpr* list = value.as(InitializerListExpr);
		sz len = list.literal_count ?: list.exprs.len;
		sz reached;
		foreach (each : list.exprs)
		{
			if (!each || each.kind == SPLAT_EXPR || each.kind == VASPLAT_EXPR) return type;
			if (each.kind != DESIGNATED_INITIALIZER_EXPR) continue;
			// `[5] = value` makes the list at least six elements long.
			Node* path = each.as(DesignatedInitializerExpr).path;
			while (path && path.kind == DESIGNATOR_EXPR && @ok(path.as(DesignatorExpr).path.get())) path = path.as(DesignatorExpr).path.get()!!;
			if (!path || path.kind != DESIGNATOR_EXPR || path.as(DesignatorExpr).designator_kind == PERIOD) return type;
			RangeExpr* range = path.as(DesignatorExpr).data.range.as(RangeExpr);
			sz? last = ct_value(context, sf, (range.end.get() ?? range.start.get()) ?? null).as_index();
			if (catch last) return type;
			reached = max(reached, last + 1);
			len = reached;
		}
		return lookup.with_len(type, len_text(len));
	};
	return type;
}

<*
 Type of the compiler constant `$$name`, or null.
 @param [&in] expr
*>
fn Type* constant_type(AnalyzerContext* context, SourceFile* sf, CompilerConstExpr* expr) @local
{
	Lookup* lookup = &context.lookup;
	BuiltinConstant? constant = BuiltinConstant::lookup_field(name, expr.name.text);
	if (catch constant) return null;
	switch (constant.result)
	{
		case OWN_FUNCTION:
			foreach_r (outer : ancestors_of(sf, expr))
			{
				if (outer.kind == LAMBDA_EXPR) return type_of(context, sf, outer);
				if (outer.kind == FN_DECL) return type_of_symbol(context, sf, outer, outer.range.start);
			}
			return null;
		case PANIC_FUNCTION:
			Type*[*] params = { lookup.string, lookup.string, lookup.string, lookup.builtin(INT), lookup.string, lookup.slice_of(lookup.builtin(ANY)) };
			return lookup.function(lookup.builtin(VOID), &params, false);
		default:
			return fixed_type(lookup, constant.result);
	}
}

<*
 Type of `x` in `x[i]` or `x[a..b]`. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&in] element
 @param [&inout] may_fail
*>
fn Type* indexed_operand(AnalyzerContext* context, SourceFile* sf, DesignatorExpr* element, Location loc, bool* may_fail) @local
{
	if (element.designator_kind != PERIOD && element.data.range && element.data.range.kind == RANGE_EXPR)
	{
		RangeExpr* range = element.data.range.as(RangeExpr);
		operand_type(context, sf, range.start.get() ?? null, loc, may_fail);
		operand_type(context, sf, range.end.get() ?? null, loc, may_fail);
	}
	return operand_type(context, sf, element.path.get() ?? null, loc, may_fail);
}

<*
 The type named `name` at `loc` of `sf`, as `String` for a string literal; without a declaration when none is visible.
 @param [&in] context
*>
fn Type* named_type(AnalyzerContext* context, SourceFile* sf, Location loc, String name)
{
	if (try decl = find_type_node_in_context(context, sf, name, loc)) return type_of_decl(context, decl, sf, loc);
	return context.lookup.named(name, name);
}

struct AncestorSearch
{
	Node* target;
	List{Node*} stack;
	bool found;
}

fn ChildVisitResult ancestor_enter(Node* child, Node* parent, void* user_data) @local
{
	AncestorSearch* search = user_data;
	search.stack.push(child);
	if (child == search.target)
	{
		search.found = true;
		return BREAK;
	}
	if (!child || child.kind == ERROR || !child.range.contains_range(search.target.range)) return CONTINUE;
	return RECURSE;
}

fn ChildVisitResult ancestor_exit(Node* child, Node* parent, void* user_data) @local
{
	AncestorSearch* search = user_data;
	search.stack.remove_last();
	return CONTINUE;
}

<*
 Path from a top-level statement down to `target` (inclusive), or empty.
 @require target != null
*>
fn List{Node*} ancestors_of(SourceFile* sf, Node* target)
{
	AncestorSearch search = {.target = target };
	search.stack.tinit();
	// The declaration holding `target` is found by binary search; scanning every statement is the fallback.
	Node*? top = enclosing_top_level(sf, target.range.start);
	if (try top && top.kind != ERROR)
	{
		cursor::visit(top, null, {.on_enter = &ancestor_enter,.on_exit = &ancestor_exit }, &search);
		if (search.found) return search.stack;
		search.stack.clear();
	}
	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		cursor::visit(stmt, null, {.on_enter = &ancestor_enter,.on_exit = &ancestor_exit }, &search);
		if (search.found) return search.stack;
	}
	search.stack.clear();
	return search.stack;
}

<*
 Label declared by the statement `stmt`, or null.
 @param [&in] stmt
*>
fn Ident*? label_of(Node* stmt)
{
	switch (stmt.kind)
	{
		case IF_STMT: return stmt.as(IfStmt).label.get();
		case SWITCH_STMT: return stmt.as(SwitchStmt).label.get();
		case FOR_STMT: return stmt.as(ForStmt).label.get();
		case WHILE_STMT: return stmt.as(WhileStmt).label.get();
		case DO_WHILE_STMT: return stmt.as(DoWhileStmt).label.get();
		case FOREACH_STMT: return stmt.as(ForeachStmt).label.get();
		default: return NOT_FOUND~;
	}
}

<*
 Label the break, continue or nextcase `stmt` jumps to, or null.
 @param [&in] stmt
*>
fn Ident*? jump_label(Node* stmt)
{
	switch (stmt.kind)
	{
		case CONTINUE_BREAK_STMT: return stmt.as(ContinueBreakStmt).label.get();
		case NEXTCASE_STMT: return stmt.as(NextcaseStmt).label.get();
		default: return NOT_FOUND~;
	}
}

<*
 Labeled statements enclosing `loc` in its function, innermost first.
*>
fn List{Node*} enclosing_labeled(SourceFile* sf, Location loc)
{
	List{Node*} labeled;
	labeled.tinit();
	Node*? node = node_at(sf, loc);
	if (catch node) return labeled;
	List{Node*} stack = ancestors_of(sf, node);
	foreach_r (ancestor : stack)
	{
		if (ancestor.kind == LAMBDA_EXPR) break;
		if (@ok(label_of(ancestor))) labeled.push(ancestor);
	}
	return labeled;
}

<*
 Type reached by applying a `.a[i].b` designator chain to `owner`.
*>
fn Type* designator_chain_type(AnalyzerContext* context, SourceFile* sf, Type* owner, Node* des) @local
{
	if (!des || des.kind != DESIGNATOR_EXPR || !owner) return null;
	DesignatorExpr* designator = des.as(DesignatorExpr);
	Type* base = designator_chain_type(context, sf, owner, designator.path.get() ?? null) ?: owner;
	if (designator.designator_kind != PERIOD) return builtin_element(context, base);
	if (try field = designator.data.field.get() && field.kind == IDENT_EXPR) return member_type(context, sf, base, field.as(IdentExpr).ident.text, in_initializer: true);
	return null;
}

<*
 What a call invokes: a function, a macro or a function pointer, its
 parameters, and the index of the first parameter that takes an argument,
 1 when the receiver of a method call is passed as `self`. `binding` holds
 the generic arguments of the call: the receiver's, as for `list.push` on a
 `List{Entry}`, or the explicit ones of `first{Entry}(...)`.
*>
struct CallTarget
{
	Node* decl;
	<* Identifier the call names `decl` by, when it does. *>
	Ident* name;
	<* Type of `x` in `x.name()`. *>
	Type* receiver;
	NodeArray params;
	sz first_param;
	GenericBinding binding;
}

<*
 The parameter that takes the positional argument `position`: a variadic one takes every argument from its own on.
 @return? NOT_FOUND
*>
fn VarDecl*? CallTarget.param_taking(&self, sz position)
{
	foreach (idx, param : self.params)
	{
		if (idx < self.first_param || !param || param.kind != VAR_DECL) continue;
		if (idx == position + self.first_param || param.as(VarDecl).var_flags.is_variadic) return param.as(VarDecl);
	}
	return NOT_FOUND~;
}

<*
 Target of `call`, resolved through its name token.
 @param [&in] call
*>
fn CallTarget call_target(AnalyzerContext* context, SourceFile* sf, CallExpr* call) => callee_target(context, sf, call.callee);

<*
 The function, macro or function pointer `callee` refers to.
 @param [&in] callee
*>
fn CallTarget callee_target(AnalyzerContext* context, SourceFile* sf, Node* callee) @local
{
	AccessExpr* access = callee.kind == ACCESS_EXPR ? callee.as(AccessExpr) : null;
	Node*? name = access ? access.member.get() : callee;
	if (catch name) return {};
	GenericIdentExpr* generic = name.kind == GENERIC_IDENT_EXPR ? name.as(GenericIdentExpr) : null;
	if (generic) name = generic.left;
	if (name.kind != IDENT_EXPR) return {};
	return target_of(context, sf, name, access, generic);
}

<*
 Target called through the callee name `name`, the member of `access` if not null.
 @param [&in] name
*>
fn CallTarget target_of(AnalyzerContext* context, SourceFile* sf, Node* name, AccessExpr* access, GenericIdentExpr* generic) @local
{
	// At the identifier: in `mod::name` the start is on `mod::`, naming the module.
	Ident* ident = name.kind == IDENT_EXPR ? name.as(IdentExpr).ident : null;
	Location at = ident ? ident.range.start : name.range.start;
	// Type the receiver only once, or the cost doubles with every call of a chain.
	Type* receiver = access ? type_of(context, sf, access.left, at) : null;
	Node*? named = access ? resolve_member(context, sf, name, receiver, at) : resolve_name(context, sf, name, at);
	if (catch named) return { .receiver = receiver };
	CallTarget target = { .decl = named, .name = ident, .receiver = receiver };
	if (access)
	{
		target.binding = member_binding(context, sf, receiver, named);
	}
	else if (generic)
	{
		target.binding = explicit_binding(context, sf, named, generic);
	}
	else if (context.expansion)
	{
		// A bare name inside a generic module uses the arguments of that module.
		target.binding = context.expansion.binding;
	}
	target.follow_aliases(context);
	Node* decl = target.decl;
	bool callable = decl.kind == FN_DECL || decl.kind == MACRO_DECL || (decl.kind == VAR_DECL && @ok(function_type(context, sf, decl.as(VarDecl).type.get())));
	if (!callable) return { .receiver = receiver };
	target.params = callable_params(context, sf, decl);
	if (access && target.params && @ok(receiver_type_expr(decl)) && access.left.kind != TYPE_EXPR) target.first_param = 1;
	return target;
}

<*
 Follows the aliases of functions and variables to what they name. The arguments an alias writes, as
 `{Point}` in `alias gp = get{Point};`, bind its target's parameters, after the alias's own parameters
 are bound by the binding so far.
*>
fn void CallTarget.follow_aliases(&self, AnalyzerContext* context)
{
	for (int depth = 0; depth < MAX_ALIAS_DEPTH; depth++)
	{
		Node* current = self.decl;
		if (current.kind != ALIAS_DECL || current.as(AliasDecl).alias_kind != IDENT_ALIAS) return;
		Node* target = current.as(AliasDecl).target.get() ?? null;
		SourceFile* alias_sf = source_file::file_of(context, current) ?? null;
		if (!target || !alias_sf) return;
		GenericIdentExpr* written = target.kind == GENERIC_IDENT_EXPR ? target.as(GenericIdentExpr) : null;
		Node* name = written ? written.left : target;
		Location at = name.kind == IDENT_EXPR ? name.as(IdentExpr).ident.range.start : name.range.start;
		Node* next = resolve_name(context, alias_sf, name, at) ?? null;
		if (!next || next == current) return;
		if (written)
		{
			GenericBinding inner = explicit_binding(context, alias_sf, next, written);
			inner.args = substitute_all(context, inner.args, self.binding);
			self.binding = inner;
		}
		self.decl = next;
	}
}

<*
 Parameters of the callable `decl`, or none.
 @param [&in] decl
*>
fn NodeArray callable_params(AnalyzerContext* context, SourceFile* sf, Node* decl)
{
	switch (decl.kind)
	{
		case FN_DECL:
			return decl.as(FnDecl).params;
		case MACRO_DECL:
			return decl.as(MacroDecl).params;
		case VAR_DECL:
			return function_type(context, sf, decl.as(VarDecl).type.get()).func.params ?? {};
		default:
			return {};
	}
}

<*
 The `fn` type `type` is, directly or through aliases, or null.
*>
fn TypeExpr*? function_type(AnalyzerContext* context, SourceFile* sf, Node* type)
{
	for (int depth = 0; depth < MAX_ALIAS_DEPTH && type && type.kind == TYPE_EXPR; depth++)
	{
		TypeExpr* te = type.as(TypeExpr);
		if (te.type_kind == TYPE_FUNCTION) return te;
		if (te.type_kind != TYPE_IDENTIFIER) return NOT_FOUND~;
		Node* decl = named_type_decl(context, sf, type)!;
		if (decl.kind != ALIAS_DECL) return NOT_FOUND~;
		sf = source_file::file_of(context, decl)!;
		type = decl.as(AliasDecl).target.get()!;
	}
	return NOT_FOUND~;
}

<*
 The generic parameters of `decl` bound to the arguments `generic` names it with, as `{int}` in `get{int}`.
 @param [&in] generic
*>
fn GenericBinding explicit_binding(AnalyzerContext* context, SourceFile* sf, Node* decl, GenericIdentExpr* generic) @local
{
	Type*[] args = alloc::new_array(tmem, Type*, generic.exprs.len);
	foreach (idx, arg : generic.exprs) args[idx] = resolve_argument(context, sf, arg, arg ? arg.range.start : generic.range.start);
	return { generic_param_types(context, decl), args };
}

fn bool names_param(Node* expr, String name)
{
	return expr && expr.kind == IDENT_EXPR && expr.as(IdentExpr).ident.text == name;
}

<*
 Type of the parameter receiving argument `arg` of `call`, or null.
 `arg` is either a positional argument or the value of a named one.
 @param [&in] call
*>
fn Type* call_param_type(AnalyzerContext* context, SourceFile* sf, CallExpr* call, Node* arg, String arg_name) @local
{
	CallTarget target = call_target(context, sf, call);
	if (!target.decl) return null;
	if (arg_name.len) return param_type(context, sf, target, call, target.params[param_named(target.params, arg_name)].as(VarDecl)) ?? null;

	foreach (idx, call_arg : call.args)
	{
		if (call_arg != arg) continue;
		return param_type(context, sf, target, call, target.param_taking(idx)) ?? null;
	}
	return null;
}

<*
 Type of the value of the DESIGNATED_INITIALIZER_EXPR at `stack[idx]`, or null.
*>
fn Type* designated_value_type(AnalyzerContext* context, SourceFile* sf, Node*[] stack, sz idx) @local
{
	if (idx < 1 || stack[idx - 1].kind != INITIALIZER_LIST_EXPR) return null;
	Type* owner = expected_type(context, sf, stack, idx - 1);
	return designator_chain_type(context, sf, owner, stack[idx].as(DesignatedInitializerExpr).path);
}

<*
 Adds the fields that the values of an initializer of `decl` set to `out`, in order: the fields of an unnamed member
 for itself, and only the first of a union.
 @param [&in] decl
 @param [&inout] out
*>
fn void add_positional_fields(StructDecl* decl, List{Node*}* out) @local
{
	foreach (member : cursor::struct_members(decl))
	{
		if (member.kind == STRUCT_DECL && !@ok(member.as(StructDecl).name.get()))
		{
			add_positional_fields(member.as(StructDecl), out);
		}
		else
		{
			out.push(member);
		}
		if (decl.is_union) return;
	}
}

<*
 Type of the value at `position` of the initializer list that ends `stack`; null when it has no such value.
*>
fn Type* initializer_element_type(AnalyzerContext* context, SourceFile* sf, Node*[] stack, sz position) @local
{
	sz idx = stack.len - 1;
	// A value associated with an enum's has the type of its parameter.
	if (idx >= 2 && stack[idx - 1].kind == VAR_DECL && stack[idx - 1].as(VarDecl).assoc_values.is(stack[idx]) && stack[idx - 2].kind == ENUM_DECL)
	{
		NodeArray params = stack[idx - 2].as(EnumDecl).assoc_params;
		if (position < 0 || position >= params.len || !params[position] || params[position].kind != VAR_DECL) return null;
		return resolve(context, sf, params[position].as(VarDecl).type.get() ?? null);
	}
	Type* owner = expected_type(context, sf, stack, idx);
	Node*? decl = decl_of(context, flatten(context, owner), sf);
	if ((decl.kind ?? NodeKind.ERROR) != STRUCT_DECL) return builtin_element(context, owner);
	List{Node*} fields;
	fields.tinit();
	add_positional_fields(decl!!.as(StructDecl), &fields);
	if (position < 0 || position >= fields.len()) return null;
	return member_type(context, sf, owner, cursor::decl_name(fields[position]).text ?? "", in_initializer: true);
}

<*
 Type the expression at `stack[idx]` is expected to have from where it is used, as c3c infers an
 initializer list or a bare enum value: what it initializes or is assigned, compared or passed to,
 the `switch` it is a case of, what the function returns, or its slot in an initializer. Null
 elsewhere, as in a cast.
 @require idx >= 0
*>
fn Type* expected_type(AnalyzerContext* context, SourceFile* sf, Node*[] stack, sz idx) @local
{
	Node* list = stack[idx];
	while (idx > 0 && stack[idx - 1].kind == GROUP_EXPR) list = stack[--idx];
	if (idx == 0) return null;
	Node* parent = stack[idx - 1];
	switch (parent.kind)
	{
		case VAR_DECL:
			VarDecl* vd = parent.as(VarDecl);
			if (!vd.init_expr.is(list)) return null;
			// A constdef value can be set to another value of the same constdef.
			if (idx >= 2 && stack[idx - 2].kind == ENUM_DECL) return type_of_decl(context, stack[idx - 2], sf, list.range.start);
			return resolve(context, sf, vd.type.get() ?? null);
		case COMPOUND_LITERAL_EXPR:
			return resolve(context, sf, parent.as(CompoundLiteralExpr).type_expr);
		case CAST_EXPR:
			// `(Type){ ... }` compound literal.
			CastExpr* ce = parent.as(CastExpr);
			return ce.operand == list ? resolve(context, sf, ce.inner) : null;
		case INITIALIZER_LIST_EXPR:
			return initializer_element_type(context, sf, stack[:idx], array::index_of(parent.as(InitializerListExpr).exprs, list) ?? -1);
		case DESIGNATED_INITIALIZER_EXPR:
			if (parent.as(DesignatedInitializerExpr).value != list) return null;
			return designated_value_type(context, sf, stack, idx - 1);
		case CALL_EXPR:
			// Only an argument has a parameter's type; the callee is what names the call.
			if (parent.as(CallExpr).callee == list) return null;
			return call_param_type(context, sf, parent.as(CallExpr), list, "");
		case NAMED_ARG_EXPR:
			NamedArgExpr* na = parent.as(NamedArgExpr);
			if (na.value != list || idx < 2 || stack[idx - 2].kind != CALL_EXPR) return null;
			return call_param_type(context, sf, stack[idx - 2].as(CallExpr), parent, na.name.text);
		case BINARY_EXPR:
			BinaryExpr* be = parent.as(BinaryExpr);
			switch (be.op)
			{
				case OP_ASSIGN:
					if (be.right != list) return null;
					Type* assigned = type_of(context, sf, be.left, list.range.start);
					// `a[1..2] = b` assigns `b` to each element.
					bool is_slice = be.left.kind == DESIGNATOR_EXPR && be.left.as(DesignatorExpr).designator_kind == RANGE;
					return is_slice ? builtin_element(context, assigned) : assigned;
				// Only the right side takes the other's type.
				case OP_ADD_ASSIGN:
				case OP_SUB_ASSIGN:
				case OP_MULT_ASSIGN:
				case OP_DIV_ASSIGN:
				case OP_MOD_ASSIGN:
				case OP_BIT_AND_ASSIGN:
				case OP_BIT_OR_ASSIGN:
				case OP_BIT_XOR_ASSIGN:
				case OP_SHL_ASSIGN:
				case OP_SHR_ASSIGN:
				case OP_EQ:
				case OP_NE:
				case OP_GT:
				case OP_GE:
				case OP_LT:
				case OP_LE:
					return be.right == list ? type_of(context, sf, be.left, list.range.start) : null;
				// `a ?? b` and `a ?: b`: `b` is what the whole is.
				case OP_ELSE:
				case OP_ELVIS:
					return be.right == list ? expected_type(context, sf, stack, idx - 1) : null;
				// Both sides are the `constdef` the whole is, or the right one that of the left.
				case OP_ADD:
				case OP_SUB:
				case OP_MULT:
				case OP_DIV:
				case OP_MOD:
				case OP_BIT_AND:
				case OP_BIT_OR:
				case OP_BIT_XOR:
				case OP_SHL:
				case OP_SHR:
					Type* whole = expected_type(context, sf, stack, idx - 1);
					if (is_constdef(context, whole)) return whole;
					if (be.right != list) return null;
					Type* left = type_of(context, sf, be.left, list.range.start);
					return is_constdef(context, left) ? left : null;
				default:
					return null;
			}
		case UNARY_EXPR:
			Type* result = expected_type(context, sf, stack, idx - 1);
			switch (parent.as(UnaryExpr).operator)
			{
				case UNARYOP_NEG:
				case UNARYOP_PLUS:
				case UNARYOP_BITNEG:
					return is_constdef(context, result) ? result : null;
				case UNARYOP_TADDR:
					Type* pointer = canonical(context, value_type(result));
					return pointer && pointer.kind == TYPE_POINTER ? pointer.inner : null;
				default:
					return null;
			}
		case RANGE_EXPR:
			if (idx < 2 || stack[idx - 2].kind != DESIGNATOR_EXPR) return null;
			DesignatorExpr* designator = stack[idx - 2].as(DesignatorExpr);
			if (designator.designator_kind != INDEX) return null;
			Type* indexed = indexed_type(context, sf, type_of(context, sf, designator.path.get() ?? null, list.range.start), list.range.start);
			return overload_param_type(context, index_overload(context, sf, indexed, list.range.start), 1);
		case FOREACH_STMT:
			ForeachStmt* loop = parent.as(ForeachStmt);
			if (loop.enumeration != list) return null;
			Type* element = resolve(context, sf, loop.variable.as(VarDecl).type.get() ?? null);
			return element ? context.lookup.slice_of(element) : null;
		case TERNARY_EXPR:
			return parent.as(TernaryExpr).cond == list ? null : expected_type(context, sf, stack, idx - 1);
		case CASE_STMT:
		case NEXTCASE_STMT:
			if (parent.kind == CASE_STMT && parent.as(CaseStmt).body == list) return null;
			// `nextcase label: value` is a case of the `switch` so labeled.
			String label = jump_label(parent).text ?? "";
			for (sz level = idx - 1; level > 0; level--)
			{
				Node* ancestor = stack[level - 1];
				if (label.len && (label_of(ancestor).text ?? "") != label) continue;
				if (ancestor.kind == SWITCH_STMT) return type_of(context, sf, ancestor.as(SwitchStmt).cond.get() ?? null, list.range.start);
				if (ancestor.kind == CT_SWITCH_STMT) return type_of(context, sf, ancestor.as(CtSwitchStmt).cond.get() ?? null, list.range.start);
			}
			return null;
		case RETURN_STMT:
			for (sz level = idx; level > 0; level--)
			{
				Node* ancestor = stack[level - 1];
				if (ancestor.kind == FN_DECL || ancestor.kind == MACRO_DECL) return resolve(context, sf, return_type(ancestor) ?? null);
				if (ancestor.kind == LAMBDA_EXPR) return resolve(context, sf, ancestor.as(LambdaExpr).return_type.get() ?? null);
			}
			return null;
		default:
			return null;
	}
}

<*
 The expression slot at `loc`: the gap of a missing expression or the expression written there.
*>
struct ExpressionSlot
{
	<* Type the slot is expected to have, by where it is used; null when nothing expects one. *>
	Type* expected;
	<* What holds the slot, groups skipped: a declaration, call, operator, statement or initializer. *>
	Node* parent;
}

fn ExpressionSlot expression_slot_at(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	Node*? node = node_at(sf, loc);
	if (catch node) return {};
	List{Node*} stack = ancestors_of(sf, node);
	sz idx = stack.len() - 1;
	// Right before an expression its parent holds, as in `int x = ⏎ y;`, that expression is the slot.
	sz next = sf.lexer.first_token_at(loc);
	if (next < sf.lexer.tokens.len() && node.kind != ERROR)
	{
		Location next_start = sf.lexer.tokens[next].start;
		if (try after = node_at(sf, next_start))
		{
			List{Node*} chain = ancestors_of(sf, after);
			foreach (pos, chain_node : chain)
			{
				if (chain_node != node || pos + 1 >= chain.len() || chain[pos + 1].range.start != next_start) continue;
				stack = chain;
				idx = pos + 1;
				break;
			}
		}
	}
	// Inside a call's parentheses where no argument is written yet: the slot of the next argument.
	if (node.kind == CALL_EXPR && stack[idx] == node && node.as(CallExpr).callee.range.end.before(loc))
	{
		CallExpr* call = node.as(CallExpr);
		sz position;
		foreach (arg : call.args)
		{
			if (arg && !loc.before(arg.range.end)) position++;
		}
		CallTarget target = call_target(context, sf, call);
		return { param_type(context, sf, target, call, target.param_taking(position)) ?? null, node };
	}
	// Between the values of an initializer list: use the type of the next one.
	if (node.kind == INITIALIZER_LIST_EXPR && stack[idx] == node && node.range.start.before(loc) && loc.before(node.range.end))
	{
		InitializerListExpr* values = node.as(InitializerListExpr);
		sz position = values.literal_count;
		foreach (value : values.exprs)
		{
			if (value && value.range.end.before(loc)) position++;
		}
		return { initializer_element_type(context, sf, stack.array_view(), position), node };
	}
	if (idx < 1) return {};
	sz parent = idx - 1;
	while (parent > 0 && stack[parent].kind == GROUP_EXPR) parent--;
	return { expected_type(context, sf, stack.array_view(), idx), stack[parent] };
}

<*
 A call and the argument of it a location is in.
*>
struct CallSite
{
	CallExpr* call;
	<* Index of the argument, counting from the first written one. *>
	sz argument;
}

<*
 The innermost call whose argument list holds `loc`: after its `(`, before its `)` when it has one.
 @return? NOT_FOUND
*>
fn CallSite? call_site_at(SourceFile* sf, Location loc)
{
	Token[] tokens = sf.lexer.tokens.array_view();
	Node* node = node_at(sf, loc)!;
	foreach_r (ancestor : ancestors_of(sf, node))
	{
		if (ancestor.kind != CALL_EXPR) continue;
		CallExpr* call = ancestor.as(CallExpr);
		if (!call.callee.range.end.before(loc)) continue;
		// The token after the last argument, past a trailing comma, closes the list when it is `)`.
		Location last_end = call.args.len ? call.args[^1].range.end : call.callee.range.end;
		sz after = sf.lexer.first_token_at(last_end);
		if (after < tokens.len && tokens[after].kind == LPAREN && !call.args.len) after++;
		if (after < tokens.len && tokens[after].kind == COMMA) after++;
		if (after < tokens.len && tokens[after].kind == RPAREN && tokens[after].start.before(loc)) continue;
		sz argument;
		foreach (idx, arg : call.args)
		{
			if (!arg || loc.before(arg.range.end) || loc == arg.range.end) break;
			// An argument before `loc` counts once the comma after it is written.
			sz next = sf.lexer.first_token_at(arg.range.end);
			if (next < tokens.len && tokens[next].kind == COMMA && tokens[next].start.before(loc)) argument = idx + 1;
		}
		return { call, argument };
	}
	return NOT_FOUND~;
}

<*
 Type expected at `loc` inside an initializer list, or null: the list's type
 at an element, the type whose member the designator `.a.|` names, or the
 type of the value after `.a =`.
*>
fn Type* initializer_slot_type(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	Node*? node = node_at(sf, loc);
	if (catch node) return null;
	List{Node*} stack = ancestors_of(sf, node);
	Node*[] view = stack.array_view();
	sz top = stack.len() - 1;
	if (top > 0 && stack[top - 1].kind == DESIGNATOR_EXPR && stack[top - 1].as(DesignatorExpr).data.field == node) node = stack[--top];
	Node* parent = top > 0 ? stack[top - 1] : null;

	switch
	{
		case node.kind == INITIALIZER_LIST_EXPR:
			return expected_type(context, sf, view, top);
		case node.kind == DESIGNATED_INITIALIZER_EXPR:
			return designated_value_type(context, sf, view, top);
		case node.kind == DESIGNATOR_EXPR:
			sz idx = top;
			while (idx > 0 && stack[idx - 1].kind == DESIGNATOR_EXPR) idx--;
			if (idx > 0 && stack[idx - 1].kind == DESIGNATED_INITIALIZER_EXPR) idx--;
			if (idx < 1 || stack[idx - 1].kind != INITIALIZER_LIST_EXPR) return null;
			Type* owner = expected_type(context, sf, view, idx - 1);
			return designator_chain_type(context, sf, owner, node.as(DesignatorExpr).path.get() ?? null) ?: owner;
		case !parent:
			return null;
		case parent.kind == DESIGNATED_INITIALIZER_EXPR && parent.as(DesignatedInitializerExpr).value == node:
			return designated_value_type(context, sf, view, top - 1);
		case parent.kind == INITIALIZER_LIST_EXPR:
			return expected_type(context, sf, view, top - 1);
		default:
			return null;
	}
}

<*
 Innermost `switch` or `$switch` statement around `loc`, or null.
*>
fn Node*? enclosing_switch(SourceFile* sf, Location loc)
{
	Node* node = node_at(sf, loc)!;
	foreach_r (ancestor : ancestors_of(sf, node))
	{
		if (ancestor.kind == SWITCH_STMT || ancestor.kind == CT_SWITCH_STMT) return ancestor;
	}
	return NOT_FOUND~;
}

<*
 If `target` is the field identifier of a `.field` designator inside an
 initializer list, set `is_designator` and return the field declaration
 (null when the initialized type cannot be determined). `overloads`, if given, receives that of every type
 it can be.
 @param [&out] is_designator
*>
fn Node*? resolve_designator_field(AnalyzerContext* context, SourceFile* sf, Node* target, bool* is_designator, List{Node*}* overloads)
{
	*is_designator = false;
	if (!target || target.kind != IDENT_EXPR) return NOT_FOUND~;
	List{Node*} stack = ancestors_of(sf, target);
	if (stack.len() < 2 || stack[^2].kind != DESIGNATOR_EXPR) return NOT_FOUND~;
	DesignatorExpr* designator = stack[^2].as(DesignatorExpr);
	if (designator.designator_kind != PERIOD || designator.data.field != target) return NOT_FOUND~;
	*is_designator = true;

	sz level = stack.len() - 2;
	while (level > 0 && stack[level - 1].kind == DESIGNATOR_EXPR) level--;
	if (level > 0 && stack[level - 1].kind == DESIGNATED_INITIALIZER_EXPR) level--;
	if (level < 1 || stack[level - 1].kind != INITIALIZER_LIST_EXPR) return NOT_FOUND~;

	Node*[] view = stack.array_view();
	Type* owner = expected_type(context, sf, view, level - 1);
	Type* base = designator_chain_type(context, sf, owner, designator.path.get() ?? null) ?: owner;
	return member_of_possible_types(context, sf, base, target.as(IdentExpr).ident.text, {-1, -1}, overloads, in_initializer: true);
}

<*
 First member `name` among the types `type` can be. `overloads`, if given, receives all of them.
 @return? NOT_FOUND
*>
fn Node*? member_of_possible_types(AnalyzerContext* context, SourceFile* sf, Type* type, String name, Location loc, List{Node*}* overloads, bool in_initializer = false) @local
{
	Node*? first = NOT_FOUND~;
	foreach (possible : possible_types(context, type, sf, loc))
	{
		Node* node = find_member(context, possible, name, sf, loc, overloads, in_initializer).node ?? null;
		if (!node) continue;
		if (!overloads) return node;
		if (!overloads.contains(node)) overloads.push(node);
		if (!@ok(first)) first = node;
	}
	return first;
}

<*
 Innermost node under `loc`. `find_at` treats range ends as inclusive, so
 at the first character of `name` in `mod::name` it yields the `mod::`
 PATH_EXPR; the cursor is then on the name, owned by the parent.
*>
fn Node*? node_at(SourceFile* sf, Location loc)
{
	if (!sf) return NOT_FOUND~;
	Range at = {.start = loc,.end = loc };
	// The declaration holding `loc` is found by binary search; scanning every statement is the fallback.
	Node*? in_top = NOT_FOUND~;
	if (try top = enclosing_top_level(sf, loc)) in_top = cursor::find_at((Node*[1]){ top }[..], at);
	Node* node = in_top ?? cursor::find_at(sf.ast.statements.array_view(), at)!;
	if (node.kind != PATH_EXPR || node.range.contains(loc)) return node;
	List{Node*} stack = ancestors_of(sf, node);
	if (stack.len() < 2) return node;
	Node* parent = stack[^2];
	switch (parent.kind)
	{
		case IDENT_EXPR:
			return parent.as(IdentExpr).path_expr.is(node) ? parent : node;
		case TYPE_EXPR:
			TypeExpr* te = parent.as(TypeExpr);
			return te.type_kind == TYPE_IDENTIFIER && te.unresolved.path.is(node) ? parent : node;
		case ATTRIBUTE_DECL:
			return parent.as(AttributeDecl).path.is(node) ? parent : node;
		default:
			return node;
	}
}

<*
 Generic parameter list declared by a module or top-level declaration, or null.
*>
fn GenericDecl*? generics_of(Node* node)
{
	if (!node || !node.kind.has_decl_header()) return NOT_FOUND~;
	if (try decl = node.header().generics.get() && decl.kind == GENERIC_DECL) return decl.as(GenericDecl);
	return NOT_FOUND~;
}

<*
 Whether `node` is generic: declared with generic parameters, or in a generic module section.
*>
fn bool is_generic_decl(AnalyzerContext* context, Node* node) => @ok(generic_params(context, node));

<*
 The generic group the declaration or module section `node` starts, or joins by `<.name>`: the parameter
 list, with the declaration or section declaring it.
 @return? NOT_FOUND
*>
fn ScopedGenerics? group_of(AnalyzerContext* context, Node* node)
{
	if (!node || !node.kind.has_decl_header()) return NOT_FOUND~;
	if (try own = generics_of(node)) return { own, node };
	Node* written = (node.header().generics.get() ?? NOT_FOUND~)!;
	if (written.kind != GENERIC_EXTEND_DECL) return NOT_FOUND~;
	Node* root = generic_root(context, node, written.as(GenericExtendDecl))!;
	if (try own = generics_of(root)) return { own, root };
	Node* section = section_node_at(source_file::file_of(context, root)!, root.range.start)!;
	return { generics_of(section)!, section };
}

<*
 The declaration `extension`, the `<.name>` of the declaration or module section `owner`, names: the
 first of its module that `is_generic_root` accepts. A name starting two groups is ambiguous.
 @param [&in] owner
 @param [&in] extension
 @return? NOT_FOUND
*>
fn Node*? generic_root(AnalyzerContext* context, Node* owner, GenericExtendDecl* extension)
{
	SourceFile* sf = source_file::file_of(context, owner)!;
	String module_name = owner.kind == MODULE_DECL ? module_decl_name(owner) : module_of(context, owner);
	Module* mod = context.modules.get(module_name)!;
	Node* owner_section = owner.kind == MODULE_DECL ? owner : section_node_at(sf, owner.range.start) ?? null;
	foreach (node : mod.nodes)
	{
		if ((cursor::decl_name(node).text ?? "") == extension.name.text && is_generic_root(context, sf, owner_section, node)) return node;
	}
	return NOT_FOUND~;
}

<*
 Whether `<.name>` written in `sf`, in the module section `from_section`, can join the group `node`
 starts: one by parameters of its own, or by none written and its section's, and no method. A `@local`
 one counts only from its own section, and one whose `@feat` fails not at all.
*>
fn bool is_generic_root(AnalyzerContext* context, SourceFile* sf, Node* from_section, Node* node)
{
	if (!node || !node.kind.has_decl_header() || node.kind == MODULE_DECL || @ok(receiver_type_expr(node))) return false;
	SourceFile* node_sf = source_file::file_of(context, node) ?? null;
	if (!node_sf) return false;
	Node* section = section_node_at(node_sf, node.range.start) ?? null;
	bool has_own = @ok(generics_of(node));
	bool has_written = @ok(node.header().generics.get());
	if (!has_own && (has_written || !@ok(generics_of(section)))) return false;
	if (node.visibility == LOCAL && section != from_section) return false;
	return feat_enabled(context, sf, node);
}

<*
 Name a generic parameter is referenced by.
*>
fn String generic_param_name(Node* param) => param.as(VarDecl).name.get().text ?? "";

<*
 A generic parameter list, with the declaration or module section declaring it.
*>
struct ScopedGenerics
{
	GenericDecl* generics;
	Node* owner;
}

<*
 Who the generic parameters are declared by, as their types are interned: a module section by its module,
 a declaration by its qualified name.
*>
fn String ScopedGenerics.owner_name(&self, AnalyzerContext* context) => self.owner.kind == MODULE_DECL ? module_decl_name(self.owner) : qualified_name(context, self.owner);

<*
 Generic parameter lists in scope at `loc`: the enclosing declaration's, those of the type a method is
 declared on, and the module section's.
*>
fn FixedList{ScopedGenerics, 3} generics_in_scope(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	FixedList{ScopedGenerics, 3} out;
	if (!sf) return out;
	if (try decl = enclosing_top_level(sf, loc))
	{
		if (try own = group_of(context, decl)) out.push(own);
		if (try receiver = receiver_type_expr(decl) && try type = named_type_decl(context, sf, receiver) && try own = generic_params(context, type)) out.push(own);
	}
	sz section = section_at(sf, loc);
	if (section >= 0)
	{
		Node* md = sf.ast.statements[sf.ast.module_decls[section]];
		if (try own = group_of(context, md) && !(out.len() && out[^1].generics == own.generics)) out.push(own);
	}
	return out;
}

<*
 Generic parameters in scope at `loc`: those of the enclosing declaration,
 of the type a method is declared on, and of the module section.
*>
fn List{Node*} generic_params_at(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	List{Node*} params;
	params.tinit();
	foreach (scoped : generics_in_scope(context, sf, loc)) params.push_all(scoped.generics.params);
	return params;
}

<*
 Type a method is declared on, or null when `decl` is no method.
*>
fn Node*? receiver_type_expr(Node* decl) => decl ? decl.receiver_type().get() : NOT_FOUND~;

<*
 Return type of a function or macro, or null.
*>
fn Node*? return_type(Node* callable)
{
	if (!callable) return NOT_FOUND~;
	switch (callable.kind)
	{
		case FN_DECL: return callable.as(FnDecl).ret_type;
		case MACRO_DECL: return callable.as(MacroDecl).ret_type.get();
		default: return NOT_FOUND~;
	}
}

<*
 Type of `name` reached through a value of type `receiver`: the field's type,
 the method's return type, or `receiver.name` for a nested struct or union.
 Generic parameters are bound to the receiver's arguments. Null when unknown.
 @param [&in] context
*>
fn Type* member_type(AnalyzerContext* context, SourceFile* sf, Type* receiver, String name, Location loc = { -1, -1 }, bool in_initializer = false)
{
	Member? member = find_member(context, receiver, name, sf, loc, in_initializer: in_initializer);
	if (catch member) return null;
	if (member.builtin) return member.builtin;
	switch (member.node.kind)
	{
		case VAR_DECL:
			if (try declared = member.node.as(VarDecl).type.get()) return substitute(context, resolve_in_place(context, declared), binding_of(context, member.owner));
			// An enum value has its enum's type.
			if (try owner = decl_of(context, member.owner, sf, loc) && owner.kind == ENUM_DECL) return member.owner;
			return null;
		case STRUCT_DECL:
			return context.lookup.nested(member.owner.generic_base(), name);
		default:
			return method_return_type(context, member.node, member.owner);
	}
}

<*
 Return type of `method`, a member of `owner`, with the generic arguments of `owner` bound.
 @param [&in] method
 @param [&in] owner
*>
fn Type* method_return_type(AnalyzerContext* context, Node* method, Type* owner)
{
	return substitute(context, resolve_in_place(context, return_type(method) ?? null), member_binding_of(context, method, owner));
}

<*
 Type of the built-in `property` of a value of type `type`, or null when
 such values do not have it.
 @param [&in] type
*>
fn Type* value_property_type(AnalyzerContext* context, SourceFile* sf, Type* type, ValueProperty property)
{
	Lookup* lookup = &context.lookup;
	switch KIND: (type.kind)
	{
		case TYPE_SLICE:
		case TYPE_ARRAY:
		case TYPE_VECTOR:
			switch (property)
			{
				case LEN: return lookup.builtin(SZ);
				case PTR: return type.kind == TYPE_SLICE ? lookup.pointer_to(type.inner) : null;
				default: return null;
			}
		case TYPE_ANY:
			if (property == ValueProperty.PTR) return lookup.pointer_to(lookup.builtin(VOID));
			return property == ValueProperty.TYPE ? lookup.builtin(TYPEID) : null;
		case TYPE_FAULT:
			if (property == ValueProperty.TYPE) return lookup.builtin(TYPEID);
			return property == ValueProperty.DESCRIPTION ? lookup.string : null;
		case TYPE_TYPEID:
			// The properties of a `typeid` available at runtime.
			switch (property)
			{
				case KIND: return named_type(context, sf, { -1, -1 }, "TypeKind");
				case SIZE:
				case LEN: return lookup.builtin(SZ);
				case PARENT:
				case INNER: return lookup.builtin(TYPEID);
				case NAMES: return lookup.slice_of(lookup.string);
				default: return null;
			}
		case TYPE_NAMED:
			Node*? decl = decl_of(context, type, sf);
			if (catch decl) return null;
			switch (decl.kind)
			{
				case INTERFACE_DECL:
					nextcase KIND: TYPE_ANY;
				case ENUM_DECL:
					EnumDecl* ed = decl.as(EnumDecl);
					if (ed.is_constdef) return null;
					if (property == ValueProperty.DESCRIPTION) return lookup.string;
					if (property != ValueProperty.ORDINAL) return null;
					return resolve_in_place(context, ed.backing_type.get() ?? null) ?: lookup.builtin(INT);
				default:
					return null;
			}
		default:
			return null;
	}
}

<*
 The type `x[i]` indexes, for `x` of type `type`, aliases followed: that of `x` when it has an overload for indexing or
 is built on a built-in type with elements, else the same for the `inline` member of its struct. Null when nothing fits.
*>
fn Type* indexed_type(AnalyzerContext* context, SourceFile* sf, Type* type, Location loc, bool with_overloads = true) @local
{
	Type* current = canonical(context, value_type(type));
	for (int depth = 0; depth < MAX_ALIAS_DEPTH && current; depth++)
	{
		if (with_overloads && index_overload(context, sf, current, loc).method) return current;
		if (builtin_element(context, current)) return current;
		Node*? decl = decl_of(context, current, sf, loc);
		if (catch decl) return null;
		if (decl.kind != STRUCT_DECL) return null;
		current = canonical(context, inline_member_type(context, decl, current));
	}
	return null;
}

<*
 The target type of a pointer, or the element type of a slice, array or vector, also through aliases and typedefs.
*>
fn Type* builtin_element(AnalyzerContext* context, Type* type)
{
	Type* flat = flatten(context, value_type(type));
	if (!flat) return null;
	switch (flat.kind)
	{
		case TYPE_POINTER:
		case TYPE_SLICE:
		case TYPE_ARRAY:
		case TYPE_VECTOR:
			return flat.inner;
		default:
			return null;
	}
}

<*
 The first indexing overload `type` has: `[]`, `&[]` or `[]=`. All of them use the same index and element types.
*>
fn OperatorMatch index_overload(AnalyzerContext* context, SourceFile* sf, Type* type, Location loc) @local
{
	foreach (kind : (OverloadKind[*]){ OV_ELEMENT_AT, OV_ELEMENT_REF, OV_ELEMENT_SET })
	{
		OperatorMatch match = operator_method(context, sf, type, kind, loc: loc);
		if (match.method) return match;
	}
	return {};
}

<*
 Element type of `type`, from its own indexing overload or its built-in indexing. Ignores `inline` members.
*>
fn Type* own_element_type(AnalyzerContext* context, SourceFile* sf, Type* type, Location loc) @local
{
	OperatorMatch overload = index_overload(context, sf, type, loc);
	if (!overload.method) return builtin_element(context, type);
	if (overloads(overload.method, OV_ELEMENT_SET, false)) return overload_param_type(context, overload, 2);
	Type* result = method_return_type(context, overload.method, overload.owner);
	return overloads(overload.method, OV_ELEMENT_REF, false) ? builtin_element(context, result) : result;
}

<*
 Type of `x[a..b]` for an `x` of type `type`. A typedef of a slice keeps its type, a `void*` gives a `char[]`, and
 anything else a slice of its elements. Overloads are not used for slicing.
*>
fn Type* slice_type(AnalyzerContext* context, SourceFile* sf, Type* type, Location loc) @local
{
	Type* own = value_type(type);
	Type* flat = flatten(context, own);
	if (flat && flat.kind == TYPE_SLICE && aliased(context, own)) return type;
	Type* element = builtin_element(context, indexed_type(context, sf, flat, loc, with_overloads: false));
	if (!element) return null;
	return context.lookup.slice_of(element.kind == TYPE_VOID ? context.lookup.builtin(CHAR) : element);
}

<*
 Type of the parameter `idx` of `overload`, where 0 is `self`; null when there is no such parameter.
*>
fn Type* overload_param_type(AnalyzerContext* context, OperatorMatch overload, sz idx) @local
{
	if (!overload.method) return null;
	NodeArray params = callable_params(context, null, overload.method);
	if (idx >= params.len || !params[idx] || params[idx].kind != VAR_DECL) return null;
	return substitute(context, resolve_in_place(context, params[idx].as(VarDecl).type.get() ?? null), member_binding_of(context, overload.method, overload.owner));
}

<*
 How well an operator overload's operand parameter takes the other operand,
 worst first, as c3c ranks them: untyped, by conversion, or of its exact type.
*>
enum MatchLevel : char
{
	NO_MATCH,
	WILDCARD,
	CONVERSION,
	EXACT,
}

struct OperatorMatch
{
	Node* method;
	MatchLevel level;
	<* The operand's type, its aliases followed. *>
	Type* owner;
}

<*
 Method of the user-defined `type` overloading `kind`: with `@operator` or
 `@operator_s` when `type` is the left operand, `@operator_r` or `@operator_s`
 when it is the right one. The best match for the operand type `other` is
 taken, as c3c does; without `other` the first. Aliases of `type` are followed.
*>
fn OperatorMatch operator_method(AnalyzerContext* context, SourceFile* sf, Type* type, OverloadKind kind, bool reverse = false, Type* other = null, Location loc = { -1, -1 })
{
	// A typedef, even an inline one, is a type of its own without the overloads of what it wraps.
	Type* operand = canonical(context, value_type(type));
	return operand ? declared_operator_method(context, sf, operand, kind, reverse, other, loc) : {};
}

<*
 Overload of `kind` declared on `type` itself; see `operator_method`.
 @param [&in] context
 @param [&in] type
*>
fn OperatorMatch declared_operator_method(AnalyzerContext* context, SourceFile* sf, Type* type, OverloadKind kind, bool reverse, Type* other, Location loc) @local
{
	OperatorMatch found;
	if (type.kind != TYPE_NAMED) return found;
	foreach (op : rank_entries(context, sf, loc, method_candidates(context, type).array_view()))
	{
		if (found.level == EXACT) break;
		Node* method = op.node;
		if (!overloads(method, kind, reverse)) continue;
		if (!receiver_matches(context, method, type)) continue;
		NodeArray params = method.kind == FN_DECL ? method.as(FnDecl).params : method.as(MacroDecl).params;
		Node*? operand = params.len > 1 && params[1] && params[1].kind == VAR_DECL ? params[1].as(VarDecl).type.get() : NOT_FOUND~;
		MatchLevel level = EXACT;
		if (other)
		{
			level = CONVERSION;
			if (params.len > 1 && !@ok(operand)) level = WILDCARD;
			if (try operand && same_type(context, substitute(context, resolve_in_place(context, operand), member_binding_of(context, method, type)), other)) level = EXACT;
		}
		if (level > found.level) found = { method, level, type };
	}
	return found;
}

<*
 Whether `method` overloads `kind` for the operand side given by `reverse`.
*>
fn bool overloads(Node* method, OverloadKind kind, bool reverse) @local
{
	foreach (attr : cursor::attributes(method))
	{
		if (!attr || attr.kind != ATTRIBUTE_DECL) continue;
		AttributeDecl* ad = attr.as(AttributeDecl);
		switch (ad.attribute_kind)
		{
			case OPERATOR: if (reverse) continue;
			case OPERATOR_R: if (!reverse) continue;
			case OPERATOR_S: break;
			default: continue;
		}
		if (ad.exprs.len && ad.exprs[0] && ad.exprs[0].kind == OVERLOAD_EXPR && ad.exprs[0].as(OverloadExpr).overload_kind == kind) return true;
	}
	return false;
}

<*
 Type of `left op right` for an arithmetic, bitwise or shift operator: the return type of an overload of either
 operand, else pointer arithmetic, else the `common_type`, promoted. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&inout] may_fail
*>
fn Type* arithmetic_type(AnalyzerContext* context, SourceFile* sf, OperatorKind op, Node* left_expr, Node* right_expr, Location loc, bool* may_fail) @local
{
	Type* left = operand_type(context, sf, left_expr, loc, may_fail);
	Type* right = operand_type(context, sf, right_expr, loc, may_fail);
	OverloadCall call = binary_overload(context, sf, op.overload, left, right, loc);
	if (call.method) return method_return_type(context, call.method, call.receiver);

	// A bare `BAR` in `flags & BAR` belongs to the constdef on the other side.
	if (!right && is_constdef(context, left)) return left;
	if (!left && is_constdef(context, right)) return right;
	if (op == OP_SHL || op == OP_SHR) return promoted(context, left);
	if (left && left.kind == TYPE_POINTER)
	{
		return op == OP_SUB && right && right.kind == TYPE_POINTER ? context.lookup.builtin(SZ) : left;
	}
	if (right && right.kind == TYPE_POINTER && op == OP_ADD) return right;
	return promoted(context, common_type(context, sf, left, right, left_expr, right_expr));
}

<*
 Common type of the two sides of `a ? left : right`. If only one side is known, its type is used. With `is_else`, for
 `left ?? right`, only `right` can make the result optional. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&inout] may_fail
*>
fn Type* joined_type(AnalyzerContext* context, SourceFile* sf, Node* left, Node* right, Location loc, bool* may_fail, bool is_else = false) @local
{
	bool replaced;
	Type* left_type = operand_type(context, sf, left, loc, is_else ? &replaced : may_fail);
	Type* right_type = operand_type(context, sf, right, loc, may_fail);
	return common_type(context, sf, left_type, right_type, left, right) ?: left_type ?: right_type;
}

<*
 The type both `left` and `right` implicitly convert to, or null. For two numbers it is the wider one, and for a scalar and
 a vector it is the vector; a SIMD vector wins over a plain one. If `left_expr` or `right_expr` is a constant, it takes the
 type of the other side.
 @param [&in] context
*>
fn Type* common_type(AnalyzerContext* context, SourceFile* sf, Type* left, Type* right, Node* left_expr = null, Node* right_expr = null)
{
	if (same_type(context, left, right)) return left;
	if (takes_elements(context, left, right)) return left;
	if (takes_elements(context, right, left)) return right;
	List{Type*} right_types = conversions(context, right);
	foreach (from_left : conversions(context, left))
	{
		Type*? left_number = numeric(from_left);
		foreach (from_right : right_types)
		{
			if (same_type(context, from_left, from_right)) return from_left;
			Type*? right_number = numeric(from_right);
			if (try widest = wider(left_number, right_number)) return widest;
			if (from_left.simd) return from_left;
			if (from_right.kind == TYPE_VECTOR || (@ok(left_number) && is_constant(context, sf, left_expr))) return from_right;
			if (from_left.kind == TYPE_VECTOR || (@ok(right_number) && is_constant(context, sf, right_expr))) return from_left;
		}
	}
	return null;
}

<*
 Whether `other` converts to `type` element by element: an untyped list to a slice, array or vector, or an array or
 vector to a slice.
*>
fn bool takes_elements(AnalyzerContext* context, Type* type, Type* other) @local
{
	type = canonical(context, type);
	other = canonical(context, other);
	if (!type || !other) return false;
	if (other.kind == TYPE_UNTYPED_LIST) return type.kind == TYPE_SLICE || type.kind == TYPE_ARRAY || type.kind == TYPE_VECTOR;
	return type.kind == TYPE_SLICE && (other.kind == TYPE_ARRAY || other.kind == TYPE_VECTOR) && same_type(context, type.inner, other.inner);
}

fn bool is_constant(AnalyzerContext* context, SourceFile* sf, Node* expr) @local => @ok(ct_value(context, sf, expr));

<*
 `type`, followed by all types it implicitly converts to, most specific first.
*>
fn List{Type*} conversions(AnalyzerContext* context, Type* type) @local
{
	List{Type*} out;
	out.tinit();
	for (type = canonical(context, type); type && out.len() < MAX_ALIAS_DEPTH; type = canonical(context, widened(context, type)))
	{
		out.push(type);
	}
	return out;
}

<*
 The next more general type a value of `type` implicitly converts to, or null. `type` must not be an alias.
 @param [&in] context
 @param [&in] type
*>
fn Type* widened(AnalyzerContext* context, Type* type) @local
{
	Lookup* lookup = &context.lookup;
	switch (type.kind)
	{
		case TYPE_STRING:
			return parent_type(context, type);
		case TYPE_NAMED:
			switch (decl_of(context, type).kind ?? NodeKind.ERROR)
			{
				case INTERFACE_DECL: return lookup.builtin(ANY);
				// Only a pointer to a struct converts to its `inline` member.
				case STRUCT_DECL: return null;
				default: return parent_type(context, type);
			}
		case TYPE_SLICE:
			return lookup.pointer_to(type.inner);
		case TYPE_POINTER:
			Type* target = canonical(context, type.inner);
			if (target.kind == TYPE_VOID) return null;
			if (target.kind == TYPE_ARRAY || target.kind == TYPE_VECTOR) return lookup.slice_of(target.inner);
			return lookup.pointer_to(parent_type(context, target) ?: lookup.builtin(VOID));
		case TYPE_ANY:
		case TYPE_FUNCTION:
			return lookup.pointer_to(lookup.builtin(VOID));
		default:
			return null;
	}
}

<*
 An operator overload method and the type of the operand it is called on.
*>
struct OverloadCall
{
	Node* method;
	Type* receiver;
}

<*
 Overload of `kind` called by `left op right`: the operand's whose overload
 matches the other operand better, as c3c resolves them. c3c rejects a tie;
 the left one is taken then.
*>
fn OverloadCall binary_overload(AnalyzerContext* context, SourceFile* sf, OverloadKind kind, Type* left, Type* right, Location loc) @local
{
	OperatorMatch on_left = left ? operator_method(context, sf, left, kind, false, right, loc) : {};
	OperatorMatch on_right = on_left.level == EXACT || !right ? {} : operator_method(context, sf, right, kind, true, left, loc);
	if (on_left.method && on_left.level >= on_right.level) return { on_left.method, on_left.owner };
	return on_right.method ? { on_right.method, on_right.owner } : {};
}

<*
 Overload methods called by the operator token at `loc`: a binary or unary
 operator, the brackets of an index, or `lengthof`. A derived operator gives
 the overload it is derived from: `!=` uses `==`; `>`, `<=` and `>=` use `<`;
 a combined assignment such as `+=` uses `+` when it has no overload of its own.
*>
fn void operator_overloads_at(AnalyzerContext* context, SourceFile* sf, Location loc, List{OverloadCall}* out)
{
	if (!sf) return;
	sz token = sf.lexer.token_at(loc);
	if (token < 0) return;
	Location at = sf.lexer.tokens[token].start;
	Node*? at_node = node_at(sf, loc);
	if (catch at_node) return;
	List{Node*} stack = ancestors_of(sf, at_node);
	foreach_r (idx, node : stack)
	{
		if (!node || at.before(node.range.start)) continue;
		switch (node.kind)
		{
			case BINARY_EXPR:
				BinaryExpr* be = node.as(BinaryExpr);
				if (at.before(be.left.range.end) || !at.before(be.right.range.start)) continue;
				Type* left = type_of(context, sf, be.left, loc);
				Type* right = type_of(context, sf, be.right, loc);
				if (be.op.assign_overload != UNKNOWN && left)
				{
					OperatorMatch assign = operator_method(context, sf, left, be.op.assign_overload, false, right, loc);
					if (assign.method)
					{
						out.push({ assign.method, assign.owner });
						return;
					}
				}
				if (be.op.overload == UNKNOWN) return;
				OverloadCall call = binary_overload(context, sf, be.op.overload, left, right, loc);
				if (call.method) out.push(call);
				return;
			case UNARY_EXPR:
				UnaryExpr* ue = node.as(UnaryExpr);
				if (!at.before(ue.expr.range.start)) continue;
				OverloadKind kind;
				switch (ue.operator)
				{
					case UNARYOP_NEG: kind = OV_UNARY_MINUS;
					case UNARYOP_BITNEG: kind = OV_NEGATE;
					default: return;
				}
				OperatorMatch unary = operator_method(context, sf, type_of(context, sf, ue.expr, loc), kind, loc: loc);
				if (unary.method) out.push({ unary.method, unary.owner });
				return;
			case DESIGNATOR_EXPR:
				DesignatorExpr* designator = node.as(DesignatorExpr);
				Node*? path = designator.path.get();
				if (catch path) continue;
				if (designator.designator_kind != INDEX || at.before(path.range.end)) continue;
				Node* index = designator.data.range;
				if (index && !at.before(index.range.start) && at.before(index.range.end)) continue;
				Node* parent = idx > 0 ? stack[idx - 1] : null;
				OverloadKind kind = OV_ELEMENT_AT;
				if (parent && parent.kind == BINARY_EXPR && parent.as(BinaryExpr).op == OP_ASSIGN && parent.as(BinaryExpr).left == node) kind = OV_ELEMENT_SET;
				if (parent && parent.kind == UNARY_EXPR && parent.as(UnaryExpr).operator == UNARYOP_ADDR) kind = OV_ELEMENT_REF;
				// `x[i].y` and `x[i][j]` prefer the `&[]` overload.
				if (parent && (parent.kind == ACCESS_EXPR || parent.kind == DESIGNATOR_EXPR)) kind = OV_ELEMENT_REF;
				Type* indexed = indexed_type(context, sf, type_of(context, sf, path, loc), loc);
				OperatorMatch element = operator_method(context, sf, indexed, kind, loc: loc);
				if (!element.method) element = index_overload(context, sf, indexed, loc);
				if (element.method) out.push({ element.method, element.owner });
				return;
			case LENGTHOF_EXPR:
				Node* inner = node.as(LengthofExpr).inner_expr;
				if (!inner || !at.before(inner.range.start)) continue;
				OperatorMatch length = operator_method(context, sf, type_of(context, sf, inner, loc), OV_LEN, loc: loc);
				if (length.method) out.push({ length.method, length.owner });
				return;
			default:
				continue;
		}
	}
}

<*
 `type` when it is a built-in numeric type.
*>
fn Type*? numeric(Type* type) @local
{
	if (!type) return NOT_FOUND~;
	switch (type.kind)
	{
		case TYPE_I8: case TYPE_I16: case TYPE_I32: case TYPE_I64: case TYPE_I128:
		case TYPE_U8: case TYPE_U16: case TYPE_U32: case TYPE_U64: case TYPE_U128:
		case TYPE_F16: case TYPE_BF16: case TYPE_F32: case TYPE_F64:
		case TYPE_SZ: case TYPE_USZ: case TYPE_IPTR: case TYPE_UPTR:
			return type;
		default:
			return NOT_FOUND~;
	}
}

fn uint bits(Type* type) @local => BitSizes::from_ordinal(type.data.builtin.bitsize).bits;

fn bool is_signed(Type* type) @local => (type.kind >= TYPE_I8 && type.kind <= TYPE_I128) || type.kind == TYPE_SZ || type.kind == TYPE_IPTR;

<*
 The wider of two numeric types: floats over integers, more bits over fewer,
 and between signed and unsigned of equal size the unsigned one.
 @param [&in] left
*>
fn Type* wider(Type* left, Type* right) @local
{
	if (left.is_float() || right.is_float())
	{
		if (left.is_float() && right.is_float()) return bits(left) >= bits(right) ? left : right;
		return left.is_float() ? left : right;
	}
	if (is_signed(left) == is_signed(right)) return bits(left) >= bits(right) ? left : right;
	Type* signed_type = is_signed(left) ? left : right;
	Type* unsigned_type = is_signed(left) ? right : left;
	return bits(signed_type) > bits(unsigned_type) ? signed_type : unsigned_type;
}

<*
 `type` after arithmetic promotion: integers narrower than int become int,
 16-bit floats become float.
*>
fn Type* promoted(AnalyzerContext* context, Type* type) @local
{
	Type*? num = numeric(canonical(context, type));
	if (catch num) return type;
	if (bits(num) >= 32) return type;
	return context.lookup.builtin(num.is_float() ? FLOAT : INT);
}

<*
 Type of the binary expression `be`, by c3c's rules: comparisons and logical
 operators are bool, assignments and `?:` have the left type, `??` the left
 type, optional only when its right side is. See `operand_type` for `may_fail`.
 @param [&in] be
 @param [&inout] may_fail
*>
fn Type* binary_type(AnalyzerContext* context, SourceFile* sf, BinaryExpr* be, Location loc, bool* may_fail) @local
{
	Lookup* lookup = &context.lookup;
	switch (be.op)
	{
		case OP_GT:
		case OP_GE:
		case OP_LT:
		case OP_LE:
		case OP_NE:
		case OP_EQ:
		case OP_AND:
		case OP_OR:
		case OP_CT_AND:
		case OP_CT_OR:
			operand_type(context, sf, be.left, loc, may_fail);
			operand_type(context, sf, be.right, loc, may_fail);
			return lookup.builtin(BOOL);
		case OP_VEC_GT:
		case OP_VEC_GE:
		case OP_VEC_LT:
		case OP_VEC_LE:
		case OP_VEC_NE:
		case OP_VEC_EQ:
			operand_type(context, sf, be.right, loc, may_fail);
			Type* vec = flatten(context, operand_type(context, sf, be.left, loc, may_fail));
			if (vec && vec.kind == TYPE_VECTOR) return lookup.vector_of(lookup.builtin(BOOL), vec.len, vec.simd);
			return lookup.builtin(BOOL);
		case OP_ASSIGN:
			operand_type(context, sf, be.right, loc, may_fail);
			return value_type(type_of(context, sf, be.left, loc));
		case OP_ADD_ASSIGN:
		case OP_BIT_AND_ASSIGN:
		case OP_BIT_OR_ASSIGN:
		case OP_BIT_XOR_ASSIGN:
		case OP_DIV_ASSIGN:
		case OP_MOD_ASSIGN:
		case OP_MULT_ASSIGN:
		case OP_SHR_ASSIGN:
		case OP_SHL_ASSIGN:
		case OP_SUB_ASSIGN:
		case OP_CT_CONCAT_ASSIGN:
		case OP_CT_CONCAT:
			operand_type(context, sf, be.right, loc, may_fail);
			return operand_type(context, sf, be.left, loc, may_fail);
		case OP_ELSE:
		case OP_ELVIS:
			return joined_type(context, sf, be.left, be.right, loc, may_fail, be.op == OP_ELSE);
		case OP_MULT:
		case OP_SUB:
		case OP_ADD:
		case OP_DIV:
		case OP_MOD:
		case OP_SHR:
		case OP_SHL:
		case OP_BIT_OR:
		case OP_BIT_XOR:
		case OP_BIT_AND:
			return arithmetic_type(context, sf, be.op, be.left, be.right, loc, may_fail);
		case OP_ERROR:
			return null;
	}
}

<*
 Type of `&x[i]`: the return type of `@operator(&[])`, the type of `x` itself when it is a pointer, or a pointer to the
 element. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&in] element
 @param [&inout] may_fail
*>
fn Type* element_address_type(AnalyzerContext* context, SourceFile* sf, DesignatorExpr* element, Location loc, bool* may_fail) @local
{
	Type* collection = indexed_operand(context, sf, element, loc, may_fail);
	Type* indexed = indexed_type(context, sf, collection, loc);
	OperatorMatch address = operator_method(context, sf, indexed, OV_ELEMENT_REF, loc: loc);
	if (address.method) return method_return_type(context, address.method, address.owner);
	Type* flat = flatten(context, collection);
	if (flat && flat.kind == TYPE_POINTER) return collection;
	Type* target = value_type(own_element_type(context, sf, indexed, loc));
	return target ? context.lookup.pointer_to(target) : null;
}

<*
 Type of the unary expression `ue`: `*` dereferences, `&` takes a pointer,
 `!` is bool, `-` and `~` use an overload or numeric promotion. See `operand_type` for `may_fail`.
 @param [&inout] context
 @param [&in] ue
 @param [&inout] may_fail
*>
fn Type* unary_type(AnalyzerContext* context, SourceFile* sf, UnaryExpr* ue, Location loc, bool* may_fail) @local
{
	if (ue.operator == UNARYOP_ADDR && ue.expr.kind == DESIGNATOR_EXPR && ue.expr.as(DesignatorExpr).designator_kind == INDEX)
	{
		return element_address_type(context, sf, ue.expr.as(DesignatorExpr), loc, may_fail);
	}
	if (ue.operator == UNARYOP_ADDR)
	{
		// `&function` has the type of the function, not a pointer to it.
		CallTarget named = callee_target(context, sf, ue.expr);
		if (named.decl && named.decl.kind == FN_DECL) return substitute(context, type_of_symbol(context, sf, named.decl, loc), named.binding);
	}
	Type* operand = operand_type(context, sf, ue.expr, loc, may_fail);
	if (!operand) return null;
	// The only constant with an address is `$$FUNCTION`.
	if (ue.operator == UNARYOP_ADDR && ue.expr.kind == COMPILER_CONST_EXPR) return operand;
	switch (ue.operator)
	{
		case UNARYOP_DEREF:
			Type* pointer = canonical(context, operand);
			return pointer.kind == TYPE_POINTER ? pointer.inner : null;
		case UNARYOP_ADDR:
		case UNARYOP_TADDR:
			return context.lookup.pointer_to(operand);
		case UNARYOP_NOT:
			return context.lookup.builtin(BOOL);
		case UNARYOP_NEG:
		case UNARYOP_BITNEG:
			OverloadKind kind = ue.operator == UNARYOP_NEG ? OV_UNARY_MINUS : OV_NEGATE;
			OperatorMatch op = operator_method(context, sf, operand, kind, loc: loc);
			if (op.method) return method_return_type(context, op.method, op.owner);
			return promoted(context, operand);
		case UNARYOP_PLUS:
			return promoted(context, operand);
		case UNARYOP_INC:
		case UNARYOP_DEC:
			return operand;
		case UNARYOP_RETHROW:
		case UNARYOP_FORCE_UNWRAP:
		case UNARYOP_ERROR:
			return null;
	}
}

<*
 Generic arguments `receiver` gives the type declaring `member`.
*>
fn GenericBinding member_binding(AnalyzerContext* context, SourceFile* sf, Type* receiver, Node* member)
{
	foreach (source : member_sources(context, sf, { -1, -1 }, receiver))
	{
		if (receiver_matches(context, member, source.type, true)) return member_binding_of(context, member, source.type);
		foreach (decl : source.decls)
		{
			if (decl.file_id == member.file_id && decl.range.contains_range(member.range)) return binding_of(context, source.type);
		}
	}
	return {};
}

<*
 Generic arguments of the receiver for `member`, named by the member of an
 access at `loc`, as `push` in `list.push`; none elsewhere.
*>
fn GenericBinding member_binding_at(AnalyzerContext* context, SourceFile* sf, Location loc, Node* member)
{
	Node*? node = node_at(sf, loc);
	if (catch node) return {};
	List{Node*} stack = ancestors_of(sf, node);
	if (stack.len() < 2) return {};
	if (stack[^2].kind == GENERIC_IDENT_EXPR && stack[^2].as(GenericIdentExpr).left == node)
	{
		return explicit_binding(context, sf, member, stack[^2].as(GenericIdentExpr));
	}
	if (stack[^2].kind != ACCESS_EXPR) return {};
	AccessExpr* access = stack[^2].as(AccessExpr);
	if (!access.member.is(node) || access.left.kind == TYPE_EXPR) return {};
	Type* receiver = type_of(context, sf, access.left, loc);
	return receiver ? member_binding(context, sf, receiver, member) : {};
}

<*
 Generic parameters of the top-level `decl`: its own or those its `<.name>` joins, else its module section's.
*>
fn ScopedGenerics? generic_params(AnalyzerContext* context, Node* decl) @private
{
	if (@ok(decl.header().generics.get())) return group_of(context, decl);
	SourceFile* sf = source_file::file_of(context, decl)!;
	sz section = section_at(sf, decl.range.start);
	if (section < 0) return NOT_FOUND~;
	return group_of(context, sf.ast.statements[sf.ast.module_decls[section]]);
}

<*
 Name the methods of `type` are indexed under, the name it is built on: `List` for `List{int}[]*`.
*>
fn String method_key(Type* type) => type ? type.root().generic_base().name : "";

<*
 Top-level statement containing `loc`. A declaration's range covers its doc
 contract.
*>
fn Node*? enclosing_top_level(SourceFile* sf, Location loc)
{
	Node*[] stmts = sf.ast.statements.array_view();
	for (sz idx = sort::binarysearch(stmts, null, &starts_at_or_before, &loc) - 1; idx >= 0; idx--)
	{
		if (stmts[idx]) return stmts[idx].range.contains(loc) ? stmts[idx] : NOT_FOUND~;
	}
	return NOT_FOUND~;
}

<*
 Never equal, so a binary search over statements ends after the last one starting at or before `loc`.
*>
fn int starts_at_or_before(Node* stmt, Node* unused, Location* loc) @local => !stmt || !loc.before(stmt.range.start) ? -1 : 1;

<*
 Resolves unqualified type names in one file without walking the AST.
 Call `enter` for each top-level statement, in order: visibility only
 changes at module sections, so lookups are cached per section.
*>
struct TypeNameScope
{
	AnalyzerContext* context;
	SourceFile* sf;
	HashMap{String, NullableNode} decl_by_name;
	NullableGenerics section_generics;
	NullableGenerics decl_generics;
	NullableGenerics receiver_generics;
}

fn void TypeNameScope.init(&self, AnalyzerContext* context, SourceFile* sf)
{
	*self = { .context = context, .sf = sf };
	self.decl_by_name.tinit();
}

fn void TypeNameScope.enter(&self, Node* stmt)
{
	if (stmt.kind == MODULE_DECL)
	{
		self.decl_by_name.clear();
		self.section_generics = ast::@nullable(group_of(self.context, stmt).generics);
	}
	self.decl_generics = ast::@nullable(group_of(self.context, stmt).generics);
	self.receiver_generics = ast::@nullable(group_of(self.context, self.receiver_decl(stmt) ?? null).generics);
}

<*
 Type declaration a method `stmt` is declared on, whose generic parameters
 the method can use, or null.
*>
fn Node*? TypeNameScope.receiver_decl(&self, Node* stmt)
{
	Node* receiver = receiver_type_expr(stmt)!;
	if (receiver.kind != TYPE_EXPR) return NOT_FOUND~;
	TypeExpr* te = receiver.as(TypeExpr);
	if (te.type_kind != TYPE_IDENTIFIER) return NOT_FOUND~;
	return named_type_decl(self.context, self.sf, receiver);
}

fn Node*? find_generic_param(GenericDecl* gd, String name)
{
	foreach (param : gd.params)
	{
		if (generic_param_name(param) == name) return param;
	}
	return NOT_FOUND~;
}

<*
 Declaration `name` refers to at its position: a generic parameter in
 scope, else the visible type declaration, else null.
 @param [&in] name
*>
fn Node*? TypeNameScope.resolve(&self, Ident* name)
{
	if (try param = find_generic_param(self.decl_generics.get(), name.text) ?? find_generic_param(self.receiver_generics.get(), name.text) ?? find_generic_param(self.section_generics.get(), name.text)) return param;
	if (try cached = self.decl_by_name.get(name.text)) return cached.get();
	Node*? decl = find_type_node_in_context(self.context, self.sf, name.text, name.range.start);
	self.decl_by_name.set(name.text, ast::@nullable(decl));
	return decl;
}

<*
 Name of the type the method, field or nested type `decl` is declared for.
 @return? NOT_FOUND
*>
fn String? member_owner(AnalyzerContext* context, Node* decl)
{
	if (try receiver = receiver_type_expr(decl)) return cursor::spelling(receiver, tmem);
	Node* top = enclosing_top_level(source_file::file_of(context, decl)!, decl.range.start)!;
	if (top == decl || (top.kind != STRUCT_DECL && top.kind != ENUM_DECL && top.kind != INTERFACE_DECL)) return NOT_FOUND~;
	return cursor::decl_name(top).text;
}

<*
 Every declaration the symbol at `loc` stands for: a member of each type its receiver can be, otherwise one.
 @param [&inout] context
*>
fn List{Node*}? declarations_at(AnalyzerContext* context, SourceFile* sf, Location loc)
{
	List{Node*} found;
	found.tinit();
	Node* first = resolve_symbol_at(context, sf, loc, &found)!;
	if (found.len() > 1 && @ok(member_owner(context, first))) return found;
	found.clear();
	found.push(first);
	return found;
}

<*
 Declaration the symbol at `loc` refers to; see `resolve_member` and `resolve_name` for `overloads`.
 @param [&inout] context
*>
fn Node*? resolve_symbol_at(AnalyzerContext* context, SourceFile* sf, Location loc, List{Node*}* overloads = null)
{
	if (!sf) return NOT_FOUND~;
	Node* target_node = node_at(sf, loc)!;
	if (target_node.kind == ERROR) return NOT_FOUND~;

	switch (target_node.kind)
	{
		case INTERFACE_DECL:
		case MODULE_DECL:
		case FAULT_DECL:
		case FAULTDEF_DECL:
		case ATTRDEF_DECL:
			return target_node;
		case GENERIC_EXTEND_DECL:
			List{Node*} stack = ancestors_of(sf, target_node);
			if (stack.len() < 2) return NOT_FOUND~;
			return generic_root(context, stack[^2], target_node.as(GenericExtendDecl));
		case ATTRIBUTE_DECL:
			if (try name = target_node.as(AttributeDecl).name.get())
			{
				String path = target_node.as(AttributeDecl).path.get().as(PathExpr).path.text.strip_suffix("::") ?? "";
				Node*? found = path.len
					? find_path_symbol(context, sf, loc, path, name.text, overloads).decl
					: find_symbol_in_context(context, sf, name.text, loc, overloads);
				if (try found && found.kind == ATTRDEF_DECL) return found;
			}
			return target_node;
		default:
			if (cursor::decl_name(target_node).range.contains(loc) ?? false) return target_node;
	}

	// Features are global and apart from other names.
	if (target_node.kind == IDENT_EXPR && in_feature_list(sf, target_node)) return featdef_of(context, target_node.as(IdentExpr).ident.text);

	if (try label = label_of(target_node) && label.range.touches(loc)) return target_node;
	if (try label = jump_label(target_node) && label.range.touches(loc))
	{
		foreach (labeled : enclosing_labeled(sf, target_node.range.start))
		{
			if ((label_of(labeled).text ?? "") == label.text) return labeled;
		}
		return NOT_FOUND~;
	}

	if (target_node.kind == CONTRACT_PARAM)
	{
		Ident* ident = target_node.as(ContractParam).ident.get()!;
		return find_local(locals_in_scope(context, sf, enclosing_top_level(sf, loc)!, loc), ident.text)!.node;
	}

	if (target_node.kind == NAMED_ARG_EXPR)
	{
		Ident* name = target_node.as(NamedArgExpr).name;
		List{Node*} stack = ancestors_of(sf, target_node);
		if (!name || stack.len() < 2 || stack[^2].kind != CALL_EXPR) return NOT_FOUND~;
		Node* callee = call_target(context, sf, stack[^2].as(CallExpr)).decl;
		if (!callee) return NOT_FOUND~;
		foreach (param : callable_params(context, sf, callee))
		{
			if (param && param.kind == VAR_DECL && param.as(VarDecl).name.is(name.text)) return param;
		}
		return NOT_FOUND~;
	}

	if (target_node.kind == PATH_EXPR)
	{
		PathExpr* path_expr = target_node.as(PathExpr);
		String mod_name = path_expr.path.text.strip_suffix("::");
		List{Node*} stack = ancestors_of(sf, target_node);
		Node* owner = stack.len() > 1 ? stack[^2] : null;
		if (owner && owner.kind == TYPE_EXPR) return path_decl(context, sf, loc, mod_name, cursor::raw_type_identifier(owner) ?? "") ?? target_node;
		if (owner && owner.kind == ATTRIBUTE_DECL) return path_decl(context, sf, loc, mod_name, owner.as(AttributeDecl).name.get().text ?? "") ?? target_node;
		if (owner && owner.kind == IDENT_EXPR) return path_decl(context, sf, loc, mod_name, owner.as(IdentExpr).ident.text) ?? target_node;
		// An import, a module alias or a module section names its module in full.
		Module*? mod = context.modules.get(mod_name);
		if (catch mod) return target_node;
		return first_section(mod) ?? target_node;
	}

	bool is_designator;
	Node*? designated = resolve_designator_field(context, sf, target_node, &is_designator, overloads);
	if (is_designator) return designated;

	List{Node*} stack = ancestors_of(sf, target_node);
	AccessExpr* access = stack.len() >= 2 && stack[^2].kind == ACCESS_EXPR && stack[^2].as(AccessExpr).member.is(target_node) ? stack[^2].as(AccessExpr) : null;
	if (access) return resolve_member(context, sf, target_node, type_of(context, sf, access.left, loc), loc, overloads);
	return resolve_name(context, sf, target_node, loc, overloads);
}

<*
 Module path written before the name `node`, an identifier or a type.
 @param [&in] node
*>
fn Node*? written_path(Node* node) @local
{
	if (node.kind == IDENT_EXPR) return node.as(IdentExpr).path_expr.get();
	return cursor::named_type(node).unresolved.path.get();
}

<*
 @param [&in] node
*>
fn Range name_range(Node* node) @local
{
	if (node.kind == IDENT_EXPR) return node.as(IdentExpr).ident.range;
	return cursor::named_type(node).unresolved.name.get().range ?? node.range;
}

<*
 Declaration the name `target_node` at `loc` refers to as a member of a value of type `receiver`. `overloads` receives
 every fitting declaration when more than one fits: the methods of a vector of a generic element, or the members of
 each type an alias may choose.
 @param [&in] context
 @param [&in] target_node
*>
fn Node*? resolve_member(AnalyzerContext* context, SourceFile* sf, Node* target_node, Type* receiver, Location loc, List{Node*}* overloads = null) @local
{
	String name = target_node.kind == IDENT_EXPR ? target_node.as(IdentExpr).ident.text : cursor::spelling(target_node, tmem);
	if (!receiver || !name.len) return NOT_FOUND~;
	return member_of_possible_types(context, sf, receiver, name, loc, overloads);
}

<*
 The declaration a name refers to, for any name but a member after a `.`. When the name is ambiguous, `overloads` receives
 all candidates.
 @param [&in] context
 @param [&in] target_node
*>
fn Node*? resolve_name(AnalyzerContext* context, SourceFile* sf, Node* target_node, Location loc, List{Node*}* overloads = null)
{
	String symbol_name = "";
	if (target_node.kind == TYPE_EXPR)
	{
		symbol_name = cursor::raw_type_identifier(target_node) ?? "";
	}
	if (symbol_name.len == 0 && target_node.kind == IDENT_EXPR)
	{
		IdentExpr* ie = target_node.as(IdentExpr);
		symbol_name = ie.ident.text;
	}
	if (symbol_name.len == 0)
	{
		symbol_name = cursor::spelling(target_node, tmem);
	}
	if (symbol_name.len == 0) return NOT_FOUND~;

	if (target_node.kind == TYPE_EXPR && constants::is_primitive(symbol_name)) return target_node;

	Node*? path = written_path(target_node);
	if (try path)
	{
		String mod_path = path.as(PathExpr).path.text.strip_suffix("::");
		if (path.range.contains(loc) && !name_range(target_node).contains(loc)) return path_decl(context, sf, loc, mod_path, symbol_name);
		return find_path_symbol(context, sf, loc, mod_path, symbol_name, overloads).decl;
	}

	List{Node*} chain;
	if (target_node.kind == IDENT_EXPR)
	{
		chain = ancestors_of(sf, target_node);
		// `Enum::lookup_field(name, value)` names an associated value of `Enum`, whatever else is named so.
		if (chain.len() >= 2 && chain[^2].kind == CALL_EXPR)
		{
			CallExpr* call = chain[^2].as(CallExpr);
			if (call.args.len && call.args[0] == target_node && call.callee.kind == ACCESS_EXPR)
			{
				AccessExpr* acc = call.callee.as(AccessExpr);
				if (acc.access_kind == STATIC && acc.member.spelling() == TypeProperty.LOOKUP_FIELD.name)
				{
					return enum_member(context, sf, resolve(context, sf, acc.left), symbol_name, loc, true);
				}
			}
		}
	}

	Node*? enclosing_decl = enclosing_top_level(sf, loc);
	foreach (param : generic_params_at(context, sf, loc))
	{
		if (generic_param_name(param) == symbol_name) return param;
	}

	if (try enclosing_decl && enclosing_decl.kind == MACRO_DECL)
	{
		if (try body = enclosing_decl.as(MacroDecl).body_params.get() && (cursor::decl_name(body).text ?? "") == symbol_name) return body;
	}

	if (!symbol_name.starts_with("@"))
	{
		if (try enclosing_decl)
		{
			if (try binding = find_local(locals_in_scope(context, sf, enclosing_decl, loc), symbol_name)) return binding.node;
		}
	}

	// A bare enum value names a value of the enum it is used as, before any constant of the same name.
	if (target_node.kind == IDENT_EXPR)
	{
		if (try value = enum_value_by_target(context, sf, chain.array_view(), symbol_name, loc)) return value;
	}

	return find_symbol_in_context(context, sf, symbol_name, loc, overloads);
}

fn String file_stem_from_path(String path)
{
	sz s1 = path.rindex_of_char('/') ?? 0;
	sz s2 = path.rindex_of_char('\\') ?? 0;
	sz last_slash = s1 > s2 ? s1 : s2;
	bool has_slash = (last_slash > 0) || (path.len > 0 && (path[0] == '/' || path[0] == '\\'));
	String filename = has_slash ? path[last_slash + 1..] : path;
	if (try dot = filename.rindex_of_char('.'))
	{
		return filename[:dot];
	}
	return filename;
}