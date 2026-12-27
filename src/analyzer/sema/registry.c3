module analyzer::sema::registry;
import analyzer, std::collections, std::io;

fn void Registry.init(&self, Allocator alloc)
{
	self.functions.init(alloc);
	self.types.init(alloc);
	self.macros.init(alloc);
	self.attrmacros.init(alloc);
	self.methods_by_type.init(alloc);
	self.vector_methods.init(alloc);
	self.type_aliases.init(alloc);
	self.features.init(alloc);
	self.unqualified.init(alloc);
}

fn void Registry.free(&self)
{
	self.functions.free();
	self.types.free();
	self.macros.free();
	self.attrmacros.free();
	self.methods_by_type.free();
	self.vector_methods.free();
	self.type_aliases.free();
	self.features.free();
	self.unqualified.free();
}

fn void register(AnalyzerContext* context, SourceFile* sf) => @pool()
{
	Module* current_mod;

	foreach (Node* statement : sf.ast.statements)
	{
		if (!statement || statement.kind == CONTRACT_DECL) continue;

		switch (statement.kind)
		{
			case MODULE_DECL:
				ModuleDecl* mod_decl = statement.as(ModuleDecl);
				if (try path_node = mod_decl.path.get())
				{
					PathExpr* path = path_node.as(PathExpr);
					if (path.path.text.len > 0)
					{
						current_mod = mod::create(context, path.path.text);
					}
				}
			default:
				break;
		}

		if (current_mod == null)
		{
			String mod_name = query::file_stem_from_path(sf.path);
			if (mod_name.len == 0) mod_name = "default";
			current_mod = mod::create(context, mod_name);
		}
		FileState* state = context::file_state(context, sf);
		if (!state.modules.contains(current_mod)) state.modules.push(current_mod);

		register_and_dispatch(context, sf, current_mod, statement);
	}
}

fn void register_and_dispatch(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node)
{
	for (Node* each = node; each; each = each.kind == VAR_DECL ? each.as(VarDecl).next : null)
	{
		mod::add_node(mod, each);
		register_unqualified(context, sf, mod, each);
	}

	switch (node.kind)
	{
		case STRUCT_DECL:
		case ENUM_DECL:
		case TYPEDEF_DECL:
		case ALIAS_DECL:
		case INTERFACE_DECL:
			register_type(context, sf, mod, node);
		case FN_DECL:
			register_function(context, sf, mod, node);
		case MACRO_DECL:
			register_macro(context, sf, mod, node);
		case ATTRDEF_DECL:
			register_attrdef(context, sf, mod, node);
		case FEATDEF_DECL:
			// Features are global, not members of a module.
			if (try name = cursor::decl_name(node)) index(context, &context.registry.features, sf, mod, node, name.text);
		default:
			break;
	}
}

<*
 Indexes `node` by its bare name if other modules can name it so.
 @param [&in] node
*>
fn void register_unqualified(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node) @local
{
	if (node.kind == FAULTDEF_DECL)
	{
		foreach (fault_node : node.as(FaultdefDecl).faults)
		{
			if (fault_node && fault_node.kind == FAULT_DECL) register_unqualified(context, sf, mod, fault_node);
		}
		return;
	}
	if (node.kind != ATTRDEF_DECL && !query::is_type_decl(node) && !cursor::has_attribute(node, BUILTIN, null)) return;
	if (@ok(query::receiver_type_expr(node))) return;
	if (try name = cursor::decl_name(node)) index(context, &context.registry.unqualified, sf, mod, node, name.text);
}

<*
 Adds `node` of `mod` to the front of its `mod::name` list in `map`, if it has a name.
 @param [&in] node
*>
fn void register_named(AnalyzerContext* context, DeclMap* map, SourceFile* sf, Module* mod, Node* node) @local
{
	Ident*? name = cursor::decl_name(node);
	if (catch name) return;
	index(context, map, sf, mod, node, string::tformat("%s::%s", mod.name, name.text));
}

<*
 Adds `node` of `mod` to the front of the `key` list in `map`.
 @param [&inout] context
*>
fn void index(AnalyzerContext* context, DeclMap* map, SourceFile* sf, Module* mod, Node* node, String key) @local
{
	String owned_key = key.copy(context.allocator);
	DeclInfo* info = alloc::new(context.allocator, DeclInfo);
	*info = { .next = map.get(owned_key) ?? null, .mod = mod.name, .node = node };
	map.set(owned_key, info);
	context::file_state(context, sf).registrations.push({ map, owned_key });
}

fn void register_type(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node)
{
	switch (node.kind)
	{
		case STRUCT_DECL:
		case ENUM_DECL:
		case TYPEDEF_DECL:
		case ALIAS_DECL:
		case INTERFACE_DECL:
			break;
		default:
			return;
	}

	register_named(context, &context.registry.types, sf, mod, node);
	if (node.kind == ALIAS_DECL) register_type_alias(context, sf, mod, node);
}

<*
 Indexes the type alias `node` under the name of each type it may stand for.
*>
fn void register_type_alias(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node) @local
{
	AliasDecl* alias_decl = node.as(AliasDecl);
	if (alias_decl.alias_kind != TYPE_ALIAS) return;
	List{Node*} targets;
	targets.tinit();
	cursor::add_alias_targets(alias_decl.target.get() ?? null, &targets);
	foreach (target : targets)
	{
		// A function type has no methods.
		if (target.kind == TYPE_EXPR && target.as(TypeExpr).type_kind == TYPE_FUNCTION) continue;
		index(context, &context.registry.type_aliases, sf, mod, node, cursor::raw_type_identifier(target) ?? "");
	}
}

fn void register_function(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node)
{
	register_named(context, &context.registry.functions, sf, mod, node);
	if (try receiver = node.as(FnDecl).associated_type.get()) register_method(context, sf, mod, node, receiver);
}

fn void register_macro(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node)
{
	register_named(context, &context.registry.macros, sf, mod, node);
	if (try receiver = node.as(MacroDecl).associated_type.get()) register_method(context, sf, mod, node, receiver);
}

<*
 Indexes the method `node` under the name of its receiver type, and a
 method of vectors also by its own name among the vector methods.
*>
fn void register_method(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node, Node* receiver) @local
{
	String type_name = cursor::raw_type_identifier(receiver) ?? "";
	if (!type_name.len) return;
	index(context, &context.registry.methods_by_type, sf, mod, node, type_name);
	if (receiver.kind != TYPE_EXPR || receiver.as(TypeExpr).type_kind != TYPE_VECTOR) return;
	if (try name = cursor::decl_name(node)) index(context, &context.registry.vector_methods, sf, mod, node, name.text.strip_prefix("@"));
}

fn void register_attrdef(AnalyzerContext* context, SourceFile* sf, Module* mod, Node* node)
{
	register_named(context, &context.registry.attrmacros, sf, mod, node);
}
