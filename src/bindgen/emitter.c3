module lsp::bindgen;
import std, analyzer;

<*
 Emits preprocessor constants as C3 const declarations.
*>
fn void emit_constants(DString* sb, CTranslationUnit* tu) @local
{
	if (!tu.constants.len()) return;

	sb.append("// Constants\n");
	foreach (c : tu.constants)
	{
		sb.appendf("const %s %s = %s;\n", c.c3_type, c.name, c.value);
	}
	sb.append_char('\n');
}

<*
 Whether C3 can call and implement functions of the type `function`.
 @param [&in] function
*>
fn bool is_callable(CTranslationUnit* tu, Type* function) @local
{
	foreach (param : function.args) if (tu.is_unpassable(param)) return false;
	return !tu.is_unpassable(function.inner);
}

<*
 Emits typedefs and function pointer callbacks as C3 alias declarations.
 Expects `cleanup_typedef_conflicts` to have run.
*>
fn void emit_typedefs(DString* sb, CTranslationUnit* tu) @local
{
	if (!tu.typedefs.len()) return;

	sb.append("// Type Aliases & Callbacks\n");
	foreach (td : tu.typedefs)
	{
		if (td.type.kind == TYPE_FUNCTION && !is_callable(tu, td.type))
		{
			sb.appendf("alias %s = void*;\n", td.c3_name);
			continue;
		}
		if (tu.is_oversized_vector(td.type))
		{
			sb.appendf("struct %s @align(%d)\n{\n\t%s[%s] elements;\n}\n", td.c3_name, tu.layout_of(td.type).alignment, td.type.inner, td.type.len);
			continue;
		}
		sb.appendf(td.is_simd ? "typedef %s = %s @simd;\n" : "alias %s = %s;\n", td.c3_name, td.type);
	}
	sb.append_char('\n');
}

<*
 Emits C enums conforming to vendor guidelines:
 - Sequential 0-started enums emit as 'enum Name { ... }'
 - Non-sequential or bitflag enums emit as 'constdef Name : int { ... }'
*>
fn void emit_enums(DString* sb, CTranslationUnit* tu) @local
{
	if (!tu.enums.len()) return;

	foreach (e : tu.enums)
	{
		if (e.variants.len() == 0)
		{
			sb.appendf("typedef %s = %s;\n\n", e.c3_name, e.backing_type);
			continue;
		}

		sb.appendf("%s %s", e.is_constdef ? "constdef" : "enum", e.c3_name);
		if (e.is_constdef || e.backing_type.kind != TYPE_I32) sb.appendf(" : %s%s", e.is_inline ? "inline " : "", e.backing_type);
		sb.append("\n{\n");
		foreach (i, v : e.variants)
		{
			sb.appendf("\t%s", v.c3_name);
			if (e.is_constdef) sb.appendf(" = %d%s", v.value, literal_suffix(e.backing_type, v.value));
			sb.append(i + 1 < e.variants.len() ? ",\n" : "\n");
		}
		sb.append("}\n\n");
	}
}

<*
 What makes a literal of `value` one of `type`; empty for those that fit an `int`.
 @param [&in] type
*>
fn String literal_suffix(Type* type, int128 value) @local
{
	if (value >= int::min && value <= int::max) return "";
	switch (type.kind)
	{
		case TYPE_U32: return "u";
		case TYPE_U64: return "UL";
		case TYPE_I64: return "L";
		default:       return "";
	}
}

fn CStruct*? find_struct_by_name(CTranslationUnit* tu, String name)
{
	foreach (&st : tu.structs) if (st.c3_name == name) return st;
	foreach (&td : tu.typedefs) if (td.c3_name == name) return find_struct_by_name(tu, td.type.name);
	return NOT_FOUND~;
}

fn bool is_flexible(Type* type) => type.kind == TYPE_ARRAY && type.len == "*";

<*
 The struct holding the flexible array member that `st` ends with, following by-value last fields.
 @param [&in] st : "Struct to inspect."
*>
fn CStruct*? fam_owner(CTranslationUnit* tu, CStruct* st) @local
{
	if (st.is_union || st.is_opaque || st.fields.len() == 0) return NOT_FOUND~;
	CField last_f = st.fields.get(st.fields.len() - 1);
	if (is_flexible(last_f.type)) return st;
	CStruct* sub = find_struct_by_name(tu, last_f.type.name)!;
	if (sub == st) return NOT_FOUND~;
	return fam_owner(tu, sub);
}

<*
 `type` with arrays of `element` replaced by `element` itself.
 @param [&in] type
 @param [&in] element
*>
fn Type* without_arrays_of(CTranslationUnit* tu, Type* type, CStruct* element) @local
{
	Type* inner = type.inner ? without_arrays_of(tu, type.inner, element) : null;
	switch (type.kind)
	{
		case TYPE_ARRAY:
			if ((find_struct_by_name(tu, inner.name) ?? null) == element) return inner;
			return tu.types.array_of(inner, type.len);
		case TYPE_POINTER:
			return tu.types.pointer_to(inner);
		case TYPE_FUNCTION:
			Type*[] params = alloc::clone_slice(tmem, type.args);
			foreach (&param : params) *param = without_arrays_of(tu, *param, element);
			return tu.types.function(inner, params, type.variadic);
		default:
			return type;
	}
}

<*
 Makes `st`, which has no size, opaque. The members of its type become its flexible member, or go if it has none.
 @param [&inout] st
*>
fn void flatten_sizeless_record(CTranslationUnit* tu, CStruct* st) @local
{
	while (st.fields.len() > 1) st.fields.remove_last();
	CField? flexible = st.fields.len() ? st.fields.get(0) : NOT_FOUND~;
	st.is_opaque = true;
	st.fields.clear();

	foreach (&td : tu.typedefs) td.type = without_arrays_of(tu, td.type, st);
	tu.@each_member_type(; Type** type)
	{
		*type = without_arrays_of(tu, *type, st);
	};
	foreach (&v : tu.variables)
	{
		if ((find_struct_by_name(tu, v.type.name) ?? null) == st) v.type = flexible.type.inner ?? tu.named_type("char");
	}
	foreach (&outer : tu.structs)
	{
		for (sz i = outer.fields.len() - 1; i >= 0; i--)
		{
			CField* f = outer.fields.get_ref(i);
			if ((find_struct_by_name(tu, f.type.name) ?? null) != st) continue;
			if (try member = flexible)
			{
				f.type = member.type;
			}
			else
			{
				outer.fields.remove_at(i);
			}
		}
	}
}

<*
 Drops the flexible member that the struct named `c3_name` ends with, if any.
*>
fn void drop_last_flexible_member(CTranslationUnit* tu, String c3_name) @local
{
	if (try st = find_struct_by_name(tu, c3_name) && try owner = fam_owner(tu, st))
	{
		owner.fields.remove_last();
	}
}

<*
 Drops the flexible member of every struct that `type` has an array of.
 @param [&in] type
*>
fn void drop_flexible_elements(CTranslationUnit* tu, Type* type) @local
{
	for (; type.inner; type = type.inner)
	{
		foreach (param : type.args) drop_flexible_elements(tu, param);
		if (type.kind == TYPE_ARRAY) drop_last_flexible_member(tu, type.inner.name);
	}
}

<*
 Drops the flexible members C3 has no place for: those in a union, before another member, or in a struct that
 is an array element or comes before another member.
*>
fn void drop_unsupported_flexible_members(CTranslationUnit* tu) @local
{
	// Flattening a record can leave the one holding it without a size.
	bool is_done;
	while (!is_done)
	{
		is_done = true;
		foreach (&st : tu.structs)
		{
			if (!lacks_sized_members(st)) continue;
			flatten_sizeless_record(tu, st);
			is_done = false;
		}
	}

	// C3 has no variables of an opaque type; `&name` still gives the address.
	foreach (&v : tu.variables)
	{
		if (try st = find_struct_by_name(tu, v.type.name) && st.is_opaque) v.type = tu.named_type("char");
	}

	foreach (&st : tu.structs)
	{
		for (sz i = st.fields.len() - 1; i >= 0; i--)
		{
			bool is_last = i == st.fields.len() - 1;
			if (is_flexible(st.fields.get(i).type) && (st.is_union || !is_last)) st.fields.remove_at(i);
		}
	}

	foreach (&st : tu.structs)
	{
		foreach (i, f : st.fields)
		{
			if (st.is_union || i == st.fields.len() - 1) continue;
			drop_last_flexible_member(tu, f.type.name);
		}
	}
	foreach (td : tu.typedefs) drop_flexible_elements(tu, td.type);
	tu.@each_member_type(; Type** type)
	{
		drop_flexible_elements(tu, *type);
	};
}

<*
 Runs the body for the type of every struct member, variable, and function result and parameter.
*>
macro void CTranslationUnit.@each_member_type(&self; @body(Type** type))
{
	foreach (&st : self.structs)
	{
		foreach (&f : st.fields) @body(&f.type);
	}
	foreach (&v : self.variables) @body(&v.type);
	foreach (&function : self.functions)
	{
		@body(&function.ret_type);
		foreach (&param : function.params) @body(&param.type);
	}
}

fn void record_missing_type(HashSet{String}* known, List{String}* missing, Type* type) @local
{
	type = type.root();
	if (type.kind == TYPE_FUNCTION)
	{
		record_missing_type(known, missing, type.inner);
		foreach (param : type.args) record_missing_type(known, missing, param);
		return;
	}
	String t = type.name;
	String name = t.trim_left("_");
	if (type.kind != TYPE_NAMED || name.len == 0 || t.len > MAX_IDENTIFIER_LEN || !name[0].is_upper() || is_c3_type(t)) return;
	if (known.add(t)) missing.push(t);
}

<*
 Drops typedefs that cannot be emitted as aliases: identity or builtin names, keywords,
 names taken by a struct or enum, and later duplicates. Breaks self-referential handles into void*.
 @param [&inout] tu
*>
fn void cleanup_typedef_conflicts(CTranslationUnit* tu) @local
{
	HashSet{String} taken_names;
	taken_names.tinit();
	tu.add_type_names(&taken_names, typedefs: false);

	sz kept;
	foreach (td : tu.typedefs)
	{
		if (td.c3_name == td.type.name || is_c3_type(td.c3_name) || is_c3_keyword(td.c3_name) || !taken_names.add(td.c3_name)) continue;
		tu.typedefs[kept++] = td;
	}
	while (tu.typedefs.len() > kept) tu.typedefs.remove_last();
}

<*
 Emits the bitfields from `start_idx` up to `end_idx`, which share a bitstruct.
*>
fn void emit_bitfield_members(DString* sb, List{CField}* fields, sz start_idx, sz end_idx, String indent) @local
{
	for (sz j = start_idx; j < end_idx; j++)
	{
		CField* bf = fields.get_ref(j);
		if (!bf.c3_name.len || !bf.bit_width) continue;
		sz start_bit = bf.bit_offset - fields.get(start_idx).offset * 8;
		sz end_bit = start_bit + bf.bit_width - 1;
		sb.appendf("%s%s %s : %d..%d;\n", indent, bf.type, bf.c3_name, start_bit, end_bit);
	}
}

fn void emit_alignment(DString* sb, sz alignment) @local
{
	if (alignment) sb.appendf(" @align(%d)", alignment);
}

<*
 Emits C structs and unions, and opaque declarations for missing types.
 @param [&in] tu
*>
fn void emit_structs(DString* sb, CTranslationUnit* tu) @local
{
	HashSet{String} known_types;
	known_types.tinit();
	tu.add_type_names(&known_types);

	foreach (stored : tu.stored_types)
	{
		sb.appendf("<* The storage of a C `%s`. *>\n", stored.c_name);
		TypeLayout layout = tu.type_layouts.get(stored.c3_name) ?? {};
		if (stored.is_vector)
		{
			sb.appendf("typedef %s = char[<%d>] @simd;\n\n", stored.c3_name, layout.size);
			continue;
		}
		sb.appendf("struct %s @align(%d)\n{\n\tchar[%d] bytes;\n}\n\n", stored.c3_name, layout.alignment, layout.size);
	}

	List{String} missing_structs;
	missing_structs.tinit();

	tu.@each_member_type(; Type** type)
	{
		record_missing_type(&known_types, &missing_structs, *type);
	};
	foreach (td : tu.typedefs) record_missing_type(&known_types, &missing_structs, td.type);

	foreach (&st : tu.structs)
	{
		if (st.is_opaque || st.fields.len() == 0)
		{
			sb.appendf("typedef %s = void;\n\n", st.c3_name);
			continue;
		}

		if (st.is_bitstruct())
		{
			sb.appendf("bitstruct %s : %s", st.c3_name, st.fields[0].bitstruct_type);
			emit_alignment(sb, st.alignment);
			sb.append("\n{\n");
			emit_bitfield_members(sb, &st.fields, 0, st.fields.len(), "\t");
			sb.append("}\n\n");
			continue;
		}

		sb.appendf("%s %s", st.is_union ? "union" : "struct", st.c3_name);
		if (st.is_packed) sb.append(" @packed");
		emit_alignment(sb, st.alignment);
		sb.append("\n{\n");

		HashSet{String} names;
		names.tinit();
		foreach (f : st.fields) if (f.bit_width < 0) names.add(f.c3_name);
		for (sz i = 0; i < st.fields.len(); i++)
		{
			CField* f = st.fields.get_ref(i);
			if (f.bit_width < 0)
			{
				sb.appendf("\t%s %s", f.type, f.c3_name);
				emit_alignment(sb, f.alignment);
				sb.append(";\n");
				continue;
			}

			sz grp_end = i + 1;
			while (!st.is_union && grp_end < st.fields.len() && st.fields.get(grp_end).bit_width >= 0) grp_end++;
			if (f.bitstruct_type)
			{
				sb.appendf("\tbitstruct %s : %s", deduplicate_name(&names, "bits", tmem), f.bitstruct_type);
				emit_alignment(sb, f.alignment);
				sb.append("\n\t{\n");
				emit_bitfield_members(sb, &st.fields, i, grp_end, "\t\t");
				sb.append("\t}\n");
			}
			i = grp_end - 1;
		}

		sb.append("}\n\n");
	}

	foreach (name : missing_structs) sb.appendf("typedef %s = void;\n\n", name);
}

<*
 Emits C functions as C3 extern declarations with @cname and @noalias attributes.
*>
fn void emit_functions(DString* sb, CTranslationUnit* tu) @local
{
	if (!tu.functions.len()) return;

	sb.append("// Functions\n");
	foreach (fn_decl : tu.functions)
	{
		bool is_callable = !tu.is_unpassable(fn_decl.ret_type);
		foreach (param : fn_decl.params) is_callable &= !tu.is_unpassable(param.type);
		if (!is_callable)
		{
			sb.appendf("// %s passes a type by value that C3 does not have.\n", fn_decl.symbol);
			continue;
		}

		sb.appendf("extern fn %s %s(", fn_decl.ret_type, fn_decl.c3_name);
		foreach (i, param : fn_decl.params)
		{
			if (i > 0) sb.append(", ");
			sb.appendf("%s %s", param.type, param.name);
			if (param.is_noalias && param.type.kind == TYPE_POINTER) sb.append(" @noalias");
		}
		if (fn_decl.is_variadic) sb.append(fn_decl.params.len() ? ", ..." : "...");
		sb.appendf(") @cname(\"%s\");\n", fn_decl.symbol);
	}
	sb.append_char('\n');
}

<*
 Emits C global variables as C3 extern declarations.
*>
fn void emit_variables(DString* sb, CTranslationUnit* tu) @local
{
	if (!tu.variables.len()) return;

	sb.append("// Global Variables\n");
	foreach (v : tu.variables)
	{
		sb.appendf("extern %s%s %s @cname(\"%s\");\n", v.is_thread_local ? "tlocal " : "", v.type, v.c3_name, v.symbol);
	}
	sb.append_char('\n');
}

<*
 Formats the complete CTranslationUnit into a C3 binding source string.
 Sanitizes the module header identifier.
 @param allocator : "Allocator used for the returned string."
 @param [&inout] tu : "Parsed translation unit containing all declarations."
 @param options   : "Bindgen configuration options."
 @return          "Generated C3 binding code."
*>
fn String emit_c3_bindings(Allocator allocator, CTranslationUnit* tu, BindgenOptions options)
{
	cleanup_typedef_conflicts(tu);
	drop_unsupported_flexible_members(tu);
	tu.lay_out_records();

	DString sb;
	sb.init(allocator);

	String mod_name = sanitize_module_name(allocator, options.module_name.len > 0 ? options.module_name : "c_lib");
	sb.appendf("module %s;\n\n", mod_name);

	emit_constants(&sb, tu);
	emit_typedefs(&sb, tu);
	emit_enums(&sb, tu);
	emit_structs(&sb, tu);
	emit_functions(&sb, tu);
	emit_variables(&sb, tu);

	return sb.str_view().copy(allocator);
}