module lsp::bindgen;
import std, analyzer;

const sz MAX_MODULE_NAME_LEN = 31;
const sz MAX_IDENTIFIER_LEN = 127;

<*
 Configuration options passed to the bindgen generator.
*>
struct BindgenOptions
{
	String header_path;
	String output_path;
	String module_name;
	String type_prefix;
	String strip_func_prefix;
	String clang_path;
	String target;
	String vfs_overlay;
	bool has_windows_kit;
	String[] include_dirs;
	<* Guessed directories, searched after the system ones so that they never hide a header. *>
	String[] fallback_include_dirs;
	String[] defines;
}

<*
 Size and alignment of a type, in bytes.
*>
struct TypeLayout
{
	sz size;
	sz alignment;
}

<*
 Parameter in a C function declaration.
*>
struct CParam
{
	String name;
	Type* type;
	bool is_noalias;
}

<*
 Function declaration model.
*>
struct CFunction
{
	<* The name the linker knows it by. *>
	String symbol;
	String c3_name;
	Type* ret_type;
	List{CParam} params;
	bool is_variadic;
}

<*
 Field in a struct or union.
*>
struct CField
{
	String c_name;
	String c3_name;
	Type* type;
	int bit_width;
	<* Bitfields: bits from the start of the record. *>
	sz bit_offset;
	<* Bytes from the start of the record. For the first of adjacent bitfields, where their bitstruct starts. *>
	sz offset;
	<* For the first of adjacent bitfields, the type of their bitstruct; null if it would be empty. *>
	Type* bitstruct_type;
	<* The `@align` it needs to be where C has it; 0 for none. *>
	sz alignment;
}

<*
 A C type without a C3 one.
*>
struct CStoredType
{
	String c_name;
	String c3_name;
	<* Whether C passes it by value as C3 does a vector of its size. *>
	bool is_vector;
	<* Whether C passes it by value as C3 does its declaration. *>
	bool is_passable;
}

<*
 Struct, union, or bitstruct definition.
*>
struct CStruct
{
	<* What C declares it as. *>
	Type* declared;
	String c3_name;
	bool is_union;
	bool is_opaque;
	<* Whether clang gave its size and the offsets of its fields. *>
	bool has_layout;
	TypeLayout layout;
	<* What it needs to have the layout of C: `@packed`, and an `@align` or 0 for none. *>
	bool is_packed;
	sz alignment;
	<* C expression of an object of this record, naming its fields in clang probes; empty if unnameable. *>
	String c_object;
	List{CField} fields;
}

<*
 Variant inside an enum or constdef.
*>
struct CEnumVariant
{
	String c_name;
	String c3_name;
	int128 value;
}

<*
 Enum or constdef declaration.
*>
struct CEnum
{
	<* What C declares it as; null for an enum without any name. *>
	Type* declared;
	String c3_name;
	bool is_constdef;
	bool is_inline;
	Type* backing_type;
	List{CEnumVariant} variants;
}

<*
 Typedef or alias declaration.
*>
struct CTypedef
{
	String c_name;
	String c3_name;
	Type* type;
	bool is_simd;
}

<*
 Constant of a macro, a variable or an unnamed enum.
*>
struct CConstant
{
	String c_name;
	String name;
	String value;
	String c3_type;
}

<*
 Global variable declaration.
*>
struct CVariable
{
	<* The name the linker knows it by. *>
	String symbol;
	String c3_name;
	Type* type;
	bool is_thread_local;
}

<*
 Complete parsed translation unit containing all extracted C symbols.
*>
struct CTranslationUnit
{
	List{CConstant} constants;
	List{CTypedef} typedefs;
	List{CEnum} enums;
	List{CStruct} structs;
	List{CVariable} variables;
	List{CFunction} functions;
	<* The C type that each C3 type name was given to. *>
	HashMap{String, Type*} name_owners;
	Lookup types;
	<* What every typedef of the translation unit names, by C name. *>
	HashMap{String, Type*} c_typedefs;
	<* C3 types given to unnamed records, by clang's spelling. *>
	HashMap{String, Type*} unnamed_types;
	<* The tags of every named record and enum of the translation unit. *>
	HashSet{String} tags;
	<* The types of `declared_type` that are declared in C3. *>
	HashSet{Type*} declared_types;
	<* Clang's declarations of the `static const` variables. *>
	List{ClangNode*} static_constants;
	<* The types of `declared_type` the mapped types refer to, in order of first use. *>
	OrderedSet{Type*} referenced_types;
	String type_prefix;
	<* What the target puts before every C name to get its symbol. *>
	String symbol_prefix;
	sz int_size;
	sz double_size;
	<* The C types of `sizeof` and of a pointer difference on the target. *>
	String size_type;
	String difference_type;
	<* Whether a C `long double` is larger than any C3 float. *>
	bool has_wide_long_double;
	<* Whether a C `long double` is a 128-bit IEEE float. *>
	bool has_quad_long_double;
	<* Whether C passes 128-bit IEEE floats by value as C3 does a vector of 16 bytes. *>
	bool has_quad_vectors;
	<* Whether C3 has no `CVaList` for the target. *>
	bool lacks_va_list;
	<* C types that C3 has none for and that are declared as their bytes. *>
	List{CStoredType} stored_types;
	<* The answers of `is_unpassable`, by C3 name. *>
	HashMap{String, bool} unpassable_types;
	<* Layouts of C3 types on the target, by name. *>
	HashMap{String, TypeLayout} type_layouts;
	<* Whether enums are always `int`, as for MSVC. *>
	bool has_int_enums;
}

macro bool @is_container($Type) @local
{
	return $Type::is_generic(List) ||| $Type::is_generic(HashMap) ||| $Type::is_generic(HashSet) ||| $Type::is_generic(OrderedSet);
}

<*
 Initializes every collection member of `*self`.
*>
macro void @init_containers(self, Allocator allocator)
{
	$foreach $m : $Typeof(*self)::members:
		$if @is_container($m.type):
			self.$m.init(allocator);
		$endif
	$endforeach
}

<*
 Frees every collection member of `*self`.
*>
macro void @free_containers(self)
{
	$foreach $m : $Typeof(*self)::members:
		$if @is_container($m.type):
			self.$m.free();
		$endif
	$endforeach
}

fn void CTranslationUnit.init(&self, Allocator allocator)
{
	@init_containers(self, allocator);
	self.types.init(allocator, { .os = os::current(), .arch = arch::current() });
	self.int_size = 4;
	self.double_size = 8;
	self.size_type = "unsigned long";
	self.difference_type = "long";
	foreach (type : TARGET_TYPES) self.type_layouts.set(type.c3_name, type.layout);
}

fn void CTranslationUnit.free(&self)
{
	@free_containers(self);
	self.types.free();
}

<*
 Adds the C3 names of the declared types to `names`.
*>
fn void CTranslationUnit.add_type_names(&self, HashSet{String}* names, bool typedefs = true)
{
	foreach (&stored : self.stored_types) names.add(stored.c3_name);
	foreach (&st : self.structs) names.add(st.c3_name);
	foreach (&e : self.enums) names.add(e.c3_name);
	if (typedefs) foreach (&td : self.typedefs) names.add(td.c3_name);
}

<*
 The shared SIMD typedef for `length` elements of type `element`, registering it on first use.
*>
fn Type* CTranslationUnit.simd_type(&self, Type* element, String length)
{
	String element_name = capitalize_ascii(tmem, string::tformat("%s", element));
	String name = self.c3_type_name(tmem, self.unnamed_type(string::tformat("Simd%sx%s", element_name, length)));
	Type* type = self.named_type(name);
	if (!self.has_type_name(name))
	{
		self.typedefs.push({
			.c_name = type.name,
			.c3_name = type.name,
			.type = self.types.vector_of(element, length),
			.is_simd = true
		});
	}
	return type;
}

fn bool CTranslationUnit.has_type_name(&self, String c3_name)
{
	foreach (&st : self.structs) if (st.c3_name == c3_name) return true;
	foreach (&e : self.enums) if (e.c3_name == c3_name) return true;
	foreach (&td : self.typedefs) if (td.c3_name == c3_name) return true;
	return false;
}

<*
 Capitalizes the first ASCII character of an identifier if it is lowercase.
*>
fn String capitalize_ascii(Allocator allocator, String name)
{
	if (name.len == 0 || !name[0].is_lower()) return name;
	String capitalized = name.copy(allocator);
	capitalized[0] = name[0].to_upper();
	return capitalized;
}

<*
 `name`, cut to what C3 allows, with a number after it if it is in `seen`, which it is added to.
 @param [&inout] seen
*>
fn String deduplicate_name(HashSet{String}* seen, String name, Allocator allocator)
{
	String base = name[:min(name.len, MAX_IDENTIFIER_LEN)];
	if (seen.add(base)) return base;
	for (int counter = 2;; counter++)
	{
		String suffix = string::tformat("_%d", counter);
		String unique_name = string::tformat("%s%s", base[:min(base.len, MAX_IDENTIFIER_LEN - suffix.len)], suffix);
		if (seen.add(unique_name)) return unique_name.copy(allocator);
	}
}

<*
 Normalizes a raw string into a valid C3 module identifier.
 Enforces lowercase alphanumeric, no hyphens, and keyword safety.
*>
fn String sanitize_module_name(Allocator allocator, String raw_name)
{
	if (raw_name.len == 0)
	{
		return "c_lib";
	}

	DString sb;
	sb.init(allocator);

	bool last_was_underscore = false;
	for (sz i = 0; i < raw_name.len; i++)
	{
		char c = raw_name[i];
		if (c.is_alnum())
		{
			sb.append_char(c.to_lower());
			last_was_underscore = false;
			continue;
		}

		if (c == ':' && i + 1 < raw_name.len && raw_name[i + 1] == ':')
		{
			sb.append("::");
			i++;
			last_was_underscore = true;
			continue;
		}

		if (!last_was_underscore && sb.len() > 0)
		{
			sb.append_char('_');
			last_was_underscore = true;
		}
	}

	String s = sb.str_view().trim("_");

	if (s.len == 0)
	{
		return "c_lib";
	}

	if (s[0].is_digit())
	{
		s = string::format(allocator, "c_%s", s);
	}

	if (is_c3_keyword(s) || constants::is_primitive(s))
	{
		s = string::format(allocator, "c_%s", s);
	}

	if (s.len > MAX_MODULE_NAME_LEN)
	{
		s = s[:MAX_MODULE_NAME_LEN].trim_right("_");
	}

	return s.copy(allocator);
}

<*
 A valid C3 name for the function, variable or member `name`: its words in lowercase, separated by `_`.
*>
fn String to_snake_case(Allocator allocator, String name)
{
	return name.len ? sanitize_identifier(allocator, split_words(name)) : "";
}

<*
 The words of `name` in lowercase, separated by `_`. A dimension stays with its word: `draw_line3d`.
*>
fn String split_words(String name) @local
{
	DString words;
	words.tinit();
	foreach (i, c : name)
	{
		if (c.is_upper() && i > 0)
		{
			char previous = name[i - 1];
			bool next_is_lower = i + 1 < name.len && name[i + 1].is_lower();
			bool is_dimension = c == 'D' && previous.is_digit();
			if (previous.is_lower() || (next_is_lower && previous.is_alnum() && !is_dimension)) words.append_char('_');
		}
		words.append_char(c.is_alnum() ? c.to_lower() : '_');
	}
	return words.str_view();
}


<*
 Checks if an identifier collides with a C3 reserved keyword.
*>
fn bool is_c3_keyword(String s) => constants::is_keyword(s);

<*
 `name` with `_` for the characters C allows in names and C3 does not, such as `$` and `é`.
*>
fn String c3_name_characters(String name) @local
{
	char[] characters = name.tcopy();
	foreach (&c : characters) if (!c.is_alnum()) *c = '_';
	return (String)characters;
}

fn bool is_c3_constant_name(String name)
{
	if (name.len == 0 || !name[0].is_upper()) return false;
	foreach (c : name)
	{
		if (!c.is_upper() && !c.is_digit() && c != '_') return false;
	}
	return true;
}

<*
 A valid C3 constant name for `name`, whose words are separated unless it is one already.
*>
fn String c3_constant_name(Allocator allocator, String name)
{
	name = is_c3_constant_name(name) ? name : split_words(name);
	String letters = name.trim_left("_");
	if (!letters.len) return "_UNUSED";
	if (letters[0].is_digit()) name = string::tformat("_V%s", letters);
	return name.to_upper_copy(allocator);
}

<*
 Sanitizes variable, parameter, or field names to prevent C3 syntax clashes.
 Prevents collision with keywords, primitives, and standard types.
 Guarantees variable names contain at least one valid identifier character after '_'.
*>
fn String sanitize_identifier(Allocator allocator, String name)
{
	if (name.len == 0)
	{
		return "arg";
	}
	String s = name;
	if (s.len > MAX_IDENTIFIER_LEN)
	{
		s = s[:MAX_IDENTIFIER_LEN];
	}

	String trimmed_lead = s.trim_left("_");
	if (trimmed_lead.len == 0)
	{
		return "_unused";
	}
	if (trimmed_lead[0].is_digit())
	{
		s = string::format(allocator, "_v%s", trimmed_lead);
	}

	if (is_c3_keyword(s) || constants::is_primitive(s) || is_c3_type(s) || s == "main")
	{
		s = string::format(allocator, "%s_", s);
	}
	if (s.len > MAX_IDENTIFIER_LEN)
	{
		s = s[:MAX_IDENTIFIER_LEN];
	}
	return s.copy(allocator);
}

<*
 Checks if an identifier is a built-in or std::core::cinterop C3 type.
*>
fn bool is_c3_type(String s)
{
	if (constants::is_primitive(s))
	{
		return true;
	}

	const String[*] CINTEROP_TYPES = {
		"CChar", "CSChar", "CUChar", "CShort", "CUShort", "CInt", "CUInt",
		"CLong", "CULong", "CLongLong", "CULongLong", "CBool", "CVaList", "CVaListData",
		"String", "ZString"
	};
	foreach (t : CINTEROP_TYPES)
	{
		if (s == t)
		{
			return true;
		}
	}
	return false;
}

<*
 Maps standard C primitives, stdint.h, stddef.h, and sys/types.h to C3 equivalents.
 Returns empty string if the type is not a standard C type.
*>
fn String map_c_standard_type(String s)
{
	switch (s)
	{
		case "void":                   return "void";
		case "_Bool":
		case "bool":                   return "bool";
		case "char":                   return "char";
		case "signed char":            return "ichar";
		case "unsigned char":          return "char";
		case "short":
		case "signed short":
		case "short int":
		case "signed short int":       return "short";
		case "unsigned short":
		case "unsigned short int":     return "ushort";
		case "int":
		case "signed int":             return "int";
		case "unsigned int":
		case "unsigned":               return "uint";
		case "long":
		case "signed long":
		case "long int":
		case "signed long int":        return "CLong";
		case "unsigned long":
		case "unsigned long int":
		case "long unsigned int":      return "CULong";
		case "long long":
		case "signed long long":
		case "long long int":
		case "signed long long int":   return "long";
		case "unsigned long long":
		case "unsigned long long int":
		case "long long unsigned int": return "ulong";
		case "float":                  return "float";
		case "double":
		case "long double":            return "double";

		case "_Imaginary float":
		case "float _Imaginary":       return "float";

		case "_Imaginary double":
		case "double _Imaginary":
		case "_Imaginary long double":
		case "long double _Imaginary": return "double";

		// stdint.h
		case "int8_t":                 return "ichar";
		case "uint8_t":                return "char";
		case "int16_t":                return "short";
		case "uint16_t":               return "ushort";
		case "int32_t":                return "int";
		case "uint32_t":               return "uint";
		case "int64_t":                return "long";
		case "uint64_t":               return "ulong";
		case "int128_t":
		case "__int128":
		case "__int128_t":             return "int128";
		case "uint128_t":
		case "unsigned __int128":
		case "__uint128_t":            return "uint128";
		case "intptr_t":               return "iptr";
		case "uintptr_t":              return "uptr";
		case "intmax_t":               return "long";
		case "uintmax_t":              return "ulong";

		// stddef.h & sys/types.h
		case "size_t":
		case "__size_t":               return "usz";
		case "ssize_t":
		case "__ssize_t":
		case "__signed_size_t":
		case "__ptrdiff_t":
		case "ptrdiff_t":              return "sz";
		case "u_int8_t":               return "char";
		case "u_int16_t":              return "ushort";
		case "u_int32_t":              return "uint";
		case "u_int64_t":              return "ulong";

		// stdarg.h
		case "__va_list_tag":          return "CVaListData";
		case "va_list":
		case "__builtin_va_list":      return "CVaList";

		case "_Float16":
		case "__fp16":                 return "float16";
		case "__bf16":                 return "bfloat";
		case "__float128":             return "CFloat128";
		case "__ibm128":               return "CIbm128";

		default:
			if (s.starts_with("_BitInt(")) return string::tformat("CBitInt%s", s["_BitInt(".len..^2]);
			if (s.starts_with("unsigned _BitInt(")) return string::tformat("CUBitInt%s", s["unsigned _BitInt(".len..^2]);
			return "";
	}
}

<*
 Checks if a type name is a fundamental C primitive keyword or standard typedef.
*>
fn bool is_fundamental_c_type(String s) => map_c_standard_type(s).len > 0;

fn int? leading_number(String text)
{
	sz len;
	while (len < text.len && text[len].is_digit()) len++;
	return text[:len].to_int();
}

fn bool has_lower(String text) @local
{
	foreach (c : text) if (c.is_lower()) return true;
	return false;
}

<*
 Lowercases each '_'-separated segment that has no lowercase letter, keeping camel-case segments intact.
*>
fn String lower_all_caps_segments(String s) @local
{
	String out = s.tcopy();
	foreach (segment : out.tsplit("_"))
	{
		if (!has_lower(segment)) segment.convert_to_lower();
	}
	return out;
}

<*
 Index just past the last '/' or '\' of a header path, 0 when it has none. Header paths mix both
 separators on every host, so the host's Path rules do not apply.
*>
fn sz header_name_start(String path) @local
{
	sz start;
	foreach (i, c : path)
	{
		if (c == '/' || c == '\\') start = i + 1;
	}
	return start;
}

<*
 Directory part of a header path without its trailing separator: "." when there is none, the root separator for root files.
*>
fn String header_dirname(String path) @private
{
	sz start = header_name_start(path);
	if (start == 0) return ".";
	return path[:start == 1 ? 1 : start - 1];
}

<*
 For maps by type: a type is only made once, so its address tells it apart.
*>
fn uint Type.hash(Type* self) => ((void*)self).hash();

<*
 The struct, union or enum `tag`. C lets a typedef have the same name as an unrelated tag, so they are types of
 their own, told apart by their qualified names.
*>
fn Type* CTranslationUnit.tag_type(&self, String tag) => self.types.named(string::tformat("tag %s", tag), tag);

<*
 A type without a name in C that bindings call `name`.
*>
fn Type* CTranslationUnit.unnamed_type(&self, String name) => self.types.named(string::tformat("unnamed %s", name), name);

<*
 The type C declares as `c_name`, spelled with its keyword if it is a tag. A typedef with the name of its own tag
 is that tag.
*>
fn Type* CTranslationUnit.declared_type(&self, String c_name)
{
	String tag = strip_tag_keyword(c_name);
	if (tag.len < c_name.len)
	{
		// Clang also spells the unnamed record or enum of a typedef as if the typedef was its tag.
		return self.names_unnamed_type(tag) && !self.tags.contains(tag) ? self.types.named(tag, tag) : self.tag_type(tag);
	}
	Type*? type = self.c_typedefs.get(c_name);
	if (try type && type.kind == TYPE_NAMED && type.name.len > c_name.len && strip_tag_keyword(type.name) == c_name) return self.tag_type(c_name);
	return self.types.named(c_name, c_name);
}

<*
 Whether `c_name` is a typedef that a record or enum without a tag is declared with.
*>
fn bool CTranslationUnit.names_unnamed_type(&self, String c_name)
{
	if (try type = self.c_typedefs.get(c_name)) return type.kind == TYPE_NAMED && type.name == c_name;
	return false;
}

<*
 What `declared` stands for: the type a typedef names, otherwise itself.
 @param [&in] declared
*>
fn Type* CTranslationUnit.type_behind(&self, Type* declared)
{
	if (declared.qname != declared.name) return declared;
	Type*? type = self.c_typedefs.get(declared.name);
	if (catch type) return declared;
	return type.kind == TYPE_NAMED ? self.declared_type(type.name) : type;
}

<*
 C3 name of the C type `type`, spelled `c_name`. It gets a leading `_` for every other type, or type of C3's
 own, that has the name already.
 @param [&in] type
*>
fn String CTranslationUnit.claim_type_name(&self, Allocator allocator, String c_name, Type* type)
{
	String name = capitalize_ascii(tmem, sanitize_c3_type_name(tmem, c_name, self.type_prefix));
	while (is_c3_type(name) || (self.name_owners.get(name) ?? type) != type) name = string::tformat("_%s", name);
	self.name_owners.set(name, type);
	return name.copy(allocator);
}

<*
 C3 name of a type of `declared_type`, `tag_type` or `unnamed_type`.
 @param [&in] declared
*>
fn String CTranslationUnit.c3_type_name(&self, Allocator allocator, Type* declared)
{
	return self.claim_type_name(allocator, declared.name, self.type_behind(declared));
}

<*
 Validates and formats a C type name into a C3-compliant type identifier.
 Guarantees PascalCase with at least one lowercase letter and strips leading underscores.
*>
fn String sanitize_c3_type_name(Allocator allocator, String raw_name, String type_prefix)
{
	if (raw_name.len == 0 || raw_name.contains("(") || raw_name.contains(")") || raw_name.contains(",") || raw_name.contains(";"))
	{
		return "void";
	}

	String std_c3 = map_c_standard_type(raw_name);
	if (std_c3.len > 0)
	{
		return std_c3.copy(allocator);
	}

	String s = c3_name_characters(raw_name.trim()).trim("_");
	if (s.len == 0)
	{
		s = "UnknownType";
	}
	if (s[0].is_digit()) s = string::tformat("V%s", s);

	bool has_alpha;
	foreach (c : s) has_alpha |= c.is_alpha();
	bool all_upper = has_alpha && !has_lower(s);

	String pascal;
	if (all_upper)
	{
		if (s.contains("_"))
		{
			pascal = s.to_lower_copy(tmem).snake_to_pascal_copy(allocator);
		}
		else
		{
			pascal = capitalize_ascii(allocator, s.to_lower_copy(allocator));
		}
	}
	else if (s.contains("_"))
	{
		pascal = lower_all_caps_segments(s).snake_to_pascal_copy(allocator);
	}
	else
	{
		pascal = s.copy(allocator);
	}

	pascal = capitalize_ascii(allocator, pascal);

	if (!has_lower(pascal))
	{
		pascal = string::format(allocator, "%s_t", pascal);
	}

	if (type_prefix.len > 0 && !pascal.starts_with(type_prefix))
	{
		if (all_upper && has_lower(type_prefix))
		{
			pascal = string::format(allocator, "%s_%s", type_prefix, raw_name);
		}
		else
		{
			pascal = string::format(allocator, "%s%s", type_prefix, pascal);
		}
	}

	if (pascal.len > MAX_IDENTIFIER_LEN)
	{
		pascal = pascal[:MAX_IDENTIFIER_LEN];
	}

	return pascal;
}
