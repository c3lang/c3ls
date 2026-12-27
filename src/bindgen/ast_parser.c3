module lsp::bindgen;
import std, analyzer;

<*
 The parts of a node in clang's JSON AST that bindings need.
*>
struct ClangNode
{
	String id;
	String kind;
	String name;
	ClangType type;
	ClangType fixedUnderlyingType;
	bool isInvalid;
	bool isImplicit;
	bool isBitfield;
	bool completeDefinition;
	String tagUsed;
	String storageClass;
	<* The linker's name for a function or variable. *>
	String mangledName;
	<* Set for a thread-local variable. *>
	String tls;
	String castKind;
	String opcode;
	<* A number for characters, otherwise a string. *>
	Object* value;
	ClangNode* decl;
	ClangNode* ownedTagDecl;
	ClangNode* referencedDecl;
	<* The union member an initializer list sets. *>
	ClangNode* field;
	<* The value of the omitted elements of an array, then the others. *>
	ClangNode[] array_filler;
	ClangNode[] inner;
}

struct ClangType
{
	String qualType;
	String desugaredQualType;
}

fn String? ClangNode.text(&self) => self.value && self.value.is_string() ? self.value.s : NOT_FOUND~;

<*
 The first node of `kind` from `node` down.
 @param [&in] node
 @param through_typedefs : "Whether to search the types other typedefs name."
*>
fn ClangNode*? find_node(ClangNode* node, String kind, bool through_typedefs = true)
{
	if (node.kind == kind) return node;
	if (!through_typedefs && node.kind == "TypedefType") return NOT_FOUND~;
	foreach (child : (ClangNode*[]) { node.decl, node.ownedTagDecl })
	{
		if (!child) continue;
		if (try found = find_node(child, kind, through_typedefs)) return found;
	}
	foreach (&child : node.inner)
	{
		if (try found = find_node(child, kind, through_typedefs)) return found;
	}
	return NOT_FOUND~;
}

<*
 First child in a node's "inner" array.
*>
fn ClangNode*? ClangNode.first_inner(&self)
{
	if (!self.inner.len) return NOT_FOUND~;
	return &self.inner[0];
}

<*
 Whether a record or enum declaration has its body.
*>
fn bool ClangNode.is_complete(&self)
{
	if (self.completeDefinition) return true;
	foreach (&child : self.inner) if (child.kind == "EnumConstantDecl") return true;
	return false;
}

<*
 The declaration with the body of the record or enum `node` declares, by its ID or its tag; `node` when there is none.
 @require node != null
*>
fn ClangNode* CTranslationUnit.resolve_complete_decl(&self, ClangNode* node, HashMap{String, ClangNode*}* decls_by_id, HashMap{Type*, ClangNode*}* decls_by_type)
{
	if (node.is_complete()) return node;
	if (try same = decls_by_id.get(node.id) && same.is_complete()) return same;
	return decls_by_type.get(self.tag_type(node.name)) ?? node;
}

<*
 Returns true if a C tag name is anonymous or compiler-generated.
*>
fn bool is_anonymous_tag_name(String name) @private
{
	return name.len == 0 || name.contains("(unnamed") || name.contains("(anonymous");
}

<*
 Indexes a record or enum declaration by its ID and, unless its body is already indexed, by its tag, or by
 `type_name`, the typedef it is declared with.
 @param [&inout] node
*>
fn void CTranslationUnit.index_tag_decl(
	&self,
	ClangNode* node,
	HashMap{Type*, ClangNode*}* decls_by_type,
	HashMap{String, ClangNode*}* decls_by_id,
	String type_name = ""
)
{
	ClangNode* full = self.resolve_complete_decl(node, decls_by_id, decls_by_type);
	if (node.name.len)
	{
		decls_by_type.set(self.tag_type(node.name), full);
	}
	else if (type_name.len)
	{
		decls_by_type.set(self.types.named(type_name, type_name), full);
	}
	if (full.id.len) decls_by_id.set(full.id, full);
}

<*
 Whether the record or enum that the typedef `node` names has no tag and no earlier typedef.
 @param [&in] node
*>
fn bool declares_unnamed_type(ClangNode* node) @local
{
	foreach (kind : (String[]) { "RecordDecl", "EnumDecl" })
	{
		if (try declaration = find_node(node, kind, through_typedefs: false)) return is_anonymous_tag_name(declaration.name);
	}
	return false;
}

<*
 Collects the tags `node` and the declarations in it declare.
 @param [&in] node
*>
fn void CTranslationUnit.collect_tags(&self, ClangNode* node)
{
	if (node.kind != "RecordDecl" && node.kind != "EnumDecl") return;
	if (node.name.len) self.tags.add(node.name);
	foreach (&child : node.inner) self.collect_tags(child);
}

<*
 Looks up the record or enum that `declared` is, or is a typedef of.
 @param [&in] declared
 @param [&in] decls_by_type
*>
fn ClangNode*? CTranslationUnit.find_tag_decl(&self, Type* declared, HashMap{Type*, ClangNode*}* decls_by_type)
{
	return decls_by_type.get(declared) ?? decls_by_type.get(self.type_behind(declared));
}

<*
 Integer value of the first ConstantExpr, else IntegerLiteral, below `node`.
 @param [&in] node
*>
fn int128? constant_value(ClangNode* node) @local
{
	ClangNode* expr = find_node(node, "ConstantExpr") ?? find_node(node, "IntegerLiteral")!;
	return expr.text()!.to_int128();
}

<*
 State shared by the declaration parsers of one translation unit.
*>
struct ParseContext
{
	Allocator allocator;
	CTranslationUnit* tu;
	BindgenOptions options;
	<* Functions and variables, which can have the name of a tag. *>
	HashSet{String} seen_symbols;
	HashSet{String} c_symbols;
	<* C3 names of the functions, then of the variables. *>
	HashSet{String} symbol_names;
	<* C3 names of the records and enums declared so far, by the ID of their declaration. *>
	HashMap{String, String} declared_tags;
	HashMap{String, ClangNode*} anon_records;
	HashMap{String, ClangNode*} anon_enums;
	<* Declarations of the unnamed types used last, by clang's spelling. *>
	HashMap{String, ClangNode*} unnamed_decls;
	<* Declarations by the type of `declared_type`. *>
	HashMap{Type*, ClangNode*} record_decls;
	HashMap{Type*, ClangNode*} enum_decls;
}

fn void ParseContext.init(&self, Allocator allocator, CTranslationUnit* tu, BindgenOptions options)
{
	*self = { .allocator = allocator, .tu = tu, .options = options };
	@init_containers(self, allocator);
}

fn void ParseContext.free(&self) => @free_containers(self);

<*
 Links the unnamed records and enums in the type of `node` to their declarations, which come right before it.
 @param [&in] node
 @param [&inout] pending : "The unnamed declarations since the last node that used them."
*>
fn void ParseContext.link_unnamed_types(&self, ClangNode* node, List{ClangNode*}* pending)
{
	if (node.kind == "RecordDecl" || node.kind == "EnumDecl")
	{
		if (!node.name.len) pending.push(node);
		return;
	}
	if (!pending.len()) return;
	List{Type*} types;
	types.tinit();
	collect_unnamed_types(self.tu.type_info(node).type, &types);
	sz skipped = pending.len() - types.len();
	if (skipped >= 0)
	{
		foreach (i, type : types)
		{
			ClangNode* declaration = pending.get(skipped + i);
			if (type.name.starts_with("enum ") == (declaration.kind == "EnumDecl")) self.unnamed_decls.set(type.name, declaration);
		}
	}
	pending.clear();
}

<*
 Declares the unnamed records in `c_type` under names made from `name`, and maps its unnamed enums to the integers they
 are stored as. A record that is declared already keeps its name.
 @param [&in] c_type
 @param c_object : "C expression of an object of `c_type`; empty if there is none."
*>
fn void ParseContext.name_unnamed_types(&self, Type* c_type, String name, String c_object)
{
	List{Type*} types;
	types.tinit();
	collect_unnamed_types(c_type, &types);
	foreach (i, type : types)
	{
		ClangNode*? declaration = self.unnamed_decls.get(type.name);
		if (catch declaration) continue;
		if (declaration.kind == "EnumDecl")
		{
			self.tu.unnamed_types.set(type.name, self.parse_enum_body(declaration, "").backing_type);
			continue;
		}
		if (!self.declared_tags.has_key(declaration.id))
		{
			Type* declared = self.tu.unnamed_type(i > 0 ? string::tformat("%s_%d", name, i + 1) : name);
			self.parse_record_decl(declaration, declared, type == c_type.root() ? element_c_object(self.allocator, c_object, c_type) : "");
		}
		if (try c3_name = self.declared_tags.get(declaration.id)) self.tu.unnamed_types.set(type.name, self.tu.named_type(c3_name));
	}
}

<*
 Parses a Clang ParmVarDecl into a CParam.
 @param [&in] node
*>
fn CParam ParseContext.parse_param_decl(&self, String fn_c3_name, ClangNode* node, int index)
{
	String raw_name = node.name;
	if (raw_name.len == 0)
	{
		raw_name = string::format(self.allocator, "arg%d", index);
	}

	CTypeInfo info = self.tu.type_info(node);
	String c3_name = to_snake_case(self.allocator, raw_name);
	String type_name = string::tformat("%s_%s", fn_c3_name, raw_name);
	self.name_unnamed_types(info.type, type_name, "");

	return {
		.name = c3_name,
		.type = self.tu.object_type(self.tu.c3_type(info.type, name: type_name)),
		.is_noalias = info.is_restrict
	};
}

<*
 `name` without the prefix of the options, or else of the module: `sdl_` for one named `sdl` or `sdl2`.
*>
fn String strip_symbol_prefix(String name, BindgenOptions options) @local
{
	String module_prefix = to_snake_case(tmem, options.module_name).trim_right("_");
	String[] prefixes = { module_prefix.tconcat("_"), module_prefix.trim_right("0123456789_").tconcat("_") };
	if (options.strip_func_prefix.len) prefixes = { to_snake_case(tmem, options.strip_func_prefix).trim_right("_") };
	foreach (prefix : prefixes)
	{
		if (prefix == "_" || !name.starts_with(prefix)) continue;
		String stripped = name[prefix.len..].trim_left("_");
		if (stripped.len && !stripped[0].is_digit()) return stripped;
	}
	return name;
}

<*
 The C3 name of the function or variable `c_name`, which others can have as well. It keeps its prefix if C has a symbol
 named like the rest: `jack_free` next to `free`.
*>
fn String ParseContext.c3_symbol_name(&self, String c_name)
{
	String name = to_snake_case(tmem, c_name);
	String stripped = strip_symbol_prefix(name, self.options);
	return sanitize_identifier(self.allocator, self.c_symbols.contains(stripped) ? name : stripped);
}

<*
 Parses a Clang VarDecl object.
 @param [&in] node
*>
fn void ParseContext.parse_var_decl(&self, ClangNode* node)
{
	String c_name = node.name;
	if (node.isInvalid || !c_name.len || !self.seen_symbols.add(c_name)) return;

	CTypeInfo info = self.tu.type_info(node);
	if (node.is_static())
	{
		if (info.is_const && @ok(node.first_inner())) self.tu.static_constants.push(node);
		return;
	}
	if (info.type.name == "void") return;

	self.name_unnamed_types(info.type, c_name, c_name);
	Type* type = self.tu.object_type(self.tu.c3_type(info.type, name: c_name));
	self.tu.variables.push({
		.symbol = self.symbol_name(node),
		.c3_name = self.c3_symbol_name(c_name),
		.type = type,
		.is_thread_local = node.tls.len > 0
	});
}

<*
 Whether the declaration is private to the C files that include it, so no library has its symbol.
*>
fn bool ClangNode.is_static(&self) => self.storageClass == "static";

fn bool ClangNode.has_attribute(&self, String kind)
{
	foreach (&child : self.inner) if (child.kind == kind) return true;
	return false;
}

<*
 The `@cname` of a function or variable: its name, or the symbol an `__asm__` label gives it.
 @param [&in] node
*>
fn String ParseContext.symbol_name(&self, ClangNode* node)
{
	if (!node.has_attribute("AsmLabelAttr")) return node.name.copy(self.allocator);
	String prefix = self.tu.symbol_prefix;
	if (node.mangledName.starts_with(prefix)) return node.mangledName[prefix.len..].copy(self.allocator);
	// LLVM adds no prefix after \x01.
	return string::format(self.allocator, `\x01%s`, node.mangledName);
}

<*
 Parses a Clang FunctionDecl object.
 @param [&in] node
*>
fn void ParseContext.parse_function_decl(&self, ClangNode* node)
{
	String c_name = node.name;
	if (node.isInvalid || !c_name.len || !self.seen_symbols.add(c_name) || node.is_static()) return;

	Type* function = self.tu.type_info(node).desugared;
	if (function.kind != TYPE_FUNCTION) return;

	String c3_name = deduplicate_name(&self.symbol_names, self.c3_symbol_name(c_name), self.allocator);
	String return_name = c3_name.tconcat("_return");
	self.name_unnamed_types(function.inner, return_name, "");

	List{CParam} params;
	params.init(self.allocator);

	HashSet{String} seen_param_names;
	seen_param_names.tinit();

	int param_idx;
	foreach (&child : node.inner)
	{
		if (child.kind != "ParmVarDecl" || self.tu.type_info(child).type.name == "void") continue;

		CParam p = self.parse_param_decl(c3_name, child, param_idx++);
		p.name = deduplicate_name(&seen_param_names, p.name, self.allocator);
		params.push(p);
	}

	self.tu.functions.push({
		.symbol = self.symbol_name(node),
		.c3_name = c3_name,
		.ret_type = self.tu.c3_type(function.inner, name: return_name),
		.params = params,
		.is_variadic = function.variadic
	});
}

<*
 @param c_object : "C expression of an object of the record, or empty if it cannot be named."
 @param [&in] node
*>
fn bool ParseContext.parse_record_fields(&self, ClangNode* node, String c_name, String c_object, List{CField}* fields)
{
	List{ClangNode*} pending;
	pending.tinit();
	HashSet{String} names;
	names.tinit();
	foreach (i, &child : node.inner)
	{
		self.link_unnamed_types(child, &pending);
		String name = child.name;
		switch (child.kind)
		{
			case "RecordDecl":
				if (name.len)
				{
					self.parse_record_decl(child, self.tu.tag_type(name), record_c_object(self.allocator, child, name));
				}
				else
				{
					self.anon_records.set(child.id, child);
				}
				continue;
			case "EnumDecl":
				if (name.len) self.parse_enum_decl(child, self.tu.tag_type(name));
				continue;
			case "FieldDecl":
				break;
			default:
				continue;
		}

		CTypeInfo info = self.tu.type_info(child);
		if (child.isInvalid || info.type.name == "void") return false;

		int bit_width = child.isBitfield ? (int)(constant_value(child) ?? -1) : -1;
		String c3_name = name;
		if (!name.len && bit_width < 0) c3_name = string::tformat("_field%d", i);
		String type_name = string::tformat("%s_%s", c_name, c3_name);
		self.name_unnamed_types(info.type, type_name, name.len && c_object.len ? string::tformat("%s.%s", c_object, name) : c_object);
		if (c3_name.len) c3_name = deduplicate_name(&names, to_snake_case(self.allocator, c3_name), self.allocator);

		fields.push({
			.c_name = name.copy(self.allocator),
			.c3_name = c3_name,
			.type = self.tu.object_type(self.tu.c3_type(info.type, is_field: true, name: type_name)),
			.bit_width = bit_width
		});
	}
	return true;
}

<*
 C expression of an object of the record named `c_name`, spelled with its tag when `c_name` is the
 tag and as a typedef otherwise.
 @param [&in] node
*>
fn String record_c_object(Allocator allocator, ClangNode* node, String c_name)
{
	if (node.name != c_name) return string::format(allocator, "(*(%s*)0)", c_name);
	return string::format(allocator, "(*(%s %s*)0)", (node.tagUsed.len ? node.tagUsed : "struct"), c_name);
}

<*
 C expression of what the pointers and arrays of `object`, which has the C type `type`, lead to; empty if `object` is.
 @param [&in] type
*>
fn String element_c_object(Allocator allocator, String object, Type* type)
{
	if (!object.len) return "";
	DString out;
	out.init(allocator);
	out.append(object);
	for (Type* outer = type; outer != type.root(); outer = outer.inner) out.append("[0]");
	return out.str_view();
}

<*
 Declares the record of `node` as `declared`: its tag, a typedef of it, or a name made up for it.
 Synthesizes named sub-records for anonymous union/struct fields.
 @param [&in] node
 @param [&in] declared
 @param c_object : "C expression of an object of the record, or empty if it cannot be named."
*>
fn void ParseContext.parse_record_decl(&self, ClangNode* node, Type* declared, String c_object)
{
	String c_name = declared.name;
	ClangNode* definition = self.tu.resolve_complete_decl(node, &self.anon_records, &self.record_decls);
	// Another declaration has the body.
	if (!node.is_complete() && definition.is_complete()) return;

	bool is_complete = node.completeDefinition;
	String c3_name = self.tu.c3_type_name(self.allocator, declared);
	CStruct*? existing = find_struct(self.tu, declared);
	if (try existing)
	{
		if (!existing.is_opaque || !is_complete) return;
	}
	else
	{
		self.tu.declared_types.add(declared);
		if (self.is_declared_as_alias(definition, c_name, c3_name)) return;
	}

	List{CField} fields;
	fields.init(self.allocator);
	if (is_complete) is_complete = self.parse_record_fields(node, c_name, c_object, &fields);

	CStruct record = {
		.declared = declared,
		.c3_name = c3_name,
		.is_union = node.tagUsed == "union",
		.is_opaque = !is_complete,
		.c_object = c_object,
		.fields = fields
	};
	// Not looked up earlier: parsing the fields can grow the list.
	if (try known = find_struct(self.tu, declared))
	{
		*known = record;
		return;
	}
	self.tu.structs.push(record);
}

<*
 Declares `c3_name` as an alias when the record or enum of `node` has another C3 name already. Otherwise it is its name.
 @param [&in] node
*>
fn bool ParseContext.is_declared_as_alias(&self, ClangNode* node, String c_name, String c3_name)
{
	if (!node.id.len) return false;
	if (try declared = self.declared_tags.get(node.id))
	{
		self.tu.typedefs.push({ .c_name = c_name.copy(self.allocator), .c3_name = c3_name, .type = self.tu.named_type(declared) });
		return true;
	}
	self.declared_tags.set(node.id, c3_name);
	return false;
}

fn CStruct*? find_struct(CTranslationUnit* tu, Type* declared) @local
{
	foreach (&st : tu.structs) if (st.declared == declared) return st;
	return NOT_FOUND~;
}

<*
 Declares the enum of `node` as `declared`: its tag or a typedef of it.
 @param [&in] node
 @param [&in] declared
*>
fn void ParseContext.parse_enum_decl(&self, ClangNode* node, Type* declared)
{
	// Another declaration has the body.
	if (!node.is_complete() && self.tu.resolve_complete_decl(node, &self.anon_enums, &self.enum_decls).is_complete()) return;

	String c_name = declared.name;
	String c3_name = self.tu.c3_type_name(self.allocator, declared);

	foreach (&e : self.tu.enums) if (e.declared == declared) return;
	self.tu.declared_types.add(declared);
	if (self.is_declared_as_alias(node, c_name, c3_name)) return;

	EnumBody body = self.parse_enum_body(node, common_enum_constant_prefix(node));
	self.tu.enums.push({
		.declared = declared,
		.c3_name = c3_name,
		.is_constdef = !body.is_sequential,
		.backing_type = body.backing_type,
		.variants = body.variants
	});
}

struct EnumBody
{
	List{CEnumVariant} variants;
	bool is_sequential;
	Type* backing_type;
}

<*
 Collects EnumConstantDecl children with resolved values.
 Strips `strip_prefix` from variant names.
 @param [&in] node
*>
fn EnumBody ParseContext.parse_enum_body(&self, ClangNode* node, String strip_prefix)
{
	List{CEnumVariant} variants;
	variants.init(self.allocator);

	HashSet{String} seen_variant_names;
	seen_variant_names.tinit();

	bool is_sequential = true;
	int128 expected_val;
	int128 min_val;
	int128 max_val;

	foreach (&child : node.inner)
	{
		String v_name = child.name;
		if (child.kind != "EnumConstantDecl") continue;

		int128 val = constant_value(child) ?? expected_val;
		if (self.tu.has_int_enums) val = (int)val;
		is_sequential &= val == expected_val;

		String v_c3 = deduplicate_name(&seen_variant_names, c3_constant_name(self.allocator, v_name)[strip_prefix.len..], self.allocator);

		min_val = min(min_val, val);
		max_val = max(max_val, val);
		variants.push({
			.c_name = v_name.copy(self.allocator),
			.c3_name = v_c3,
			.value = val
		});

		expected_val = val + 1;
	}

	return { variants, is_sequential, self.enum_backing_type(node, min_val, max_val) };
}

<*
 C3 type with the size and sign of an enum: its fixed type, or else the smallest one from `int` up, or from
 `char` up when packed, that holds its values.
 @param [&in] node
*>
fn Type* ParseContext.enum_backing_type(&self, ClangNode* node, int128 min, int128 max)
{
	ClangType fixed = node.fixedUnderlyingType;
	if (fixed.qualType.len)
	{
		String spelled = fixed.desugaredQualType.len ? fixed.desugaredQualType : fixed.qualType;
		Type* type = self.tu.c3_type(read_c_type(&self.tu.types, spelled));
		return type.kind == TYPE_BOOL ? self.tu.named_type("char") : type;
	}
	if (self.tu.has_int_enums) return self.tu.named_type("int");

	sz size = self.tu.int_size;
	foreach (&child : node.inner) if (child.kind == "PackedAttr") size = 1;
	while (size < 8 && (max - min) >> (size * 8) > 0) size *= 2;
	int128 signed_max = ((int128)1 << (size * 8 - 1)) - 1;
	if (min < 0 && size < 8 && (max > signed_max || min < -signed_max - 1)) size *= 2;

	bool is_signed = min < 0 || (size == self.tu.int_size && max <= signed_max);
	switch (size)
	{
		case 1:  return self.tu.named_type(is_signed ? "ichar" : "char");
		case 2:  return self.tu.named_type(is_signed ? "short" : "ushort");
		case 4:  return self.tu.named_type(is_signed ? "int" : "uint");
		default: return self.tu.named_type(is_signed ? "long" : "ulong");
	}
}

<*
 Emits a top-level anonymous enum whose constants no typedef has claimed.
 A shared constant-name prefix becomes an inline constdef, otherwise each constant becomes a const.
 @param [&in] node
*>
fn void ParseContext.parse_anonymous_enum(&self, ClangNode* node)
{
	String prefix = common_enum_constant_prefix(node);
	EnumBody body = self.parse_enum_body(node, prefix);
	if (body.variants.len() == 0 || is_enum_constant_emitted(self.tu, body.variants[0].c_name)) return;

	if (prefix.len == 0)
	{
		foreach (v : body.variants)
		{
			self.tu.constants.push({
				.c_name = v.c_name,
				.name = v.c3_name,
				.value = string::format(self.allocator, "%d", v.value),
				.c3_type = body.backing_type.name
			});
		}
		return;
	}

	HashSet{String} taken_type_names;
	taken_type_names.tinit();
	self.tu.add_type_names(&taken_type_names);

	String type_c_name = prefix.trim("_").to_lower_copy(tmem);
	String c3_name = capitalize_ascii(self.allocator, sanitize_c3_type_name(tmem, type_c_name, self.tu.type_prefix));
	if (taken_type_names.contains(c3_name)) c3_name = string::format(self.allocator, "%sKind", c3_name);
	self.tu.enums.push({
		.c3_name = deduplicate_name(&taken_type_names, c3_name, self.allocator),
		.is_constdef = true,
		.is_inline = true,
		.backing_type = body.backing_type,
		.variants = body.variants
	});
}

<*
 Longest common prefix of an enum's constant names, cut after a '_' so every name keeps a leading letter.
 Empty when fewer than two constants exist or no such prefix is shared.
 @param [&in] node
*>
fn String common_enum_constant_prefix(ClangNode* node) @local
{
	List{String} names;
	names.tinit();
	foreach (&child : node.inner)
	{
		if (child.kind == "EnumConstantDecl") names.push(c3_constant_name(tmem, child.name));
	}
	if (names.len() < 2) return "";

	String prefix = names[0];
	foreach (name : names.array_view()[1..])
	{
		sz n;
		while (n < prefix.len && n < name.len && prefix[n] == name[n]) n++;
		prefix = prefix[:n];
	}

	while (try cut = prefix.rindex_of_char('_'))
	{
		prefix = prefix[:cut + 1];
		if (prefix.trim("_").len == 0) return "";
		if (leaves_valid_constant_names(names.array_view(), prefix)) return prefix;
		prefix = prefix[:cut];
	}
	return "";
}

<*
 Whether removing `prefix` leaves every name starting with a letter.
*>
fn bool leaves_valid_constant_names(String[] names, String prefix) @local
{
	foreach (name : names)
	{
		if (name.len <= prefix.len || !name[prefix.len].is_alpha()) return false;
	}
	return true;
}

fn bool is_enum_constant_emitted(CTranslationUnit* tu, String c_name) @local
{
	foreach (&e : tu.enums)
	{
		foreach (&v : e.variants) if (v.c_name == c_name) return true;
	}
	return false;
}

<*
 Parses a TypedefDecl into either an alias (function pointers) or struct/type alias.
 Resolves anonymous RecordDecl / EnumDecl references by ID.
 @param [&in] node
*>
fn void ParseContext.parse_typedef_decl(&self, ClangNode* node)
{
	if (node.isInvalid) return;

	String c_name = node.name;
	foreach (&child : node.inner)
	{
		if (child.kind != "ElaboratedType" && child.kind != "RecordType" && child.kind != "EnumType") continue;

		if (try rec_child = find_node(child, "RecordDecl", through_typedefs: false))
		{
			ClangNode* full_rec = self.tu.resolve_complete_decl(rec_child, &self.anon_records, &self.record_decls);
			String tag_name = full_rec.name;
			bool is_ptr = (self.tu.c_typedefs.get(c_name).kind ?? TypeKind.TYPE_NAMED) == TYPE_POINTER;
			if (is_anonymous_tag_name(tag_name) || (tag_name.starts_with("_") && !is_ptr))
			{
				self.parse_record_decl(full_rec, self.tu.declared_type(c_name), record_c_object(self.allocator, full_rec, c_name));
				return;
			}
		}
		else if (try enum_child = find_node(child, "EnumDecl", through_typedefs: false))
		{
			ClangNode* full_enum = self.tu.resolve_complete_decl(enum_child, &self.anon_enums, &self.enum_decls);
			String tag_name = full_enum.name;
			if (is_anonymous_tag_name(tag_name) || tag_name.starts_with("_"))
			{
				self.parse_enum_decl(full_enum, self.tu.declared_type(c_name));
				return;
			}
		}
	}

	if (is_fundamental_c_type(c_name)) return;

	Type* declared = self.tu.declared_type(c_name);
	if (self.tu.type_behind(declared) == declared)
	{
		self.tu.referenced_types.add(declared);
		return;
	}
	self.tu.declared_types.add(declared);

	self.push_typedef(c_name, self.tu.type_info(node));
}

fn void ParseContext.push_typedef(&self, String c_name, CTypeInfo info)
{
	self.name_unnamed_types(info.type, c_name, string::tformat("(*(%s *)0)", c_name));
	Type* function = info.type.kind == TYPE_POINTER ? info.type.inner : info.type;
	self.tu.typedefs.push({
		.c_name = c_name.copy(self.allocator),
		.c3_name = self.tu.c3_type_name(self.allocator, self.tu.declared_type(c_name)),
		.type = function.kind == TYPE_FUNCTION ? self.tu.c3_function_type(function, c_name) : self.tu.c3_type(info.type, name: c_name)
	});
}

<*
 Parses the top-level Clang TranslationUnitDecl JSON into a CTranslationUnit.
 @param [&inout] tu
 @param [&in] root
*>
fn void parse_clang_ast_json(
	Allocator allocator,
	CTranslationUnit* tu,
	ClangNode* root,
	BindgenOptions options
)
{
	ParseContext ctx;
	ctx.init(allocator, tu, options);
	defer ctx.free();
	ctx.parse(root);
}

enum NameChange @local
{
	NONE,
	RESPELLED,
	UNDERSCORE_DROPPED
}

fn NameChange ParseContext.name_change(&self, String c_name)
{
	if (c_name.starts_with("_")) return UNDERSCORE_DROPPED;
	return sanitize_c3_type_name(tmem, c_name, "") == c_name ? NONE : RESPELLED;
}

<*
 Gives C3 names to the types that `nodes` declare. Where names clash, typedefs come before tags, and then
 names that stay as they are in C first and those with a leading `_` last.
*>
fn void ParseContext.claim_type_names(&self, ClangNode*[] nodes)
{
	foreach (bool is_typedef : { true, false })
	{
		foreach (NameChange change : NameChange::values)
		{
			foreach (node : nodes)
			{
				String kind = node.kind;
				bool has_kind = is_typedef ? kind == "TypedefDecl" : kind == "RecordDecl" || kind == "EnumDecl";
				String c_name = node.name;
				if (!has_kind || !c_name.len || is_fundamental_c_type(c_name) || self.name_change(c_name) != change) continue;
				self.tu.c3_type_name(tmem, is_typedef ? self.tu.declared_type(c_name) : self.tu.tag_type(c_name));
			}
		}
	}
}

<*
 Records what the typedefs, records and enums of every header declare.
*>
fn void ParseContext.index_types(&self, ClangNode[] nodes)
{
	CTranslationUnit* tu = self.tu;
	List{ClangNode*} pending;
	pending.tinit();
	foreach (&node : nodes)
	{
		self.link_unnamed_types(node, &pending);
		if (node.isInvalid) continue;
		switch (node.kind)
		{
			case "RecordDecl":
				tu.collect_tags(node);
				tu.index_tag_decl(node, &self.record_decls, &self.anon_records);
			case "EnumDecl":
				tu.collect_tags(node);
				tu.index_tag_decl(node, &self.enum_decls, &self.anon_enums);
			case "TypedefDecl":
				String name = node.name;
				CTypeInfo info = tu.type_info(node);
				Type* type = info.desugared;
				if (info.type.kind == TYPE_NAMED && declares_unnamed_type(node)) type = tu.types.named(name, name);
				tu.c_typedefs.set(name.copy(self.allocator), type);
				String type_name = type.kind == TYPE_NAMED ? name : "";
				if (try record = find_node(node, "RecordDecl"))
				{
					tu.index_tag_decl(record, &self.record_decls, &self.anon_records, type_name);
				}
				else if (try enum_node = find_node(node, "EnumDecl"))
				{
					tu.index_tag_decl(enum_node, &self.enum_decls, &self.anon_enums, type_name);
				}
		}
	}
}

<*
 Adds the declarations of the header and of all it includes to the translation unit.
 @param [&in] root
*>
fn void ParseContext.parse(&self, ClangNode* root)
{
	CTranslationUnit* tu = self.tu;
	tu.type_prefix = self.options.type_prefix;
	self.index_types(root.inner);
	List{ClangNode*} declarations;
	declarations.tinit();
	foreach (&node : root.inner) if (!node.isImplicit) declarations.push(node);
	ClangNode*[] nodes = declarations.array_view();
	self.claim_type_names(nodes);
	foreach (node : nodes) if (node.kind == "FunctionDecl" || node.kind == "VarDecl") self.c_symbols.add(node.name);

	List{ClangNode*} anonymous_enums;
	anonymous_enums.tinit();
	List{ClangNode*} pending;
	pending.tinit();
	foreach (node : nodes)
	{
		self.link_unnamed_types(node, &pending);
		String name = node.name;
		switch (node.kind)
		{
			case "FunctionDecl":
				self.parse_function_decl(node);
			case "VarDecl":
				self.parse_var_decl(node);
			case "RecordDecl":
				if (name.len) self.parse_record_decl(node, tu.tag_type(name), record_c_object(self.allocator, node, name));
			case "EnumDecl":
				if (name.len)
				{
					self.parse_enum_decl(node, tu.tag_type(name));
				}
				else
				{
					anonymous_enums.push(node);
				}
			case "TypedefDecl":
				self.parse_typedef_decl(node);
		}
	}
	foreach (&v : tu.variables) v.c3_name = deduplicate_name(&self.symbol_names, v.c3_name, self.allocator);
	self.declare_referenced_types();
	foreach (node : anonymous_enums) self.parse_anonymous_enum(node);
}

<*
 Declares the types that mapped types refer to and that are not declared yet.
 @return "Whether it declared any."
*>
fn bool ParseContext.declare_referenced_types(&self)
{
	CTranslationUnit* tu = self.tu;
	sz declared = tu.declared_types.len();
	OrderedSetIterator{Type*} references = tu.referenced_types.iter();
	while (references.next())
	{
		Type* type = *references.get()!!;
		if (tu.declared_types.contains(type)) continue;

		if (try record = tu.find_tag_decl(type, &self.record_decls))
		{
			self.parse_record_decl(record, type, record_c_object(self.allocator, record, type.name));
		}
		else if (try enum_node = tu.find_tag_decl(type, &self.enum_decls))
		{
			self.parse_enum_decl(enum_node, type);
		}
		else if (tu.type_behind(type) != type)
		{
			Type* aliased = tu.c_typedefs.get(type.name)!!;
			tu.declared_types.add(type);
			self.push_typedef(type.name, { .type = aliased, .desugared = aliased });
		}
	}
	return tu.declared_types.len() > declared;
}
