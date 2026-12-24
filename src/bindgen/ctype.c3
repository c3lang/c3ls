module lsp::bindgen;
import std, analyzer;

const String CONST_PREFIX @local = "const ";

<*
 A C type as declared, and with its outer typedefs resolved.
*>
struct CTypeInfo
{
	Type* type;
	Type* desugared;
	bool is_restrict;
	<* Whether an object of the type, or each element of an array, can't be changed. *>
	bool is_const;
}

<*
 Reads a C type as clang spells it, building a `Type` whose named types are the C ones.
*>
struct CTypeReader @local
{
	Lookup* types;
	String text;
	sz pos;
	<* Whether what was read last is `const`. *>
	bool is_const;
}

<*
 The type `text` spells. A `const` named type is a type of its own, told apart by its qualified name.
*>
fn Type* read_c_type(Lookup* types, String text)
{
	CTypeReader reader = { .types = types, .text = text };
	return reader.read_type();
}

fn Type* CTypeReader.read_type(&self) => self.read_declarator(self.read_specifiers());

<*
 Next character that is not a space, or 0 at the end.
*>
fn char CTypeReader.peek(&self)
{
	while (self.pos < self.text.len && self.text[self.pos].is_space()) self.pos++;
	return self.pos < self.text.len ? self.text[self.pos] : 0;
}

<*
 Text up to and including the bracket closing the one at the current position.
*>
fn String CTypeReader.read_group(&self)
{
	sz start = self.pos;
	int depth;
	while (self.pos < self.text.len)
	{
		switch (self.text[self.pos++])
		{
			case '(':
			case '[':
			case '<':
				depth++;
			case ')':
			case ']':
			case '>':
				if (--depth == 0) return self.text[start..self.pos - 1];
		}
	}
	return self.text[start..];
}

<*
 The name at the current position, with any C++ scope and template arguments; empty when there is none.
*>
fn String CTypeReader.read_word(&self)
{
	self.peek();
	sz start = self.pos;
	while (self.pos < self.text.len)
	{
		char character = self.text[self.pos];
		if (character == '<' || (character == '(' && self.text[start:self.pos - start].ends_with("::")))
		{
			self.read_group();
			continue;
		}
		if (!lexer::is_ident(character) && character != ':') break;
		self.pos++;
	}
	return self.text[start:self.pos - start];
}

fn Type* CTypeReader.read_specifiers(&self)
{
	List{String} words;
	words.tinit();
	self.is_const = false;
	bool is_complex;
	sz vector_len;
	Type* nested;
	while (true)
	{
		self.peek();
		if (self.text[self.pos..].starts_with("(unnamed") || self.text[self.pos..].starts_with("(anonymous"))
		{
			words.push(self.read_group());
			continue;
		}
		String word = self.read_word();
		switch (word)
		{
			case "":
				break;
			case "const":
				self.is_const = true;
				continue;
			case "_Complex":
				is_complex = true;
				continue;
			case "__attribute__":
				self.peek();
				vector_len = vector_length(self.read_group()) ?? vector_len;
				continue;
			case "_Atomic":
			case "typeof":
			case "typeof_unqual":
				if (self.peek() != '(') continue;
				CTypeReader reader = { .types = self.types, .text = self.read_group()[1..^2] };
				nested = reader.read_type();
				self.is_const |= reader.is_const;
				continue;
			default:
				if (word == "_BitInt") word = word.tconcat(self.read_group());
				if (!is_type_qualifier(word)) words.push(word);
				continue;
		}
		break;
	}
	if (nested) return self.is_const && nested.kind == TYPE_NAMED ? self.types.named(CONST_PREFIX.tconcat(nested.name), nested.name) : nested;

	String name = is_complex && !words.len() ? "double" : c_type_name(words.array_view());
	Type* type = self.types.named(self.is_const ? CONST_PREFIX.tconcat(name) : name, name);
	if (is_complex) type = self.types.array_of(type, "2");
	if (vector_len > 0) type = self.types.vector_of(type, string::tformat("%d", vector_len));
	return type;
}

fn bool is_type_qualifier(String word) @local
{
	switch (word)
	{
		case "volatile":
		case "restrict":
		case "__volatile":
		case "__volatile__":
		case "__restrict":
		case "__restrict__":
		case "__unaligned":
		case "_Nonnull":
		case "_Nullable":
		case "_Null_unspecified":
			return true;
		default:
			return false;
	}
}

<*
 Name of a type from its specifiers: `struct tag`, a standard type such as `unsigned int`, or a typedef.
*>
fn String c_type_name(String[] words) @local
{
	if (words.len == 0) return "void";
	foreach (idx, word : words)
	{
		if ((word == "struct" || word == "union" || word == "enum") && idx + 1 < words.len)
		{
			return string::tformat("%s %s", word, words[idx + 1]);
		}
	}
	for (sz idx = 0; idx < words.len; idx++)
	{
		String name = string::tjoin(words[idx..], " ");
		if (is_fundamental_c_type(name)) return name;
	}
	return words[^1];
}

<*
 Length of the SIMD vector an `__attribute__` argument declares. Clang lays out N elements as the next power
 of two, as OpenCL's `cl_float3` does with `cl_float4`, so the length is rounded up to match C3's @simd vectors.
*>
fn sz? vector_length(String attribute) @local
{
	sz start = attribute.index_of("vector_size__(") ?? attribute.index_of("vector_type(")!;
	String argument = attribute[start..];
	int count = leading_number(argument[argument.index_of_char('(')! + 1..])!;
	if (count < 1) return NOT_FOUND~;
	return math::next_power_of_2(count);
}

<*
 The type a declarator without a name makes of `type`: `(*[5])[3]` makes `int` an array of five pointers to
 arrays of three.
*>
fn Type* CTypeReader.read_declarator(&self, Type* type)
{
	while (true)
	{
		switch (self.peek())
		{
			case '*':
			case '&':
				type = self.types.pointer_to(type);
				self.is_const = false;
				self.pos++;
				continue;
			case '(':
				break;
			default:
				String word = self.read_word();
				if (!word.len) break;
				if (word == "const") self.is_const = true;
				if (word == "__attribute__" && self.peek() == '(') self.read_group();
				continue;
		}
		break;
	}
	if (self.peek() != '(') return self.read_suffixes(type);

	sz open = self.pos++;
	char first = self.peek();
	self.pos = open;
	if (first != '*' && first != '&' && first != '^') return self.read_suffixes(type);

	self.read_group();
	type = self.read_suffixes(type);
	sz end = self.pos;
	defer self.pos = end;
	self.pos = open + 1;
	if (first == '^')
	{
		self.pos++;
		type = self.types.pointer_to(self.types.named("void", "void"));
	}
	return self.read_declarator(type);
}

<*
 The type array dimensions or a parameter list make of `type`.
*>
fn Type* CTypeReader.read_suffixes(&self, Type* type)
{
	switch (self.peek())
	{
		case '[':
			String length = self.read_group()[1..^2].trim();
			return self.types.array_of(self.read_suffixes(type), length);
		case '(':
			self.pos++;
		default:
			return type;
	}

	List{Type*} params;
	params.tinit();
	bool is_variadic;
	while (true)
	{
		switch (self.peek())
		{
			case 0:
			case ')':
				break;
			case '.':
				is_variadic = true;
				self.pos++;
				continue;
			case ',':
				self.pos++;
				continue;
			default:
				sz start = self.pos;
				Type* base = self.read_specifiers();
				Type* param = self.read_declarator(base);
				if (param.name != "void") params.push(param);
				if (self.pos == start) self.pos++;
				continue;
		}
		break;
	}
	self.pos++;
	return self.types.function(type, params.array_view(), is_variadic);
}

<*
 The name of a C type without its `struct`, `union` or `enum`.
*>
fn String strip_tag_keyword(String c_name)
{
	foreach (String keyword : { "struct ", "union ", "enum " })
	{
		if (c_name.starts_with(keyword)) return c_name[keyword.len..];
	}
	return c_name;
}

<*
 @param [&in] c_type
*>
fn bool is_unnamed_type(Type* c_type) => c_type.kind == TYPE_NAMED && is_anonymous_tag_name(c_type.name);

<*
 Whether `type` is declared `const` itself; a typedef can also name a `const` type.
 @param [&in] type
*>
fn bool is_const_type(Type* type) @local => type.qname.starts_with(CONST_PREFIX);

<*
 Adds the unnamed records and enums that `type` is made of to `found`, in the order C declares them.
 @param [&in] type
*>
fn void collect_unnamed_types(Type* type, List{Type*}* found)
{
	type = type.root();
	if (is_unnamed_type(type)) found.push(type);
	if (type.kind != TYPE_FUNCTION) return;
	collect_unnamed_types(type.inner, found);
	foreach (param : type.args) collect_unnamed_types(param, found);
}

<*
 The innermost element of an array, or `type` itself.
 @param [&in] type
*>
fn Type* element_type(Type* type)
{
	while (type.kind == TYPE_ARRAY) type = type.inner;
	return type;
}

<*
 What `type` is made of below its pointers and arrays.
 @param [&in] type
*>
fn Type* pointed_element(Type* type)
{
	while (type.kind == TYPE_POINTER || type.kind == TYPE_ARRAY) type = type.inner;
	return type;
}

fn Type* CTranslationUnit.named_type(&self, String name)
{
	return lookup::get_type_by_name(&self.types, name) ?? self.types.named(name, name);
}

fn Type* CTranslationUnit.void_pointer(&self) => self.types.pointer_to(self.named_type("void"));

<*
 The type of a clang AST node.
 @param [&in] node
*>
fn CTypeInfo CTranslationUnit.type_info(&self, ClangNode* node)
{
	String spelled = node.type.qualType.len ? node.type.qualType : "void*";
	String desugared = node.type.desugaredQualType.len ? node.type.desugaredQualType : spelled;
	CTypeReader reader = { .types = &self.types, .text = desugared };
	Type* type = read_c_type(&self.types, spelled);
	Type* standard = reader.read_type();
	Type* aliased = self.resolved(type);
	return {
		.type = type,
		.desugared = self.names_unnamed_type(aliased.name) ? aliased : standard,
		.is_const = reader.is_const,
		.is_restrict = spelled.contains("restrict")
	};
}

<*
 `type`, or a pointer to it when it is `void`, which no variable can have.
 @param [&inout] type
*>
fn Type* CTranslationUnit.object_type(&self, Type* type) => type.kind == TYPE_VOID ? self.types.pointer_to(type) : type;

<*
 The type `type` names when it is a typedef, otherwise `type`.
 @param [&in] type
*>
fn Type* CTranslationUnit.resolved(&self, Type* type) => self.c_typedefs.get(type.name) ?? type;

<*
 Whether `c_type` is an array, or a typedef of one, with an unknown or zero dimension.
 @param [&in] c_type
*>
fn bool CTranslationUnit.is_sizeless_array(&self, Type* c_type)
{
	Type* type = self.resolved(c_type);
	return type.kind == TYPE_ARRAY && (type.len == "" || type.len == "0" || self.is_sizeless_array(type.inner));
}

<*
 C3 type of `c_type`. An array of unknown or zero length is a flexible member in a field and its first
 element elsewhere.
 @param [&in] c_type
 @param name : "What to name function types in it after; they are `void*` if empty."
*>
fn Type* CTranslationUnit.c3_type(&self, Type* c_type, bool is_field = false, String name = "")
{
	if (is_field && self.is_sizeless_array(c_type))
	{
		return self.types.array_of(self.object_type(self.c3_type(self.resolved(c_type).inner, name: name)), "*");
	}
	Type* inner = c_type.inner;
	switch (c_type.kind)
	{
		case TYPE_FUNCTION:
			return name.len ? self.function_alias(c_type, name) : self.void_pointer();
		case TYPE_ARRAY:
			Type* element = self.object_type(self.c3_type(inner, name: name));
			return self.is_sizeless_array(c_type) ? element : self.types.array_of(element, c_type.len);
		case TYPE_VECTOR:
			return self.simd_type(self.c3_type(inner), c_type.len);
		case TYPE_POINTER:
			Type* pointee = self.c3_type(inner, name: name);
			if (pointee.name == "CVaListData") return self.named_type("CVaList");
			// C3 function types are already pointers.
			Type* target = self.resolved(inner);
			if (target.kind == TYPE_FUNCTION) return pointee;
			if (target.name == "char" && (is_const_type(inner) || is_const_type(target))) return self.named_type("ZString");
			return self.types.pointer_to(pointee);
		default:
			return self.c3_named_type(c_type.name);
	}
}

<*
 C3 type of the standard C type `c_name` on the target; empty if it is not one.
*>
fn String CTranslationUnit.standard_type(&self, String c_name)
{
	switch (c_name)
	{
		case "int":
		case "signed int":
			if (self.int_size == 2) return "short";
		case "unsigned":
		case "unsigned int":
			if (self.int_size == 2) return "ushort";
		case "long double":
			if (self.has_wide_long_double) return "CLongDouble";
			if (self.double_size == 4) return "float";
		case "double":
			if (self.double_size == 4) return "float";
		// Clang 22 and later name the types of `sizeof` and pointer differences.
		case "__size_t":
			return self.standard_type(self.size_type);
		case "__signed_size_t":
		case "__ptrdiff_t":
			return self.standard_type(self.difference_type);
	}
	return map_c_standard_type(c_name);
}

fn Type* CTranslationUnit.c3_named_type(&self, String c_name)
{
	if (try known = self.unnamed_types.get(c_name)) return known;
	if (is_anonymous_tag_name(c_name)) return self.named_type(c_name.starts_with("enum ") ? self.standard_type("int") : "void");
	String name = strip_tag_keyword(c_name);
	// The only standard type with a tag is the struct that `va_list` is made of.
	String standard = name.len == c_name.len || name == "__va_list_tag" ? self.standard_type(name) : "";
	if (standard == "CVaList")
	{
		// On x86-64 System V, a `va_list` is an array, and `CVaList` the pointer it decays to.
		Type* declared = self.c_typedefs.get(name) ?? self.types.named(name, name);
		if (declared.kind == TYPE_ARRAY || (self.lacks_va_list && declared.kind == TYPE_POINTER)) return self.c3_type(declared);
	}
	if (standard.len > 0)
	{
		Type* type = self.named_type(standard);
		bool is_missing_va_list = standard == "CVaList" && self.lacks_va_list;
		if ((is_missing_va_list || !is_c3_type(standard)) && !self.is_stored_type(type))
		{
			bool is_quad = standard == "CFloat128" || (standard == "CLongDouble" && self.has_quad_long_double);
			bool is_vector = is_quad && self.has_quad_vectors;
			self.stored_types.push({
				.c_name = name,
				.c3_name = type.name,
				.is_vector = is_vector,
				.is_passable = is_vector || is_missing_va_list
			});
		}
		return type;
	}

	Type* declared = self.declared_type(c_name);
	self.referenced_types.add(declared);
	return self.named_type(self.c3_type_name(tmem, declared));
}

<*
 @param [&in] type
*>
fn bool CTranslationUnit.is_stored_type(&self, Type* type)
{
	foreach (&stored : self.stored_types) if (stored.c3_name == type.name) return true;
	return false;
}

<*
 Whether C3 can't pass a value of `type` as C does: it is, or holds, one of `stored_types`, or has no body.
 @param [&in] type
*>
fn bool CTranslationUnit.is_unpassable(&self, Type* type)
{
	while (type.kind == TYPE_ARRAY || type.kind == TYPE_VECTOR) type = type.inner;
	if (type.kind != TYPE_NAMED || (is_c3_type(type.name) && !self.is_stored_type(type))) return false;
	if (try known = self.unpassable_types.get(type.name)) return known;
	bool is_unpassable = self.holds_unpassable(type.name);
	self.unpassable_types.set(type.name, is_unpassable);
	return is_unpassable;
}

fn bool CTranslationUnit.holds_unpassable(&self, String c3_name)
{
	foreach (&stored : self.stored_types) if (stored.c3_name == c3_name) return !stored.is_passable;
	foreach (&td : self.typedefs)
	{
		if (td.c3_name == c3_name) return self.is_oversized_vector(td.type) || self.is_unpassable(td.type);
	}
	foreach (&e : self.enums) if (e.c3_name == c3_name) return false;
	foreach (&st : self.structs)
	{
		if (st.c3_name != c3_name) continue;
		foreach (f : st.fields) if (self.is_unpassable(f.type)) return true;
		return st.is_opaque;
	}
	return true;
}

<*
 The C3 `fn` type of a C function type, whose own function types are named after `name`.
 @param [&in] function
*>
fn Type* CTranslationUnit.c3_function_type(&self, Type* function, String name)
{
	List{Type*} params;
	params.tinit();
	foreach (i, param : function.args) params.push(self.object_type(self.c3_type(param, name: string::tformat("%s_arg%d", name, i))));
	return self.types.function(self.c3_type(function.inner, name: name.tconcat("_return")), params.array_view(), function.variadic);
}

<*
 The alias of a C function type, which C3 needs a name for: `<name>_fn`.
 @param [&in] function
*>
fn Type* CTranslationUnit.function_alias(&self, Type* function, String name)
{
	Type* alias_type = self.named_type(self.claim_type_name(tmem, name.tconcat("_fn"), function));
	if (self.has_type_name(alias_type.name)) return alias_type;
	Type* type = self.c3_function_type(function, name);
	self.typedefs.push({ .c_name = alias_type.name, .c3_name = alias_type.name, .type = type });
	return alias_type;
}
