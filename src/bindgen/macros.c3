module lsp::bindgen;
import std, analyzer;

const String[2] MACRO_PROBE_PASSES = { "__c3_probe_a_", "__c3_probe_b_" };
const String MACRO_PROBE_PREFIX = "__c3_probe_";
const String VALUE_PROBE_PREFIX = "__c3_value_";
const String MACRO_PROBE_RELOCATED_FILE = "c3_probe_b.c";

faultdef UNSUPPORTED_MACRO_VALUE;

struct ConstantSource
{
	String name;
	<* What a macro expands to. *>
	String body;
	<* Clang's declaration of a variable. *>
	ClangNode* variable;
}

<*
 Object-like #define constants from the headers in `clang -E -dD` output, in first-seen order with the last
 definition's body. Skips bodies with unbalanced brackets, which could swallow the probe declarations after them.
 The `static const` variables follow.
*>
fn ConstantSource[] collect_constant_sources(Allocator allocator, CTranslationUnit* tu, String preprocessed)
{
	HashMap{String, String} bodies;
	bodies.tinit();
	List{String} names;
	names.tinit();
	bool is_in_header;
	foreach (line : preprocessed.tsplit("\n"))
	{
		if (line.starts_with("# "))
		{
			// Clang's own macros and those of `-D` come from `<built-in>` and `<command line>`.
			is_in_header = !line.contains(` "<`);
			continue;
		}
		if (!is_in_header || !line.starts_with("#define ")) continue;

		String definition = line["#define ".len..];
		sz name_len;
		while (name_len < definition.len && definition[name_len] != ' ' && definition[name_len] != '(') name_len++;
		String name = definition[:name_len];
		if (!bodies.has_key(name)) names.push(name);
		bodies.set(name, definition[name_len..]);
	}

	List{ConstantSource} sources;
	sources.init(allocator);
	foreach (name : names)
	{
		String body = bodies.get(name)!!;
		bool has_parameters = body.starts_with("(");
		body = body.trim();
		if (has_parameters || !body.len || body == name || !has_balanced_brackets(body)) continue;
		sources.push({ .name = name.copy(allocator), .body = body.copy(allocator) });
	}
	foreach (variable : tu.static_constants) sources.push({ .name = variable.name, .variable = variable });
	return sources.array_view();
}

<*
 Probe section declaring one `__auto_type` variable per macro, so clang reports its type and initializer. Macros
 without a value produce invalid declarations. They are repeated under another file name and line numbers, so values
 that depend on where the macro expands, such as `__FILE__`, `__LINE__` or `__COUNTER__`, differ between the passes.
 It relocates the lines after it.
*>
fn String build_constant_probe(ConstantSource[] sources)
{
	DString out;
	out.tinit();
	foreach (i, prefix : MACRO_PROBE_PASSES)
	{
		if (i > 0) out.appendf("#line 1 \"%s\"\n", MACRO_PROBE_RELOCATED_FILE);
		foreach (source : sources)
		{
			if (!source.variable) out.appendf("static const __auto_type %s%s = (%s);\n", prefix, source.name, source.name);
		}
	}
	return out.str_view();
}

<*
 Writes the initializers of constants in C3. Their shape comes from clang's AST and every number in them from clang
 evaluating the C expression that reads it, such as `origin.x`.
*>
struct ConstantReader
{
	CTranslationUnit* tu;
	ConstantSource[] sources;
	<* The probe's variables, by name. *>
	HashMap{String, ClangNode*} variables;
	<* The C expressions whose values are needed. *>
	List{String} expressions;
	<* The values of the expressions that are constant, by expression. *>
	HashMap{String, String} values;
	bool is_evaluated;
}

fn void ConstantReader.tinit(&self, CTranslationUnit* tu, ConstantSource[] sources, ClangNode[] variables)
{
	*self = { .tu = tu, .sources = sources };
	self.variables.tinit();
	self.expressions.tinit();
	self.values.tinit();
	foreach (&variable : variables) if (!variable.isInvalid) self.variables.set(variable.name, variable);
}

<*
 Has clang evaluate the expressions that reading the constants asked for.
*>
fn void? ConstantReader.evaluate(&self, BindgenOptions options)
{
	self.is_evaluated = true;
	if (!self.expressions.len()) return;
	DString probe;
	probe.tinit();
	probe.append(build_constant_probe(self.sources));
	foreach (i, expression : self.expressions) probe.appendf("enum { %s%d = %s };\n", VALUE_PROBE_PREFIX, i, expression);
	foreach (&constant : probe_declarations(options, probe.str_view(), VALUE_PROBE_PREFIX)!)
	{
		String? value = find_node(constant, "ConstantExpr").text();
		sz index = constant.name[VALUE_PROBE_PREFIX.len..].to_long()!;
		if (try value && !constant.isInvalid) self.values.set(self.expressions.get(index), value);
	}
}

<*
 Emits the constants under C3 names that no other constant has. Those with a C3 name in C keep it. A macro replaces
 the enum constant it hides.
*>
fn void ConstantReader.add_constants(&self, Allocator allocator)
{
	HashSet{String} names;
	names.tinit();
	HashMap{String, CConstant*} hidden;
	hidden.tinit();
	foreach (&c : self.tu.constants)
	{
		names.add(c.name);
		hidden.set(c.c_name, c);
	}
	List{CConstant} constants;
	constants.tinit();
	foreach (constant : self.read_constants(allocator))
	{
		if (try enumerator = hidden.get(constant.c_name))
		{
			constant.name = enumerator.name;
			*enumerator = constant;
			continue;
		}
		constants.push(constant);
	}
	foreach (&constant : constants)
	{
		if (is_c3_constant_name(constant.name)) constant.name = deduplicate_name(&names, constant.name, allocator);
	}
	foreach (&constant : constants)
	{
		if (!is_c3_constant_name(constant.name))
		{
			constant.name = deduplicate_name(&names, c3_constant_name(allocator, constant.name), allocator);
		}
		self.tu.constants.push(*constant);
	}
}

<*
 The constants C3 can express, by C name. Types they need become references of the translation unit; constants of types
 that are not declared yet are left out. Before `evaluate`, their numbers are 0.
*>
fn CConstant[] ConstantReader.read_constants(&self, Allocator allocator)
{
	self.expressions.clear();
	List{CConstant} constants;
	constants.init(allocator);
	foreach (source : self.sources)
	{
		ClangNode*? variable = source.variable ?: self.variables.get(MACRO_PROBE_PASSES[0].tconcat(source.name));
		CConstant? constant = self.read_constant(allocator, variable);
		if (catch constant) continue;
		if (!source.variable)
		{
			CConstant? relocated = self.read_constant(tmem, self.variables.get(MACRO_PROBE_PASSES[1].tconcat(source.name)));
			if (constant.value != (relocated.value ?? "")) continue;
			if (try literal = c3_number_literal(allocator, source.body))
			{
				// Clang cuts a literal that no C type holds.
				if (try value = constant.value.to_int128() && value != (literal.to_int128() ?? ~value)) continue;
				constant.value = literal;
			}
		}
		constant.c_name = source.name.copy(allocator);
		constant.name = constant.c_name;
		constants.push(constant);
	}
	return constants.array_view();
}

<*
 @param [&in] variable
*>
fn CConstant? ConstantReader.read_constant(&self, Allocator allocator, ClangNode* variable)
{
	ClangNode* initializer = variable.first_inner()!;
	if (core_expr(initializer).opcode == ",") return UNSUPPORTED_MACRO_VALUE~;
	Type* type = self.tu.c3_type(self.tu.type_info(variable).type);
	return {
		.c3_type = macro_constant_type(allocator, variable, self.tu)!,
		.value = self.read_value(variable, initializer, type, variable.name)!.copy(allocator)
	};
}

<*
 C3 expression for `initializer`.
 @param [&in] typed : "The node with the C type of the value."
 @param [&in] initializer
 @param [&in] type : "The C3 type of the value."
 @param path : "The C expression that reads the value."
*>
fn String? ConstantReader.read_value(&self, ClangNode* typed, ClangNode* initializer, Type* type, String path)
{
	ClangNode* core = core_expr(initializer);
	if (core.kind == "ImplicitValueInitExpr") return "{}";
	Type* c_type = self.tu.type_info(typed).desugared;
	bool is_record = @ok(find_struct_by_name(self.tu, type.name));
	if (core.kind == "StringLiteral" && (c_type.kind == TYPE_ARRAY || c_type.kind == TYPE_POINTER))
	{
		String literal = core.text()!;
		if (!literal.starts_with("\"")) return UNSUPPORTED_MACRO_VALUE~;
		literal = c3_string_literal(tmem, literal);
		if (c_type.kind == TYPE_ARRAY || c_type.inner.name == "char") return literal;
		return string::tformat("(%s)(%s)", macro_type(typed, self.tu)!, literal);
	}
	if (c_type.kind == TYPE_ARRAY || is_record)
	{
		return core.kind == "InitListExpr" ? self.read_list(core, type, path) : UNSUPPORTED_MACRO_VALUE~;
	}
	if (c_type.kind == TYPE_POINTER) return converted_expr(typed, self.number("(__INTPTR_TYPE__)".tconcat(path))!, self.tu);

	Type* standard = self.tu.c3_type(c_type);
	if (standard.kind == TYPE_F32 || standard.kind == TYPE_F64)
	{
		String bits = self.number(string::tformat("__builtin_bit_cast(unsigned long long, (double)%s)", path))!;
		return float_expr(standard, bitcast(bits.to_ulong()!, double));
	}
	return converted_expr(typed, self.number(path)!, self.tu);
}

fn String? ConstantReader.number(&self, String expression)
{
	if (self.is_evaluated) return self.values.get(expression) ?? UNSUPPORTED_MACRO_VALUE~;
	self.expressions.push(expression);
	return "0";
}

<*
 C3 initializer list of `type` for an InitListExpr. Clang lists a union's one initialized member, and the elements of a
 partly initialized array after the value that fills the rest of it.
 @param [&in] node
 @param [&in] type
*>
fn String? ConstantReader.read_list(&self, ClangNode* node, Type* type, String path)
{
	ClangNode[] elements = node.inner;
	bool is_filled = node.array_filler.len > 0;
	if (is_filled) elements = node.array_filler[1..];
	CStruct*? record = find_struct_by_name(self.tu, type.name);

	DString out;
	out.tinit();
	out.append("{ ");
	foreach (i, &element : elements)
	{
		if (i > 0) out.append(", ");
		if (is_filled) out.appendf("[%d] = ", i);
		Type* element_type = type.inner;
		String element_path;
		if (try record)
		{
			CField* field = initialized_field(record, node, i)!;
			if (node.field) out.appendf(".%s = ", field.c3_name);
			element_type = field.type;
			element_path = field.c_name.len ? string::tformat("%s.%s", path, field.c_name) : path;
		}
		else
		{
			element_path = string::tformat("%s[%d]", path, i);
		}
		if (self.tu.is_stored_type(element_type)) return UNSUPPORTED_MACRO_VALUE~;
		out.append(self.read_value(element, element, element_type, element_path)!);
	}
	out.append(" }");
	return out.str_view();
}

<*
 The field of `record` that element `index` of the initializer list `node` sets.
 @param [&in] record
 @param [&in] node
*>
fn CField*? initialized_field(CStruct* record, ClangNode* node, sz index) @local
{
	CField* found;
	foreach (i, &field : record.fields)
	{
		if (field.bit_width >= 0) return UNSUPPORTED_MACRO_VALUE~;
		if (node.field ? field.c_name != node.field.name : i != index) continue;
		if (found) return UNSUPPORTED_MACRO_VALUE~;
		found = field;
	}
	return found ?: UNSUPPORTED_MACRO_VALUE~;
}

<*
 The shortest C3 expression for `number` in `type`, which is `float` or `double`.
 @param [&in] type
*>
fn String float_expr(Type* type, double number) @local
{
	bool is_single = type.kind == TYPE_F32;
	if (number != number) return string::tformat("%s::nan", type);
	if (math::abs(number) == double::inf) return string::tformat("%s%s::inf", number < 0 ? "-" : "", type);
	String text;
	for (int digits = 1; digits <= 17; digits++)
	{
		text = string::tformat("%.*g", digits, number);
		double read = text.to_double() ?? double::nan;
		if (is_single ? (float)read == (float)number : read == number) break;
	}
	if (!text.contains(".") && !text.contains("e")) text = text.tconcat(".0");
	return string::tformat("%s%s", text, is_single ? "f" : "");
}

<*
 Whether every (, [ and { outside string and character literals is closed in order.
*>
fn bool has_balanced_brackets(String s) @local
{
	List{char} open;
	open.tinit();
	char quote;
	for (sz i = 0; i < s.len; i++)
	{
		char c = s[i];
		if (quote)
		{
			if (c == '\\') i++;
			if (c == quote) quote = 0;
			continue;
		}
		switch (c)
		{
			case '"':
			case '\'':
				quote = c;
			case '(': open.push(')');
			case '[': open.push(']');
			case '{': open.push('}');
			case ')':
			case ']':
			case '}':
				if (open.len() == 0 || open.pop()!! != c) return false;
		}
	}
	return open.len() == 0 && !quote;
}

<*
 Innermost node below parentheses, casts and compound literals.
 @param [&in] node
*>
fn ClangNode* core_expr(ClangNode* node) @local
{
	while (true)
	{
		switch (node.kind)
		{
			case "ParenExpr":
			case "ConstantExpr":
			case "ImplicitCastExpr":
			case "CStyleCastExpr":
			case "CompoundLiteralExpr":
				break;
			default:
				return node;
		}
		ClangNode*? child = node.first_inner();
		if (catch child) return node;
		node = child;
	}
}

<*
 C3 type of a constant's declaration: ZString for `char` string literals, otherwise the declared type without its
 top-level const.
 @param [&in] decl
 @param [&inout] tu
*>
fn String? macro_constant_type(Allocator allocator, ClangNode* decl, CTranslationUnit* tu) @local
{
	Type* c_type = tu.type_info(decl).desugared;
	bool is_literal = (core_expr(decl.first_inner()!).kind) == "StringLiteral";
	if (is_literal && c_type.inner && c_type.inner.name == "char") return "ZString";
	return string::format(allocator, "%s", macro_type(decl, tu)!);
}

<*
 A macro body that is a single numeric literal, respelled for C3: suffixes dropped, since the declared
 type carries them, and C octal turned into `0o`. Keeps hexadecimal flags readable.
*>
fn String? c3_number_literal(Allocator allocator, String body) @local
{
	String s = body;
	while (s.starts_with("(") && s.ends_with(")")) s = s[1..^2].trim();
	if (s.len == 0 || (!s[0].is_digit() && s[0] != '.')) return UNSUPPORTED_MACRO_VALUE~;
	foreach (i, c : s)
	{
		bool is_exponent_sign = (c == '+' || c == '-') && i > 0 && "eEpP".contains_char(s[i - 1]);
		if (!c.is_alnum() && c != '.' && !is_exponent_sign) return UNSUPPORTED_MACRO_VALUE~;
	}

	bool is_hex = s.starts_with("0x") || s.starts_with("0X");
	if (is_hex && (s.contains("p") || s.contains("P"))) return UNSUPPORTED_MACRO_VALUE~;
	bool is_float = !is_hex && (s.contains(".") || s.contains("e") || s.contains("E"));
	if (!is_float)
	{
		if (try msvc_suffix = s.index_of_char('i') ?? s.index_of_char('I')) s = s[:msvc_suffix];
	}
	String suffix = is_float && s[^1] | 0x20 == 'f' ? "f" : "";
	s = s.trim_right(is_float ? "fFlL" : "uUlL");
	if (!is_float && s.len > 1 && s[0] == '0' && s[1].is_digit()) return string::format(allocator, "0o%s", s[1..]);
	return string::format(allocator, "%s%s%s%s", s[0] == '.' ? "0" : "", s, s[^1] == '.' ? "0" : "", suffix);
}

<*
 Reads the target's type sizes from the macros clang predefines.
 @param preprocessed : "`clang -E -dD` output."
*>
fn void CTranslationUnit.read_target(&self, String preprocessed)
{
	bool is_windows;
	bool is_64_bit;
	bool has_list;
	foreach (line : preprocessed.tsplit("\n"))
	{
		if (!line.starts_with("#define _")) continue;
		String[] words = line.tsplit(" ", max: 3);
		if (words.len < 3) continue;
		switch (words[1])
		{
			case "__SIZEOF_INT__":         self.int_size = words[2].to_int() ?? self.int_size;
			case "__SIZEOF_DOUBLE__":      self.double_size = words[2].to_int() ?? self.double_size;
			case "__SIZE_TYPE__":          self.size_type = words[2];
			case "__PTRDIFF_TYPE__":       self.difference_type = words[2];
			case "__SIZEOF_LONG_DOUBLE__": self.has_wide_long_double = (words[2].to_int() ?? 8) > 8;
			case "__LDBL_MANT_DIG__":      self.has_quad_long_double = words[2] == "113";
			case "__aarch64__":            self.has_quad_vectors = true;
			case "__x86_64__":             self.has_quad_vectors = has_list = true;
			case "__APPLE__":              has_list = true;
			case "__LP64__":               is_64_bit = true;
			case "__riscv_xlen":           self.has_quad_vectors = words[2] == "64";
			case "__USER_LABEL_PREFIX__":  self.symbol_prefix = words[2];
			case "_WIN32":                 is_windows = true;
			case "_MSC_VER":               self.has_int_enums = true;
		}
	}
	if (is_windows) self.has_quad_vectors = false;
	self.lacks_va_list = is_64_bit && !is_windows && !has_list;
}

<*
 C3 type of a constant or of a cast in one. Types that are not declared or unnamed are unsupported, as are those C3
 can only store, and pointers to functions without a typedef.
 @param [&in] node
 @param [&inout] tu
*>
fn Type*? macro_type(ClangNode* node, CTranslationUnit* tu) @local
{
	CTypeInfo info = tu.type_info(node);
	Type* element = pointed_element(info.desugared);
	bool is_function = element.kind == TYPE_FUNCTION && info.type.kind == TYPE_NAMED;
	if (!is_function && (element.kind != TYPE_NAMED || is_unnamed_type(element))) return UNSUPPORTED_MACRO_VALUE~;
	String name = is_function ? info.type.name : element.name;
	if (is_fundamental_c_type(name) && !is_c3_type(tu.standard_type(name))) return UNSUPPORTED_MACRO_VALUE~;
	Type* type = tu.c3_type(info.type);
	if (!is_fundamental_c_type(name) && !tu.declared_types.contains(tu.declared_type(info.type.root().name))) return UNSUPPORTED_MACRO_VALUE~;
	return type;
}

<*
 C3 expression converting `value` to the type of `node`: a cast, unless it is a literal C3 converts by itself.
 @param [&in] node
 @param [&inout] tu
*>
fn String? converted_expr(ClangNode* node, String value, CTranslationUnit* tu) @local
{
	Type* c_type = tu.type_info(node).desugared;
	if (c_type.kind == TYPE_POINTER) return cast_expr(node, value, tu);
	Type* type = tu.c3_type(c_type);
	switch (type.kind)
	{
		case TYPE_NAMED:
			if (is_c3_type(type.name)) return value;
		case TYPE_BOOL:
			if (value == "true" || value == "false") return value;
		default:
			bool is_unsigned = type.kind >= TYPE_U8 && type.kind <= TYPE_U128;
			int128 limit = (int128)1 << min((sz)type.data.builtin.bytesize * 8 - (is_unsigned ? 0 : 1), 126);
			int128? number = value.to_int128();
			if (try number && number < limit && number >= (is_unsigned ? 0 : -limit)) return value;
	}
	return cast_expr(node, value, tu);
}

<*
 C3 cast of `value` to the type of `node`. An enum takes only its ordinals, and a pointer an integer through `uptr`.
 @param [&in] node
 @param [&inout] tu
*>
fn String? cast_expr(ClangNode* node, String value, CTranslationUnit* tu) @local
{
	Type* type = macro_type(node, tu)!;
	if (tu.type_info(node).desugared.kind == TYPE_POINTER)
	{
		switch (value)
		{
			case "0":
				return "null";
			case "-1":
				return string::tformat("(%s)uptr::max", type);
		}
		return string::tformat("(%s)(uptr)(%s)", type, value);
	}
	foreach (&e : tu.enums)
	{
		if (e.c3_name != type.name || e.is_constdef) continue;
		sz ordinal = value.to_int() ?? UNSUPPORTED_MACRO_VALUE~!;
		if (ordinal < 0 || ordinal >= e.variants.len()) return UNSUPPORTED_MACRO_VALUE~;
	}
	return string::tformat("(%s)(%s)", type, value);
}

<*
 Respells a C string literal for C3, which lacks octal escapes: `\ooo` becomes `\xHH`, except a lone `\0`.
*>
fn String c3_string_literal(Allocator allocator, String literal) @local
{
	DString out;
	out.init(allocator);
	for (sz i = 0; i < literal.len; i++)
	{
		if (literal[i] != '\\' || i + 1 == literal.len)
		{
			out.append_char(literal[i]);
			continue;
		}
		sz digits;
		int code;
		while (digits < 3 && i + 1 + digits < literal.len && literal[i + 1 + digits].is_odigit())
		{
			code = code * 8 + literal[i + 1 + digits] - '0';
			digits++;
		}
		switch
		{
			case digits == 0: out.append(literal[i:2]);
			case digits == 1 && code == 0: out.append("\\0");
			default: out.appendf("\\x%02x", code);
		}
		i += digits == 0 ? 1 : digits;
	}
	return out.str_view();
}
