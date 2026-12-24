module lsp::bindgen_test @test;
import lsp::bindgen, lsp::bindgen_test::posix_signal, std, analyzer;

macro String mapped(CTranslationUnit* tu, String c_type, bool is_field = false)
{
	return string::tformat("%s", tu.c3_type(bindgen::read_c_type(&tu.types, c_type), is_field));
}

<*
 Reads the declarations in `ast`, clang's JSON, into `tu`. For what the installed clang doesn't print for valid C.
*>
macro void parse_ast(CTranslationUnit* tu, String ast, BindgenOptions options) @local
{
	ClangNode root = json::unmarshal(tmem, ast, ClangNode)!!;
	tu.init(tmem);
	bindgen::parse_clang_ast_json(tmem, tu, &root, options);
}

<*
 Reads the declarations in the C `source` into `tu`. `included` is the content of a header it includes.
*>
macro void parse_header(CTranslationUnit* tu, String source, BindgenOptions options, String included = "") @local
{
	Path dir = bindgen::unique_temp_path("c3_ls_header", "")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir, "included.h", included);
	save_test_file(dir, options.header_path, "#include \"included.h\"\n".tconcat(source));
	BindgenOptions clang_options = options;
	clang_options.header_path = (String)dir.tappend(options.header_path)!!;
	String diagnostics;
	assert(@ok(bindgen::check_header(tmem, &clang_options, &diagnostics)), "%s", diagnostics);
	String ast = bindgen::run_clang(tmem, clang_options, { "-Xclang", "-ast-dump=json", "-Xclang", "-skip-function-bodies", "-fsyntax-only" })!!;
	parse_ast(tu, ast, options);
	tu.read_layouts(bindgen::run_clang_probe(tmem, clang_options, { bindgen::build_layout_probe(tu) }, { "-fdump-record-layouts" })!!);
}

fn void test_snake_case_conversion()
{
	test::eq(bindgen::to_snake_case(tmem, "InitWindow"), "init_window");
	test::eq(bindgen::to_snake_case(tmem, "GetFPS"), "get_fps");
	test::eq(bindgen::to_snake_case(tmem, "LoadUTF8"), "load_utf8");
	test::eq(bindgen::to_snake_case(tmem, "isWindowReady"), "is_window_ready");
	test::eq(bindgen::to_snake_case(tmem, "DrawLine3D"), "draw_line3d");
	test::eq(bindgen::to_snake_case(tmem, "LoadTexture2D"), "load_texture2d");
}

fn void test_keyword_sanitization()
{
	test::eq(bindgen::to_snake_case(tmem, "default"), "default_");
	test::eq(bindgen::to_snake_case(tmem, "struct"), "struct_");
	test::eq(bindgen::to_snake_case(tmem, "switch"), "switch_");
	test::eq(bindgen::to_snake_case(tmem, "return"), "return_");
	test::eq(bindgen::to_snake_case(tmem, "main"), "main_");
}

fn void test_type_sanitization_and_prefix()
{
	test::eq(bindgen::sanitize_c3_type_name(tmem, "size_t", ""), "usz");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "uint32_t", ""), "uint");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "va_list", ""), "CVaList");

	// ALL_CAPS C type with prefix
	test::eq(bindgen::sanitize_c3_type_name(tmem, "HANDLE", "Win32"), "Win32_HANDLE");

	// Lowercase snake_case C type
	test::eq(bindgen::sanitize_c3_type_name(tmem, "sqlite3_stmt", "Sqlite3"), "Sqlite3Stmt");

	// Normal type with prefix applied
	test::eq(bindgen::sanitize_c3_type_name(tmem, "Image", "RL"), "RLImage");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "RLTexture", "RL"), "RLTexture");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "float16", ""), "Float16");
}

fn void test_c_type_mapping()
{
	CTranslationUnit tu;
	tu.init(tmem);
	test::eq(mapped(&tu, "const char *"), "ZString");
	test::eq(mapped(&tu, "const char *"), "ZString");
	test::eq(mapped(&tu, "char *"), "char*");
	test::eq(mapped(&tu, "long"), "CLong");
	test::eq(mapped(&tu, "unsigned long"), "CULong");
	test::eq(mapped(&tu, "int *"), "int*");
	test::eq(mapped(&tu, "void **"), "void**");
	test::eq(mapped(&tu, "void *[2]"), "void*[2]");
	test::eq(mapped(&tu, "int *[10]"), "int*[10]");
	test::eq(mapped(&tu, "const char **"), "ZString*");
	test::eq(mapped(&tu, "const char *const *"), "ZString*");
	test::eq(mapped(&tu, "char *const *"), "char**");
	test::eq(mapped(&tu, "char *const"), "char*");
	test::eq(mapped(&tu, "struct __va_list_tag *"), "CVaList");
	test::eq(mapped(&tu, "va_list"), "CVaList");
	test::eq(mapped(&tu, "png_const_charp"), "PngConstCharp");
	test::eq(mapped(&tu, "png_charp"), "PngCharp");
}

fn void test_strings_of_a_const_char_typedef()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "strings.h", .module_name = "strings" };
	CTranslationUnit tu;
	parse_header(&tu, `
typedef char letter;
typedef const char constant_char;
typedef const letter constant_letter;
typedef constant_letter *text;
_Static_assert(__builtin_types_compatible_p(constant_char *, const char *), "");
_Static_assert(__builtin_types_compatible_p(constant_letter *, const char *), "");
_Static_assert(__builtin_types_compatible_p(text, const char *), "");
_Static_assert(!__builtin_types_compatible_p(letter *, const char *), "");
void print(constant_char *first, constant_letter *second, const letter *third, constant_char **list);
void change(letter *buffer, constant_char *const *list);
struct entry { constant_char *name; constant_char code[4]; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("alias Text = ZString;"), "%s", code);
	assert(code.contains("fn void print(ZString first, ZString second, ZString third, ZString* list)"), "%s", code);
	assert(code.contains("fn void change(Letter* buffer, ZString* list)"), "%s", code);
	assert(code.contains("\tZString name;\n\tConstantChar[4] code;\n"), "%s", code);
}

fn void test_clang_ast_json_mock_emission()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_lib.h",
		.module_name = "test_lib",
		.type_prefix = "RL",
		.strip_func_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
void InitWindow(int width, int height, const char *title);
struct Vector2 { float x; float y; };
enum MouseButton { MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT };
`, opts);

	test::eq(tu.functions.len(), 1);
	test::eq(tu.structs.len(), 1);
	test::eq(tu.enums.len(), 1);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("module test_lib;"), "%s", code);
	assert(code.contains("enum RLMouseButton\n{"), "%s", code);
	assert(code.contains("\tLEFT,\n\tRIGHT\n"), "%s", code);
	assert(code.contains("struct RLVector2"), "%s", code);
	assert(code.contains("float x;"), "%s", code);
	assert(code.contains("float y;"), "%s", code);
	assert(code.contains("extern fn void init_window(int width, int height, ZString title) @cname(\"InitWindow\");"), "%s", code);
}

fn void test_transitive_system_typedef_emission()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "my_header.h", .module_name = "my_header" };
	CTranslationUnit tu;
	parse_header(&tu, "off_t seek_file(int fd, off_t offset);", opts, included: "typedef long int __off_t; typedef __off_t off_t;");
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("alias OffT = CLong;"), "%s", code);
	assert(code.contains("extern fn OffT seek_file(int fd, OffT offset) @cname(\"seek_file\");"), "%s", code);
}

fn void test_tags_that_differ_in_case_stay_distinct()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct Fts5Tokenizer;
struct fts5_tokenizer { void *x_create; void *x_delete; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("typedef Fts5Tokenizer = void;"), "%s", code);
	assert(code.contains("struct _Fts5Tokenizer\n{\n\tvoid* x_create;\n\tvoid* x_delete;\n}"), "%s", code);
}

fn void test_nested_record_decl_in_struct()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct sqlite3_index_info {
	int nConstraint;
	struct sqlite3_index_constraint { int iColumn; } *aConstraint;
};
`, opts);

	test::eq(tu.structs.len(), 2);
	test::eq(tu.structs.get(0).c3_name, "Sqlite3IndexConstraint");
	test::eq(tu.structs.get(1).c3_name, "Sqlite3IndexInfo");

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Sqlite3IndexConstraint\n{\n\tint i_column;\n}"), "%s", code);
	assert(code.contains("Sqlite3IndexConstraint* a_constraint;"), "%s", code);
}

fn void test_bindgen_improvements()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "sqlite3",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
const char *sqlite3_errmsg(sqlite3 *db);
int sqlite3_exec(sqlite3 *db, const char *sql, int (*callback)(void *, int, char **, char **), void *arg, char **errmsg);
`, opts, included: `typedef struct sqlite3 sqlite3;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn ZString errmsg("), "%s", code);
	assert(code.contains("extern fn int exec("), "%s", code);
	assert(code.contains("alias ExecCallbackFn = fn int(void*, int, char**, char**);"), "%s", code);
	assert(code.contains("ExecCallbackFn callback"), "%s", code);
}

fn void test_c3_types_not_emitted_as_aliases()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_types.h", .module_name = "test_types" };
	CTranslationUnit tu;
	parse_header(&tu, "void process_data(uint64_t id, ulong flags, size_t len, off_t offset);", opts, included: `
typedef unsigned long uint64_t;
typedef unsigned long ulong;
typedef __SIZE_TYPE__ size_t;
typedef long int off_t;
`);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("alias OffT = CLong;"), "%s", code);
	assert(code.contains("alias Ulong = CULong;"), "%s", code);
	assert(!code.contains("alias usz"), "%s", code);
	assert(!code.contains("= ulong;"), "%s", code);
	assert(code.contains("extern fn void process_data(ulong id, Ulong flags, usz len, OffT offset) @cname(\"process_data\");"), "%s", code);
}

fn void test_target_typedef_named_like_c3_builtin_is_renamed()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "winsock.h",
		.module_name = "winsock",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef unsigned short u_short;
struct sockaddr_in { u_short sin_port; };
struct addrs { struct sockaddr_in list[4]; };
`, opts);
	foreach (td : tu.typedefs) assert(td.c3_name != "ushort", "typedef %s kept as ushort", td.c_name);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("alias UShort = ushort;"), "%s", code);
	assert(code.contains("\tUShort sin_port;"), "%s", code);
}

fn void test_function_prefix_stripping_with_versioned_module()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "glfw3.h",
		.module_name = "glfw3",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	parse_header(&tu, `
int glfwInit(void);
void *glfwCreateWindow(int width, int height);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn int init() @cname(\"glfwInit\");"), "%s", code);
	assert(code.contains("extern fn void* create_window(int width, int height) @cname(\"glfwCreateWindow\");"), "%s", code);
}

fn void test_module_name_sanitization()
{
	test::eq(bindgen::sanitize_module_name(tmem, "skl-tplg-interface"), "skl_tplg_interface");
	test::eq(bindgen::sanitize_module_name(tmem, "cpu-set"), "cpu_set");
	test::eq(bindgen::sanitize_module_name(tmem, "FILE"), "file");
	test::eq(bindgen::sanitize_module_name(tmem, "__FILE"), "file");
	test::eq(bindgen::sanitize_module_name(tmem, "__fpos64_t"), "fpos64_t");
	test::eq(bindgen::sanitize_module_name(tmem, "1000_sg"), "c_1000_sg");
	test::eq(bindgen::sanitize_module_name(tmem, "long-double"), "long_double");
}

fn void test_type_name_sanitization_rules()
{
	test::eq(bindgen::sanitize_c3_type_name(tmem, "HEADER", ""), "Header");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "IOFILE", ""), "Iofile");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "SKLTKNS", ""), "Skltkns");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "_ns_flagdata", ""), "NsFlagdata");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "__pthread_mutex_s", ""), "PthreadMutexS");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "_G_fpos_t", ""), "GFposT");
}

fn void test_all_caps_type_name_keeps_digits()
{
	test::eq(bindgen::sanitize_c3_type_name(tmem, "HEADER64", ""), "Header64");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "VEC4", ""), "Vec4");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "A64", ""), "A64_t");
}

fn void test_restrict_parameter_emits_noalias()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_inet.h",
		.module_name = "test_inet",
		.strip_func_prefix = "inet_"
	};
	CTranslationUnit tu;
	parse_header(&tu, `int inet_pton(int af, const char *restrict cp, void *restrict buf);`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn int pton(int af, ZString cp, void* buf @noalias) @cname(\"inet_pton\");"), "%s", code);
}

fn void test_desugared_qual_type_and_bitfield_struct_emission()
{
	String mock_json = `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{ "kind": "TypedefDecl", "name": "__u32", "type": { "qualType": "unsigned int" } },
			{
				"kind": "RecordDecl",
				"name": "sg_header",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "test_sg.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "reply_len",
						"type": { "qualType": "int" }
					},
					{
						"kind": "FieldDecl",
						"name": "twelve_byte",
						"isBitfield": true,
						"type": {
							"qualType": "__u32",
							"desugaredQualType": "unsigned int"
						}
					},
					{
						"kind": "FieldDecl",
						"name": "uptr",
						"type": { "qualType": "void *" }
					}
				]
			}
		]
	}
	`;

	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "test_sg.h",
		.module_name = "test_sg"
	};

	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct SgHeader\n{"));
	assert(code.contains("int reply_len;"));
	assert(code.contains("U32_t twelve_byte;"));
	assert(code.contains("void* uptr_;"));
	assert(!code.contains("bitstruct"));
	assert(!code.contains(": 1;"));
}

fn void test_type_name_lowercase_guarantee_and_length_limit()
{
	test::eq(bindgen::sanitize_c3_type_name(tmem, "u32", ""), "U32_t");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "u8", ""), "U8_t");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "u16", ""), "U16_t");

	String long_name = "LongTypeIdentifierWithMoreThanOneHundredAndTwentySevenCharactersThatMustBeTruncatedByTheSanitizerToRemainValidWithinC3GrammarLimits";
	String sanitized = bindgen::sanitize_c3_type_name(tmem, long_name, "");
	assert(sanitized.len <= 127);
}

fn void test_function_pointer_field_and_array_type_extraction()
{
	String mock_json = `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"name": "HandlerTable",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "test_handlers.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "init_fn",
						"type": { "qualType": "int (*)(void)" }
					},
					{
						"kind": "FieldDecl",
						"name": "matrix",
						"type": { "qualType": "ExternalMatrix[3][3]" }
					}
				]
			},
			{
				"kind": "FunctionDecl",
				"name": "process_external",
				"loc": { "file": "test_handlers.h" },
				"type": { "qualType": "void (ExternalHandle)" },
				"inner": [
					{
						"kind": "ParmVarDecl",
						"name": "handle",
						"type": { "qualType": "ExternalHandle" }
					}
				]
			}
		]
	}
	`;

	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "test_handlers.h",
		.module_name = "test_handlers"
	};

	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias HandlerTableInitFnFn = fn int();"));
	assert(code.contains("HandlerTableInitFnFn init_fn;"));
	assert(!code.contains("Int (*)(void)"));
	assert(code.contains("typedef ExternalMatrix = void;"));
	assert(!code.contains("struct ExternalMatrix[3][3"));
	assert(code.contains("typedef ExternalHandle = void;"));
}

fn void test_module_name_length_limit_and_zero_length_array()
{
	String long_mod = "libvirt_gconfig_domain_graphics_spice";
	String sanitized_mod = bindgen::sanitize_module_name(tmem, long_mod);
	assert(sanitized_mod.len <= 31);
	test::eq(sanitized_mod, "libvirt_gconfig_domain_graphics");

	CTranslationUnit tu;
	tu.init(tmem);
	String code_zero_arr = mapped(&tu, "char[0]", is_field: true);
	test::eq(code_zero_arr, "char[*]");
}

fn void test_alias_target_missing_type_and_duplicate_alias()
{
	BindgenOptions opts = {
		.header_path = "test_alias.h",
		.module_name = "test_alias"
	};
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "TypedefDecl",
				"name": "vki_u16",
				"loc": { "file": "test_alias.h" },
				"type": { "qualType": "unsigned short" }
			},
			{
				"kind": "TypedefDecl",
				"name": "VkiU16",
				"loc": { "file": "test_alias.h" },
				"type": { "qualType": "unsigned short" }
			},
			{
				"kind": "TypedefDecl",
				"name": "SessionHandle",
				"loc": { "file": "test_alias.h" },
				"type": { "qualType": "struct ne_session_s *" }
			},
			{
				"kind": "RecordDecl",
				"name": "SelfRef",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "test_alias.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "cycle",
						"type": { "qualType": "struct SelfRef *" }
					}
				]
			}
		]
	}
	`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	// Missing struct target in typedef synthesized as opaque struct
	assert(code.contains("typedef NeSessionS = void;"), "%s", code);
	assert(code.contains("alias SessionHandle = NeSessionS*;"), "%s", code);

	// Duplicate alias VkiU16 emitted only once
	sz first_idx = code.index_of("alias VkiU16 = ushort;") ?? 0;
	assert(first_idx > 0);
	sz second_idx = code[first_idx + 22..].index_of("alias VkiU16 = ushort;") ?? 0;
	assert(second_idx == 0);

	assert(code.contains("SelfRef* cycle;"), "%s", code);
}

fn void test_large_enum_variant_uint_backing_and_recursive_typedef()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_flags.h",
		.module_name = "test_flags"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
enum SecretFlags { FLAG_LOW = 1, FLAG_HIGH = 2147483648 };
typedef struct mfxSyncPoint *mfxSyncPoint;
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	// Large enum backing type inferred as uint with 'u' suffix literal
	assert(code.contains("constdef SecretFlags : uint\n{"), "%s", code);
	assert(code.contains("\tHIGH = 2147483648u"), "%s", code);

	assert(code.contains("typedef _MfxSyncPoint = void;"), "%s", code);
	assert(code.contains("alias MfxSyncPoint = _MfxSyncPoint*;"), "%s", code);
}

fn void test_external_and_empty_enum_resolution()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "target.h",
		.module_name = "target"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct weston_x11_backend_config { enum weston_renderer_type renderer; };`, opts, included: `enum weston_renderer_type { WESTON_RENDERER_AUTO = 0 };`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("enum WestonRendererType\n{"), "%s", code);
	assert(code.contains("WESTON_RENDERER_AUTO"), "%s", code);
	assert(code.contains("WestonRendererType renderer;"), "%s", code);
}

fn void test_vector_attribute_ast_and_fallback_parsing()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_vec.h",
		.module_name = "test_vec"
	};
	CTranslationUnit tu;
	parse_header(&tu, `typedef float v4sf __attribute__((__vector_size__(4 * sizeof(float))));`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias V4sf = SimdFloatx4;"), "%s", code);
	assert(code.contains("typedef SimdFloatx4 = float[<4>] @simd;"), "%s", code);
	assert(!code.contains(")))"), "%s", code);
}

fn void test_c99_complex_types_mapping()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_cs.h",
		.module_name = "test_cs"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct cs_ci { _Complex double *x; };
_Complex double ci_house(_Complex double *x, double *beta, int n);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("double[2]* x;"), "%s", code);
	assert(!code.contains("Complex double"), "%s", code);
	assert(code.contains("extern fn double[2] ci_house(double[2]* x, double* beta, int n) @cname(\"ci_house\");"), "%s", code);
}

fn void test_nested_function_pointer_ast_parsing()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_vde.h",
		.module_name = "test_vde"
	};
	CTranslationUnit tu;
	parse_header(&tu, `typedef void *(*vdestream_opent)(void *, int, ssize_t (*)(void *, void *, size_t), void (*)(void *, int, char *, ...));`, opts, included: `
typedef unsigned long size_t;
typedef long ssize_t;
`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias VdestreamOpentArg2Fn = fn sz(void*, void*, usz);"), "%s", code);
	assert(code.contains("alias VdestreamOpentArg3Fn = fn void(void*, int, char*, ...);"), "%s", code);
	assert(code.contains("alias VdestreamOpent = fn void*(void*, int, VdestreamOpentArg2Fn, VdestreamOpentArg3Fn);"), "%s", code);
	assert(!code.contains("SizeT),"), "%s", code);
}

fn void test_pointer_to_array_parameter_not_misidentified_as_callback()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_nv.h",
		.module_name = "test_nv",
		.strip_func_prefix = "XNVCTRL"
	};
	CTranslationUnit tu;
	parse_header(&tu, `void XNVCTRLSetGvoColorConversion(int screen, float (*colorMatrix)[3]);`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(!code.contains("Fn = fn float(void[3]);"), "%s", code);
	assert(code.contains("extern fn void set_gvo_color_conversion(int screen, float[3]* color_matrix) @cname(\"XNVCTRLSetGvoColorConversion\");"), "%s", code);
}

fn void test_array_declarators()
{
	CTranslationUnit tu;
	tu.init(tmem);
	String[2][*] cases = {
		{ "unsigned short[3][2]", "ushort[2][3]" },
		{ "int[2][3][4]", "int[4][3][2]" },
		{ "int[][3]", "int[3][*]" },
		{ "int[0][3]", "int[3][*]" },
		{ "int *[2][3]", "int*[3][2]" },
		{ "const char *[2][3]", "ZString[3][2]" },
		{ "_Complex double[3][2]", "double[2][2][3]" },
		{ "__attribute__((__vector_size__(4 * sizeof(float)))) float[3][2]", "SimdFloatx4[2][3]" },
		{ "int (*)[10]", "int[10]*" },
		{ "int (*)[10][20]", "int[20][10]*" },
		{ "const int (*)[3][4]", "int[4][3]*" },
		{ "int (*const)[3][4]", "int[4][3]*" },
		{ "int (*restrict)[3][4]", "int[4][3]*" },
		{ "int (**)[3][4]", "int[4][3]**" },
		{ "int *(*)[3][4]", "int*[4][3]*" },
		{ "int (*[5])[3]", "int[3]*[5]" },
		{ "int (*[5][6])[3][4]", "int[4][3]*[6][5]" },
		{ "void (*[3][2])(int)", "void*[2][3]" },
		{ "void (*(*)[3][2])(int)", "void*[2][3]*" },
		{ "int (*[2])(int (*)[3][4])", "void*[2]" },
		{ "void (**)(int)", "void**" },
		{ "void (*)(int)", "void*" },
		{ "_Atomic(int)", "int" },
		{ "volatile _Atomic(int)[3][2]", "int[2][3]" },
		{ "_Atomic(int) *[3][2]", "int*[2][3]" },
		{ "_Atomic(int (*)[3][4])", "int[4][3]*" },
	};
	foreach (pair : cases)
	{
		test::eq(mapped(&tu, pair[0], is_field: true), pair[1]);
	}
	test::eq(mapped(&tu, "int[3][2]"), "int[2][3]");
	test::eq(bindgen::read_c_type(&tu.types, "struct item (*[5])[3][4]").root().name, "struct item");
}

fn void test_declared_types_of_nested_declarators()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "nested.h", .module_name = "nested" };
	CTranslationUnit tu;
	parse_header(&tu, `
typedef void (*handlers_t[3])(int);
int (*matrix(void))[3][4];
void watch(void (*cb)(int, ...));
extern const int primes[];
struct mode {
	struct { long long wide; } size;
	enum { ONLY } kind;
};
`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	foreach (String expected : {
		"alias HandlersTFn = fn void(int);",
		"alias HandlersT = HandlersTFn[3];",
		"extern fn int[4][3]* matrix() @cname",
		"extern fn void watch(WatchCbFn cb) @cname",
		"extern int primes @cname",
		"\tModeSize size;\n\tint kind;\n",
	})
	{
		assert(code.contains(expected), "missing '%s' in:\n%s", expected, code);
	}
}

fn void test_struct_tag_named_like_c3_type_keeps_flexible_member()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_tag.h", .module_name = "test_tag" };
	CTranslationUnit tu;
	parse_header(&tu, `
struct sz { int count; int tail[]; };
struct wrap { ssize_t len; int other; };
`, opts, included: `typedef long ssize_t;`);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("sz len;"), "%s", code);
	assert(code.contains("int[*] tail;"), "%s", code);
}

macro String field_json(String name, String type) @local
{
	return string::tformat(`{ "kind": "FieldDecl", "name": "%s", "type": { "qualType": "%s" } }`, name, type);
}

macro String record_json(String tag, String name, String... fields) @local
{
	return string::tformat(`{ "kind": "RecordDecl", "name": "%s", "tagUsed": "%s", "completeDefinition": true, "loc": { "file": "test_flex.h" }, "inner": [%s] }`,
		name, tag, string::join(tmem, fields, ","));
}

macro String bindings_of(String... declarations) @local
{
	String mock_json = string::tformat(`{ "kind": "TranslationUnitDecl", "inner": [%s] }`, string::join(tmem, declarations, ","));
	BindgenOptions opts = { .header_path = "test_flex.h", .module_name = "test_flex" };
	CTranslationUnit tu;
	tu.init(tmem);
	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;
	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);
	return bindgen::emit_c3_bindings(tmem, &tu, opts);
}

fn void test_arrays_of_structs_with_flexible_members_keep_type_and_alignment()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_flex.h", .module_name = "test_flex" };
	CTranslationUnit tu;
	parse_header(&tu, `
struct record { char tag; long long data[]; };
struct holder { struct record rows[3]; struct record (*one)[2]; struct record (*many[4])[2]; };
extern struct record table[3];
struct record (*find(struct record (*from)[2]))[2];
`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Record @align(8)\n{\n\tchar tag;\n}"), "%s", code);
	assert(code.contains("struct Holder\n{\n\tRecord[3] rows;\n\tRecord[2]* one;\n\tRecord[2]*[4] many;\n}"), "%s", code);
	assert(code.contains("extern Record[3] table"), "%s", code);
	assert(code.contains("extern fn Record[2]* find(Record[2]* from)"), "%s", code);
}

fn void test_dropped_flexible_members_keep_their_alignment()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_flex.h", .module_name = "test_flex" };
	CTranslationUnit tu;
	parse_header(&tu, `
struct inside { char tag; long long start[0]; char next; };
union choice { int words[0]; char bytes[2]; };
struct used { int count; char data[]; };
`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Inside\n{\n\tchar tag;\n\tchar next @align(8);\n}"), "%s", code);
	assert(code.contains("union Choice @align(4)\n{\n\tchar[2] bytes;\n}"), "%s", code);
	assert(code.contains("struct Used\n{\n\tint count;\n\tchar[*] data;\n}"), "%s", code);
}

fn void test_member_with_only_flexible_members_is_flexible()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_flex.h", .module_name = "test_flex" };
	CTranslationUnit tu;
	parse_header(&tu, `
union payload { char bytes[0]; long long words[0]; };
struct message { int size; union payload body; };
`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Message\n{\n\tint size;\n\tchar[*] body @align(8);\n}"), "%s", code);
}

fn void test_flexible_records_declared_after_their_holder()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "test_flex.h", .module_name = "test_flex" };
	CTranslationUnit tu;
	parse_header(&tu, `
struct middle;
struct user { struct middle *one; struct inner *many; };
struct inner { int words[0]; };
struct middle { struct inner held; };
struct outer { char tag; struct middle body; struct inner rows[2]; char end; };
`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Outer\n{\n\tchar tag;\n\tchar end @align(4);\n}"), "%s", code);
	assert(code.contains("struct User\n{\n\tMiddle* one;\n\tInner* many;\n}"), "%s", code);
}

fn void test_members_of_empty_records_are_dropped()
{
	String code = bindings_of(
		record_json("struct", "empty"),
		record_json("struct", "padded", field_json("tag", "char"), field_json("pad", "struct empty"), field_json("end", "int")),
		record_json("struct", "wrapper", field_json("size", "int"), field_json("body", "struct listed")),
		record_json("struct", "listed", field_json("pad", "struct empty"), field_json("rows", "int[]")));
	assert(code.contains("struct Padded\n{\n\tchar tag;\n\tint end;\n}"), "%s", code);
	assert(code.contains("struct Wrapper\n{\n\tint size;\n\tint[*] body;\n}"), "%s", code);
}

fn void test_va_list_by_target()
{
	CTranslationUnit tu;
	tu.init(tmem);
	test::eq(mapped(&tu, "va_list *"), "CVaList*");
	tu.c_typedefs.set("va_list", bindgen::read_c_type(&tu.types, "struct __va_list_tag[1]"));
	test::eq(mapped(&tu, "va_list", is_field: true), "CVaListData[1]");
	test::eq(mapped(&tu, "va_list *"), "CVaListData[1]*");
	test::eq(mapped(&tu, "struct __va_list_tag *"), "CVaList");
}

fn void test_bitfields_are_placed_as_clang_does()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_bitfield_places", `
enum small : unsigned char { SMALL_ONE };
struct after { char tag; int value : 20; };
struct unnamed { char tag; int : 3; char end; };
struct chosen { char tag; enum small kind : 3; char end; };
struct units { unsigned a : 20; unsigned b : 20; };
struct inside { char tag; struct { char first; int bits : 7; }; char end; };
struct packed { short tag; unsigned a : 20; unsigned b : 20; } __attribute__((packed));
`, bindgen::target_triple("linux-x64")!!)!!;
	assert(code.contains("struct After @align(4)\n{\n\tchar tag;\n\tbitstruct bits : char[3]\n\t{\n\t\tint value : 0..19;\n\t}\n}"), "%s", code);
	assert(code.contains("struct Unnamed\n{\n\tchar tag;\n\tbitstruct bits : char\n\t{\n\t}\n\tchar end;\n}"), "%s", code);
	assert(code.contains("struct Chosen\n{\n\tchar tag;\n\tbitstruct bits : char\n"), "%s", code);
	assert(code.contains("bitstruct Units : ulong @align(4)\n{\n\tuint a : 0..19;\n\tuint b : 32..51;\n}"), "%s", code);
	assert(code.contains("struct InsideField2 @align(4)\n{\n\tchar first;\n\tbitstruct bits : char\n\t{\n\t\tint bits : 0..6;\n\t}\n}"), "%s", code);
	assert(code.contains("struct Packed @packed\n{\n\tshort tag;\n\tbitstruct bits : char[5]\n\t{\n\t\tuint a : 0..19;\n\t\tuint b : 20..39;\n\t}\n}"), "%s", code);
}

fn void test_array_declarators_of_unnamed_records_and_function_typedefs()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "grid[1].h", .module_name = "grid" };
	CTranslationUnit tu;
	parse_header(&tu, `
		typedef int op_t(int);
		struct grid {
			enum { ON, OFF } modes[3][2];
			op_t *ops[3][2];
			struct { int x; } cells[3][2], *links[3][2], (*view)[3][2];
		};
	`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	foreach (String member : { "int[2][3] modes;", "OpT[2][3] ops;", "GridCells[2][3] cells;", "GridCells*[2][3] links;", "GridCells[2][3]* view;" })
	{
		assert(code.contains(member), "missing '%s' in:\n%s", member, code);
	}
}

fn void test_function_pointer_typedef_tracks_parameter_types()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_stats.h",
		.module_name = "test_stats"
	};
	CTranslationUnit tu;
	parse_header(&tu, `typedef void (*dns_rcodestats_dumper_t)(dns_rcode_t, uint64_t, void *);`, opts, included: `
typedef unsigned short uint16_t;
typedef unsigned long uint64_t;
typedef uint16_t dns_rcode_t;
`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias DnsRcodeT = ushort;"), "%s", code);
	assert(code.contains("alias DnsRcodestatsDumperT = fn void(DnsRcodeT, ulong, void*);"), "%s", code);
}

fn void test_member_wildcard_identifier_sanitization()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_under.h",
		.module_name = "test_under"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct GeneratedStruct { int _; int __; };`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("int _unused;"), "%s", code);
	assert(!code.contains("int _;"), "%s", code);
	assert(!code.contains("int __;"), "%s", code);
}

fn void test_enum_c3_name_deduplication()
{
	BindgenOptions opts = {
		.header_path = "test_enum.h",
		.module_name = "test_enum"
	};
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "EnumDecl",
				"name": "_LqrRetVal",
				"loc": { "file": "test_enum.h" },
				"inner": [
					{ "kind": "EnumConstantDecl", "name": "LQR_OK" }
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "LqrRetVal",
				"loc": { "file": "test_enum.h" },
				"type": { "qualType": "enum _LqrRetVal" }
			}
		]
	}
	`, opts);

	test::eq(tu.enums.len(), 1);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	sz first_idx = code.index_of("enum LqrRetVal") ?? 0;
	assert(first_idx > 0);
	sz second_idx = code[first_idx + 14..].index_of("enum LqrRetVal") ?? 0;
	test::eq(second_idx, 0);
}

fn void test_recursive_handle_typedef_emission()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_handle.h",
		.module_name = "test_handle"
	};
	CTranslationUnit tu;
	parse_header(&tu, `typedef struct HSTRING__ *HSTRING;`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("typedef _Hstring = void;"), "%s", code);
	assert(code.contains("alias Hstring = _Hstring*;"), "%s", code);
}

fn void test_function_type_field_in_struct_maps_to_alias()
{
	String mock_json = `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"name": "vki_xenctl_bitmap",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "test_xen.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "vki_xen_guest_handle_64",
						"type": { "qualType": "int ()" }
					},
					{
						"kind": "FieldDecl",
						"name": "nr_bits",
						"type": { "qualType": "unsigned int" }
					}
				]
			}
		]
	}
	`;

	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "test_xen.h",
		.module_name = "test_xen"
	};

	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct VkiXenctlBitmap\n{"));
	assert(code.contains("VkiXenctlBitmapVkiXenGuestHandle64Fn vki_xen_guest_handle_64;"));
	assert(!code.contains("Int ()"));
	assert(code.contains("uint nr_bits;"));
}

fn void test_enum_typedef_does_not_emit_shadowing_alias()
{
	BindgenOptions opts = {
		.header_path = "test_nameser.h",
		.module_name = "test_nameser"
	};
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "EnumDecl",
				"name": "__ns_sect",
				"loc": { "file": "test_nameser.h" },
				"inner": [
					{ "kind": "EnumConstantDecl", "name": "ns_s_qd" },
					{ "kind": "EnumConstantDecl", "name": "ns_s_an" }
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "ns_sect",
				"loc": { "file": "test_nameser.h" },
				"type": { "qualType": "enum __ns_sect" }
			}
		]
	}
	`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(!code.contains("alias NsSect"), "%s", code);
	assert(code.contains("enum NsSect\n{"), "%s", code);
}

fn void test_macro_qualified_field_type_mapping()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_arena.h",
		.module_name = "test_arena"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
#define UPB_NODEREF __attribute__((noderef))
struct upb_Arena { char *ptr; const UPB_NODEREF char *end; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct UpbArena\n{"), "%s", code);
	assert(code.contains("char* ptr;"), "%s", code);
	assert(!code.contains("UPBNODEREF"), "%s", code);
	assert(code.contains("ZString end;"), "%s", code);
}

fn void test_array_of_structs_with_flexible_array_members()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_fam.h",
		.module_name = "test_fam"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct packet_body { int len; char payload[]; };
struct packet_header { int id; struct packet_body *active_body; struct packet_body bodies[]; };
void send_bodies(struct packet_body *items);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct PacketBody\n{\n\tint len;\n}"), "%s", code);
	assert(code.contains("PacketBody* active_body;"), "%s", code);
	assert(code.contains("PacketBody[*] bodies;"), "%s", code);
	assert(code.contains("extern fn void send_bodies(PacketBody* items) @cname(\"send_bodies\");"), "%s", code);
}

fn void test_pointer_array_field_mapping()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_util.h",
		.module_name = "test_util"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct util_struct { int reserved0[2]; void *reserved1[2]; int *ptrs[4]; };`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("int[2] reserved0;"), "%s", code);
	assert(code.contains("void*[2] reserved1;"), "%s", code);
	assert(!code.contains("void[2]*"), "%s", code);
	assert(code.contains("int*[4] ptrs;"), "%s", code);
	assert(!code.contains("int[4]* ptrs;"), "%s", code);
}

fn void test_function_name_collision_deduplication()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "lz4hc.h",
		.module_name = "lz4hc"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
int LZ4_compress_HC(const char *src, char *dst, int src_size, int dst_capacity, int level);
int LZ4_compressHC(const char *src, char *dst, int src_size);
`, opts);

	test::eq(tu.functions.len(), 2);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn int lz4_compress_hc("), "%s", code);
	assert(code.contains("@cname(\"LZ4_compress_HC\");"), "%s", code);
	assert(code.contains("extern fn int lz4_compress_hc_2("), "%s", code);
	assert(code.contains("@cname(\"LZ4_compressHC\");"), "%s", code);
}

fn void test_duplicate_parameter_names_deduplication()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_dup_params.h",
		.module_name = "test_dup_params"
	};
	CTranslationUnit tu;
	parse_header(&tu, `void calc(double *work, int *Work);`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("double* work, int* work_2"), "%s", code);
	assert(!code.contains("int* work)"), "%s", code);
}

fn void test_main_function_sanitization()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "cuse_lowlevel.h",
		.module_name = "cuse_lowlevel"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
int cuse_lowlevel_main(int argc, char **argv, void *userdata);
int main(int argc, char **argv);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn int cuse_lowlevel_main(int argc, char** argv, void* userdata) @cname(\"cuse_lowlevel_main\");"), "%s", code);
	assert(code.contains("extern fn int main_(int argc, char** argv) @cname(\"main\");"), "%s", code);
	assert(!code.contains("fn int main("), "%s", code);
}

fn void test_invalid_void_field_degrades_struct_to_opaque()
{
	String mock_json = `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"name": "scalar_group",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "scalar_group.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "lbound",
						"isInvalid": true,
						"type": { "qualType": "void" }
					},
					{
						"kind": "FieldDecl",
						"name": "ubound",
						"isInvalid": true,
						"type": { "qualType": "void" }
					}
				]
			}
		]
	}
	`;

	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "scalar_group.h",
		.module_name = "scalar_group"
	};

	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("typedef ScalarGroup = void;"));
	assert(!code.contains("void lbound;"));
	assert(!code.contains("void* lbound;"));
}

fn void test_non_last_flexible_array_member_removal()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "aio.h",
		.module_name = "aio"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct aiocb { long aio_offset; char __pad[0]; int aio_reqprio; };`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct Aiocb\n{"), "%s", code);
	assert(code.contains("CLong aio_offset;"), "%s", code);
	assert(!code.contains("__pad"), "%s", code);
	assert(code.contains("int aio_reqprio;"), "%s", code);
}

fn void test_single_flexible_array_member_struct_degrades_to_opaque()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "vscard_common.h",
		.module_name = "vscard_common"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct VSCMsgReaderAdd { uint8_t name[0]; };`, opts, included: `typedef unsigned char uint8_t;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("typedef VSCMsgReaderAdd = void;"), "%s", code);
	assert(!code.contains("char[*] name;"), "%s", code);
}

fn void test_enum_variant_case_collision_deduplication()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "Mode.h",
		.module_name = "mode"
	};
	CTranslationUnit tu;
	parse_header(&tu, `enum imaging_mode { IMAGING_MODE_L, IMAGING_MODE_LA, IMAGING_MODE_LAB, IMAGING_MODE_La };`, opts);

	test::eq(tu.enums.len(), 1);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("\tLA,\n"), "%s", code);
	assert(code.contains("\tLAB,\n"), "%s", code);
	assert(code.contains("\tLA_2"), "%s", code);
}

fn void test_struct_name_matching_primitive_c3_type()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "raymath.h",
		.module_name = "raymath"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct float3 { float v[3]; };
struct float16 { float v[16]; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct Float3\n{"), "%s", code);
	assert(code.contains("struct Float16\n{"), "%s", code);
	assert(!code.contains("struct float16"), "%s", code);
}

fn void test_unsized_array_in_typedef_emits_its_element()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_buf.h",
		.module_name = "test_buf"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef char Buffer[0];
typedef char UnsizedBuffer[];
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias Buffer = char;"), "%s", code);
	assert(code.contains("alias UnsizedBuffer = char;"), "%s", code);
}

fn void test_struct_with_fam_embedded_as_non_last_member()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "x_tables.h",
		.module_name = "x_tables"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct xt_entry_target { unsigned short target_size; unsigned char data[]; };
struct xt_standard_target { struct xt_entry_target target; int verdict; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct XtEntryTarget\n{\n\tushort target_size;\n}"), "%s", code);
	assert(!code.contains("char[*] data;"), "%s", code);
	assert(code.contains("struct XtStandardTarget\n{\n\tXtEntryTarget target;\n\tint verdict;\n}"), "%s", code);
}

fn void test_enum_and_struct_name_collision_deduplication()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "modules.h", .module_name = "modules" };
	CTranslationUnit tu;
	parse_header(&tu, `
typedef enum { ENC_UNKNOWN, ENC_UTF_8 } stemmer_encoding;
struct stemmer_encoding { const char *name; };
`, opts);

	test::eq(tu.enums.len(), 1);
	test::eq(tu.structs.len(), 1);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("enum StemmerEncoding\n{\n\tUNKNOWN,\n\tUTF_8\n}"), "%s", code);
	assert(code.contains("struct _StemmerEncoding\n{\n\tZString name;\n}"), "%s", code);
}

fn void test_extern_variables_emission()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_ffi.h",
		.module_name = "test_ffi"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct _ffi_type { size_t size; };
typedef struct _ffi_type ffi_type;
extern ffi_type ffi_type_void;
`, opts, included: `typedef unsigned long size_t;`);

	test::eq(tu.variables.len(), 1);
	test::eq(tu.variables.get(0).c3_name, "ffi_type_void");
	test::eq(tu.variables.get(0).type.name, "FfiType");

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("extern FfiType ffi_type_void @cname(\"ffi_type_void\");"), "%s", code);
}

fn void test_elaborated_type_anonymous_struct_and_enum()
{
	BindgenOptions opts = {
		.header_path = "test_elab.h",
		.module_name = "test_elab"
	};
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"id": "0xrec01",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "test_elab.h" },
				"inner": [
					{ "kind": "FieldDecl", "name": "val", "type": { "qualType": "int" } }
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "anon_cif",
				"loc": { "file": "test_elab.h" },
				"type": { "qualType": "struct anon_cif" },
				"inner": [
					{
						"kind": "ElaboratedType",
						"ownedTagDecl": { "id": "0xrec01", "kind": "RecordDecl", "name": "" },
						"inner": [
							{ "kind": "RecordType", "decl": { "id": "0xrec01", "kind": "RecordDecl", "name": "" } }
						]
					}
				]
			},
			{
				"kind": "EnumDecl",
				"id": "0xenum01",
				"loc": { "file": "test_elab.h" },
				"inner": [
					{ "kind": "EnumConstantDecl", "name": "STATUS_OK" }
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "anon_status",
				"loc": { "file": "test_elab.h" },
				"type": { "qualType": "enum anon_status" },
				"inner": [
					{
						"kind": "ElaboratedType",
						"ownedTagDecl": { "id": "0xenum01", "kind": "EnumDecl", "name": "" },
						"inner": [
							{ "kind": "EnumType", "decl": { "id": "0xenum01", "kind": "EnumDecl", "name": "" } }
						]
					}
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "alias_to_cif",
				"loc": { "file": "test_elab.h" },
				"type": { "qualType": "anon_cif" },
				"inner": [
					{
						"kind": "ElaboratedType",
						"inner": [
							{
								"kind": "TypedefType",
								"decl": { "id": "0xtd01", "kind": "TypedefDecl", "name": "anon_cif" }
							}
						]
					}
				]
			}
		]
	}
	`, opts);

	test::eq(tu.structs.len(), 1);
	test::eq(tu.structs.get(0).c3_name, "AnonCif");
	test::eq(tu.structs.get(0).fields.len(), 1);

	test::eq(tu.enums.len(), 1);
	test::eq(tu.enums.get(0).c3_name, "AnonStatus");

	test::eq(tu.typedefs.len(), 1);
	test::eq(tu.typedefs.get(0).c3_name, "AliasToCif");

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct AnonCif\n{\n\tint val;\n}"), "%s", code);
	assert(code.contains("enum AnonStatus\n{\n\tSTATUS_OK\n}"), "%s", code);
	assert(code.contains("alias AliasToCif = AnonCif;"), "%s", code);
}

fn void test_invalid_typedef_and_struct_name_collision()
{
	String mock_json = `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"name": "_AgAccount",
				"tagUsed": "struct",
				"loc": { "file": "ag-types.h" }
			},
			{
				"kind": "TypedefDecl",
				"name": "AgAccount",
				"isInvalid": true,
				"loc": { "file": "ag-types.h" },
				"type": { "qualType": "int" }
			},
			{
				"kind": "FunctionDecl",
				"name": "ag_account_get_manager",
				"loc": { "file": "ag-account.h" },
				"type": { "qualType": "AgManager *(AgAccount *)" },
				"inner": [
					{ "kind": "ParmVarDecl", "name": "account", "type": { "qualType": "AgAccount *" } }
				]
			}
		]
	}
	`;

	ClangNode root = json::unmarshal(tmem, mock_json, ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "ag-account.h",
		.module_name = "ag_account"
	};

	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("typedef AgAccount = void;"));
	assert(!code.contains("struct AgAccount_2"));
	assert(!code.contains("alias AgAccount = int;"));
	assert(code.contains("extern fn AgManager* get_manager(AgAccount* account) @cname(\"ag_account_get_manager\");"));
}

fn void test_function_with_trailing_calling_convention_attribute()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_calling_convention", `
typedef long HRESULT;
HRESULT D3D10CreateDevice1(void *adapter) __attribute__((ms_abi));
`, "x86_64-pc-linux-gnu")!!;
	assert(code.contains("extern fn Hresult d3d10_create_device1(void* adapter) @cname(\"D3D10CreateDevice1\");"), "%s", code);
	assert(!code.contains("Attribute"), "%s", code);
}

fn void test_function_and_variable_name_collision()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test_mpd.h",
		.module_name = "test_mpd"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
extern long MPD_MINALLOC;
void mpd_minalloc(void *result);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("extern fn void mpd_minalloc(void* result) @cname(\"mpd_minalloc\");"), "%s", code);
	assert(code.contains("extern CLong mpd_minalloc_2 @cname(\"MPD_MINALLOC\");"), "%s", code);
}

fn void test_struct_named_uint128_capitalization()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "bluetooth.h",
		.module_name = "bluetooth"
	};
	CTranslationUnit tu;
	parse_header(&tu, `struct uint128 { unsigned char data[16]; };`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct Uint128\n{"), "%s", code);
	assert(!code.contains("struct uint128\n{"), "%s", code);
}

fn void test_anonymous_struct_typedef_named_uint128_t_capitalization()
{
	BindgenOptions opts = {
		.header_path = "bluetooth.h",
		.module_name = "bluetooth"
	};
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"kind": "RecordDecl",
				"id": "0xrec_u128",
				"tagUsed": "struct",
				"completeDefinition": true,
				"loc": { "file": "bluetooth.h" },
				"inner": [
					{
						"kind": "FieldDecl",
						"name": "data",
						"type": { "qualType": "uint8_t[16]" }
					}
				]
			},
			{
				"kind": "TypedefDecl",
				"name": "uint128_t",
				"loc": { "file": "bluetooth.h" },
				"type": { "qualType": "struct uint128_t" },
				"inner": [
					{
						"kind": "ElaboratedType",
						"ownedTagDecl": { "id": "0xrec_u128", "kind": "RecordDecl", "name": "" },
						"inner": [
							{ "kind": "RecordType", "decl": { "id": "0xrec_u128", "kind": "RecordDecl", "name": "" } }
						]
					}
				]
			}
		]
	}
	`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct Uint128\n{"), "%s", code);
	assert(!code.contains("struct uint128\n{"), "%s", code);
}

fn void test_auto_discover_peer_includes() @test
{
	Path? tmp_dir = path::temp_directory(tmem);
	if (catch tmp_dir) return;

	Path mock_sdk = tmp_dir.tappend("mock_sdk_root")!!;
	Path um_dir = mock_sdk.tappend("um")!!;
	Path shared_dir = mock_sdk.tappend("shared")!!;
	Path km_dir = mock_sdk.tappend("km")!!;

	(void)path::mkdir(um_dir, recursive: true);
	(void)path::mkdir(shared_dir, recursive: true);
	(void)path::mkdir(km_dir, recursive: true);
	defer (void)path::rmtree(mock_sdk);

	file::save(um_dir.tappend("target.h")!!, "#pragma once\n")!!;
	file::save(shared_dir.tappend("shared_header.h")!!, "#pragma once\n")!!;
	file::save(km_dir.tappend("km_header.h")!!, "#pragma once\n")!!;

	BindgenOptions opts = {
		.header_path = (String)um_dir.tappend("target.h")!!
	};

	bindgen::auto_discover_peer_includes(&opts);

	bool found_shared = false;
	bool found_km = false;
	foreach (inc : opts.fallback_include_dirs)
	{
		if (inc.contains("shared")) found_shared = true;
		if (inc.contains("km")) found_km = true;
	}

	assert(found_shared);
	assert(found_km);
}

fn void test_self_healing_missing_header_discovery() @test
{
	Path? tmp_dir = path::temp_directory(tmem);
	if (catch tmp_dir) return;

	Path mock_root = tmp_dir.tappend("mock_heal_root")!!;
	Path inc_dir = mock_root.tappend("nested_inc")!!;
	(void)path::mkdir(inc_dir, recursive: true);
	defer (void)path::rmtree(mock_root);

	// Create a header in the nested directory
	file::save(inc_dir.tappend("custom_dependency.h")!!, "typedef int CustomHandle;\n")!!;

	BindgenOptions opts = {
		.header_path = (String)mock_root
	};

	String? found = bindgen::find_missing_header_directory(opts, "custom_dependency.h");
	assert(@ok(found));
	assert(found!!.contains("nested_inc"));
}

fn void test_declarations_of_every_included_header_are_bound() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "portal.h", .module_name = "libportal" };
	CTranslationUnit tu;
	parse_header(&tu, "void libportal_init(void);", opts, included: "void g_object_ref(void *object);");
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("extern fn void init() @cname(\"libportal_init\");"), "%s", code);
	assert(code.contains("extern fn void g_object_ref(void* object) @cname(\"g_object_ref\");"), "%s", code);
}

fn void test_nested_anonymous_struct_and_union_fields() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct Device {
	struct { int channels; } playback;
	union { float *f32; } buffer;
};
union OpParams { struct { int code; } init; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	// The nested anonymous struct and union should generate synthesized record types, not void*
	assert(code.contains("struct DevicePlayback\n{\n\tint channels;\n}"), "%s", code);
	assert(code.contains("DevicePlayback playback;"), "%s", code);
	assert(!code.contains("void* playback;"), "%s", code);

	assert(code.contains("union DeviceBuffer\n{\n\tfloat* f32;\n}"), "%s", code);
	assert(code.contains("DeviceBuffer buffer;"), "%s", code);
	assert(!code.contains("void* buffer;"), "%s", code);

	assert(code.contains("struct OpParamsInit\n{\n\tint code;\n}"), "%s", code);
	assert(code.contains("OpParamsInit init;"), "%s", code);
	assert(!code.contains("void* init;"), "%s", code);
}

fn void test_external_system_record_embedded_by_value_size() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "miniaudio.h",
		.module_name = "miniaudio"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef pthread_mutex_t ma_pthread_mutex_t;
struct ma_event { ma_pthread_mutex_t lock; };
`, opts, included: `typedef union { char __size[40]; } pthread_mutex_t;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	// External types embedded by value in structs must not degrade to an 8-byte dummy stub
	assert(!code.contains("typedef PthreadMutexT = void;"), "%s", code);
	assert(code.contains("char[40]"), "%s", code);
}

fn void test_packed_struct_attribute() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "packed.h", .module_name = "packed" };
	CTranslationUnit tu;
	parse_header(&tu, `struct __attribute__((packed)) PackedRecord { char a; int b; };`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("@packed"), "%s", code);
}

fn void test_aligned_struct_attribute() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "aligned.h", .module_name = "aligned" };
	CTranslationUnit tu;
	parse_header(&tu, `struct __attribute__((aligned(16))) AlignedRecord { long x; long y; };`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("@align(16)"), "%s", code);
}

fn void test_bitfield_struct_emission() @test
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "bitfield.h", .module_name = "bitfield" };
	CTranslationUnit tu;
	parse_header(&tu, `struct BitfieldRecord { unsigned int flag1 : 1; unsigned int flag2 : 3; };`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("bitstruct BitfieldRecord : uint\n{\n\tuint flag1 : 0..0;\n\tuint flag2 : 1..3;\n}"), "%s", code);
}

fn void test_completing_opaque_struct_survives_struct_list_growth()
{
	DString json;
	json.tinit();
	json.append(`{ "kind": "TranslationUnitDecl", "inner": [
		{ "kind": "RecordDecl", "name": "Ctx", "tagUsed": "struct", "completeDefinition": false, "loc": { "file": "test.h" } },`);
	for (int i = 0; i < 15; i++)
	{
		json.appendf(`
		{ "kind": "RecordDecl", "name": "Filler%d", "tagUsed": "struct", "completeDefinition": true, "loc": { "file": "test.h" },
			"inner": [ { "kind": "FieldDecl", "name": "x", "type": { "qualType": "int" } } ] },`, i);
	}
	json.append(`
		{ "kind": "RecordDecl", "name": "Outer", "tagUsed": "struct", "completeDefinition": true, "loc": { "file": "test.h" },
			"inner": [
				{ "kind": "RecordDecl", "name": "Ctx", "tagUsed": "struct", "completeDefinition": true, "loc": { "file": "test.h" },
					"inner": [
						{ "kind": "RecordDecl", "id": "0x1", "tagUsed": "struct", "completeDefinition": true, "loc": { "file": "test.h" },
							"inner": [ { "kind": "FieldDecl", "name": "y", "type": { "qualType": "int" } } ] },
						{ "kind": "FieldDecl", "name": "inner", "type": { "qualType": "struct (unnamed struct at test.h:1:1)" } }
					] },
				{ "kind": "FieldDecl", "name": "ctx", "type": { "qualType": "struct Ctx" } }
			] }
	] }`);

	ClangNode root = json::unmarshal(tmem, json.str_view(), ClangNode)!!;

	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test",
		.type_prefix = ""
	};
	CTranslationUnit tu;
	tu.init(tmem);

	bindgen::parse_clang_ast_json(tmem, &tu, &root, opts);

	test::eq(tu.structs.len(), 18);
	test::eq(tu.structs.get(0).c3_name, "Ctx");
	test::eq(tu.structs.get(0).is_opaque, false);
	test::eq(tu.structs.get(0).fields.len(), 1);
	test::eq(tu.structs.get(16).c3_name, "CtxInner");
}

fn void test_anonymous_enums_emit_inline_constdefs()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
enum { MU_CLIP_PART = 1, MU_CLIP_ALL };
enum { MU_COMMAND_JUMP = 1, MU_COMMAND_CLIP };
enum { FOO = 4, BAR };
typedef enum { K_A, K_B } kind_t;
union mu_Command { int type; };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("constdef MuClip : inline int\n{\n\tPART = 1,\n\tALL = 2\n}"), "%s", code);
	assert(code.contains("constdef MuCommandKind : inline int\n{\n\tJUMP = 1,\n\tCLIP = 2\n}"), "%s", code);
	assert(code.contains("union MuCommand\n{"), "%s", code);
	assert(code.contains("const int FOO = 4;\nconst int BAR = 5;"), "%s", code);
	assert(code.contains("enum KindT\n{\n\tA,\n\tB\n}"), "%s", code);
	assert(!code.contains("constdef K"), "%s", code);
}

fn void test_type_name_keeps_camel_case_segments()
{
	test::eq(bindgen::sanitize_c3_type_name(tmem, "mu_PoolItem", ""), "MuPoolItem");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "mu_BaseCommand", ""), "MuBaseCommand");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "mu_Context", ""), "MuContext");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "SDL_Window", ""), "SdlWindow");
	test::eq(bindgen::sanitize_c3_type_name(tmem, "sqlite3_stmt", ""), "Sqlite3Stmt");
}

fn void test_typedef_names_kept_for_values()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test",
		.strip_func_prefix = "mu_"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef unsigned int mu_Id;
typedef void *mu_Font;
typedef float mu_Real;
struct mu_Style { mu_Id hover; mu_Font font; __u32 ext; };
void mu_set(mu_Id id, mu_Real low);
`, opts, included: `typedef unsigned int __u32;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("\tMuId hover;\n"), "%s", code);
	assert(code.contains("\tMuFont font;\n"), "%s", code);
	assert(code.contains("\tU32_t ext;\n"), "%s", code);
	assert(code.contains("extern fn void set(MuId id, MuReal low)"), "%s", code);
}

fn void test_function_pointer_fields_emit_typed_aliases()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef void *mu_Font;
struct mu_Context {
	int (*text_width)(mu_Font, const char *, int);
	void (*draw_frame)(mu_Context *, int);
	void (**chain)(void);
};
`, opts, included: `typedef struct mu_Context mu_Context;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias MuContextTextWidthFn = fn int(MuFont, ZString, int);"), "%s", code);
	assert(code.contains("alias MuContextDrawFrameFn = fn void(MuContext*, int);"), "%s", code);
	assert(code.contains("\tMuContextTextWidthFn text_width;\n"), "%s", code);
	assert(code.contains("\tMuContextDrawFrameFn draw_frame;\n"), "%s", code);
	assert(code.contains("alias MuContextChainFn = fn void();") && code.contains("\tMuContextChainFn* chain;\n"), "%s", code);
}

fn void test_object_like_macros_are_collected_for_probing()
{
	String preprocessed = `# 1 "<built-in>" 1
#define __STDC__ 1
# 1 "/inc/test.h" 1
#define TEST_H
#define MU_COMMANDLIST_SIZE (256 * 1024)
#define MU_MAX_WIDTHS 16
#define MU_REAL float
#define mu_min(a, b) ((a) < (b) ? (a) : (b))
#define MU_OPEN {
#define MU_TEXT "(unbalanced"
#define _MU_PRIVATE 1
#define MU_ANON 3
#define MU_MAX_WIDTHS 32
# 1 "/usr/include/other.h" 1
#define OTHER_SIZE 8
`;

	BindgenOptions opts = {
		.header_path = "/inc/test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	tu.init(tmem);
	tu.constants.push({ .name = "MU_ANON", .value = "3", .c3_type = "int" });

	ConstantSource[] macros = bindgen::collect_constant_sources(tmem, &tu, preprocessed);

	test::eq(macros.len, 7);
	test::eq(macros[0].name, "MU_COMMANDLIST_SIZE");
	test::eq(macros[0].body, "(256 * 1024)");
	test::eq(macros[1].name, "MU_MAX_WIDTHS");
	test::eq(macros[1].body, "32");
	test::eq(macros[2].name, "MU_REAL");
	test::eq(macros[3].name, "MU_TEXT");
	test::eq(macros[4].name, "_MU_PRIVATE");
}

fn void test_macros_get_c3_constant_names()
{
	if (!clang_available()) return;
	String header = `
		#define maxItems 11
		#define MAX_ITEMS 10
		#define max_items 12
		#define kVersion "1.2"
		#define _POSIX_LIKE 200809
		#define __names_defined 1
		#define ratio 0.5f
		#define printer print
		#define boolean _Bool
		#define nothing
		#define call(x) (x)
		#define loop do {} while (0)
		int print(const char *text);
	`;
	String code = bindings_of_header("c3_ls_macro_names", header)!!;
	String[*] expected = {
		"const int MAX_ITEMS = 10;",
		"const int MAX_ITEMS_2 = 11;",
		"const int MAX_ITEMS_3 = 12;",
		"const ZString K_VERSION = \"1.2\";",
		"const int _POSIX_LIKE = 200809;",
		"const int __NAMES_DEFINED = 1;",
		"const float RATIO = 0.5f;",
	};
	foreach (constant : expected) assert(code.contains(constant), "missing '%s' in:\n%s", constant, code);
	sz count;
	foreach (line : code.tsplit("\n")) if (line.starts_with("const ")) count++;
	assert(count == expected.len, "%s", code);
}

fn void test_constants_have_the_values_of_c()
{
	if (!clang_available()) return;
	String header = `
		typedef void (*callback)(void *);
		typedef struct { unsigned char r, g; } Color;
		struct mixed { char tag; double real; const char *name; union { int whole; float part; } value; };
		int function(int);
		extern int variable;
		#define FLAG 0x4000
		#define PERMS 0755
		#define MASK 0xFFu
		#define RESERVED (0xFF000000 & (~0x01000000))
		#define PI 3.14159265358979323846f
		#define DEG2RAD (PI/180.0f)
		#define BIG (1ULL << 40)
		#define NEG (-30799)
		#define MIX (FLAG | 3 << 2)
		#define NAME "a\tb" "\"\\"
		#define SIGNATURE "\033Lua\0"
		#define CH 'x'
		#define RED ((Color){ 230, 41 })
		#define LESS (1 < 2)
		#define PICK (sizeof(Color) == 2 ? 10 : 20)
		#define NIL ((void*)0)
		#define QUARTER (1.0 / 4)
		#define LARGEST 3.40282347e+38F
		#define ENDLESS (-__builtin_inff())
		#define UNDEFINED __builtin_nan("")
		#define THIRD (1.0f / 3)
		#define BROKEN int int
		#define KEYWORD struct
		#define LIST 1, 2, 840
		#define UNKNOWN missing
		#define MISSPELLED FLAGG
		#define CALLED function(1)
		#define READ variable
		#define TRANSIENT ((callback)1)
		#define REAL float
		#define HERE __FILE__
		#define LINE __LINE__
		static const int first = 4;
		static const int second = first * 2;
		static const unsigned long long kMaxSize = -1;
		static const char title[] = "text";
		static const char raw[2] = { 'a', 'b' };
		static const unsigned char bytes[2] = "\xff";
		static const int sparse[40] = { 9, 8 };
		static const char *const words[] = { "one", 0 };
		static const struct mixed both = { 'c', 0.5, "n", { .part = 2 } };
		static const struct mixed partial = { 'c' };
		static const long long wrapped[] = { 0xFFFFFFFFFFFFFFFF, -1 };
		static const _Bool yes = 5;
		static const int computed[] = { 1 << 4, ~0, sizeof(Color), 5 / 2, 3 > 2, !0, 1 ? 7 : 8 };
		static const unsigned char blob[] = { 0xff, 'a', 1 + 2, sizeof(int) };
		static const double widened[] = { 1, 1.0f / 3, -0.0 };
		static int counter = 3;
		static const char *movable = "m";
	`;
	String code = bindings_of_header("c3_ls_constants", header, "x86_64-pc-linux-gnu")!!;
	foreach (expected : (String[]) {
		"int FLAG = 0x4000", "int PERMS = 0o755", "uint MASK = 0xFF", "uint RESERVED = 4261412864",
		"float PI = 3.14159265358979323846f", "float DEG2RAD = 0.017453292f", "ulong BIG = 1099511627776",
		"int NEG = -30799", "int MIX = 16396", `ZString NAME = "a\tb\"\\"`, `ZString SIGNATURE = "\x1bLua\x00"`,
		"int CH = 120", "Color RED = { 230, 41 }", "int LESS = 1", "int PICK = 10",
		"double QUARTER = 0.25", "int FIRST = 4", "int SECOND = 8", "ulong K_MAX_SIZE = 18446744073709551615",
		`ZString TITLE = "text"`, "char[2] RAW = { 97, 98 }", `char[2] BYTES = "\xff"`,
		"int[40] SPARSE = { [0] = 9, [1] = 8 }", `ZString[2] WORDS = { "one", null }`,
		`Mixed BOTH = { 99, 0.5, "n", { .part = 2.0f } }`, "Mixed PARTIAL = { 99, {}, {}, {} }", "long[2] WRAPPED = { -1, -1 }", "bool YES = true",
		"float LARGEST = 3.40282347e+38f", "float ENDLESS = -float::inf", "double UNDEFINED = double::nan", "float THIRD = 0.33333334f",
		"int[7] COMPUTED = { 16, -1, 2, 2, 1, 1, 7 }", "char[4] BLOB = { 255, 97, 3, 4 }",
		"double[3] WIDENED = { 1.0, 0.3333333432674408, -0.0 }"
	})
	{
		assert(code.contains(string::tformat("const %s;\n", expected)), "%s in:\n%s", expected, code);
	}
	foreach (name : (String[]) { "BROKEN", "KEYWORD", "LIST", "UNKNOWN", "MISSPELLED", "CALLED", "READ", "REAL", "HERE", "LINE", "COUNTER", "MOVABLE" })
	{
		assert(!code.contains(string::tformat(" %s = ", name)), "%s in:\n%s", name, code);
	}
}

fn void test_pointer_constants_have_the_addresses_of_c()
{
	if (!clang_available()) return;
	String header = `
		typedef void (*destructor)(void *);
		typedef void *HANDLE;
		struct item { int x; };
		struct table { HANDLE handle; destructor done; };
		extern int variable;
		#define NIL ((void *)0)
		#define NO_NAME ((const char *)0)
		#define NO_ITEM ((struct item *)0)
		#define STATIC ((destructor)0)
		#define TRANSIENT ((destructor)-1)
		#define INVALID ((HANDLE)(long long)-1)
		#define SPECIAL ((HANDLE)-2)
		#define REGISTERS ((volatile unsigned int *)0x4000)
		#define ADDRESS (&variable)
		static const destructor keep = (destructor)-1;
		static const struct table defaults = { (HANDLE)-1, 0 };
	`;
	foreach (target : (String[]) { "x86_64-pc-linux-gnu", "i386-pc-linux-gnu", "x86_64-pc-windows-msvc" })
	{
		String code = bindings_of_header("c3_ls_pointer_constants", header, target)!!;
		foreach (expected : (String[]) {
			"void* NIL = null", "ZString NO_NAME = null", "Item* NO_ITEM = null", "Destructor STATIC = null",
			"Destructor TRANSIENT = (Destructor)uptr::max", "Handle INVALID = (Handle)uptr::max", "Handle SPECIAL = (Handle)(uptr)(-2)",
			"uint* REGISTERS = (uint*)(uptr)(16384)", "Destructor KEEP = (Destructor)uptr::max",
			"Table DEFAULTS = { (Handle)uptr::max, null }"
		})
		{
			assert(code.contains(string::tformat("const %s;\n", expected)), "%s for %s in:\n%s", expected, target, code);
		}
		assert(!code.contains(" ADDRESS = "), "%s", code);
	}
}

fn void test_function_pointer_returning_function_pointer()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
struct sqlite3_vfs {
	void (*(*xDlSym)(sqlite3_vfs *, void *, const char *))(void);
	int (*xPlain)(int, const char *);
};
`, opts, included: `typedef struct sqlite3_vfs sqlite3_vfs;`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias Sqlite3VfsXDlSymReturnFn = fn void();"), "%s", code);
	assert(code.contains("alias Sqlite3VfsXDlSymFn = fn Sqlite3VfsXDlSymReturnFn(Sqlite3Vfs*, void*, ZString);"), "%s", code);
	assert(code.contains("alias Sqlite3VfsXPlainFn = fn int(int, ZString);"), "%s", code);
}

fn void test_typedef_references_resolve_to_emitted_aliases()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef int64_t Sint64;
typedef Sint64 SDL_Time;
typedef mode_t my_mode_t;
typedef void assert_func(int, const char *);
int set_assert(assert_func *func);
struct SDL_IOStreamInterface { int (*size)(void *); assert_func *on_assert; };
void vlog(const char *fmt, struct __va_list_tag *args);
`, opts, included: `
typedef unsigned int __mode_t;
typedef __mode_t mode_t;
typedef long int64_t;
struct __va_list_tag;
`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias SdlTime = Sint64;\n"), "%s", code);
	assert(code.contains("alias MyModeT = ModeT;\n"), "%s", code);
	assert(code.contains("alias ModeT = uint;\n"), "%s", code);
	assert(code.contains("extern fn int set_assert(AssertFunc func)"), "%s", code);
	assert(code.contains("alias SdlIOStreamInterfaceSizeFn = fn int(void*);\n"), "%s", code);
	assert(code.contains("\tSdlIOStreamInterfaceSizeFn size;\n"), "%s", code);
	assert(code.contains("\tAssertFunc on_assert;\n"), "%s", code);
	assert(code.contains("extern fn void vlog(ZString fmt, CVaList args)"), "%s", code);
}

fn void test_named_enum_values_drop_common_prefix()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
enum MDB_cursor_op { MDB_FIRST, MDB_FIRST_DUP };
enum SDL_Scancode { SDL_SCANCODE_A, SDL_SCANCODE_1 };
enum Key { KEY_A, KEY_1 };
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("enum MdbCursorOp\n{\n\tFIRST,\n\tFIRST_DUP\n}"), "%s", code);
	assert(code.contains("enum SdlScancode\n{\n\tSCANCODE_A,\n\tSCANCODE_1\n}"), "%s", code);
	assert(code.contains("enum Key\n{\n\tKEY_A,\n\tKEY_1\n}"), "%s", code);
}

fn void test_pointer_typedef_sharing_tag_name_keeps_both_types()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef struct _Handle *Handle;
Handle handle_open(void);
void handle_use(struct _Handle *h);
typedef struct Thing Thing;
Thing *thing_make(void);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("typedef _Handle = void;\n"), "%s", code);
	assert(code.contains("alias Handle = _Handle*;\n"), "%s", code);
	assert(code.contains("extern fn Handle handle_open()"), "%s", code);
	assert(code.contains("extern fn void handle_use(_Handle* h)"), "%s", code);
	assert(code.contains("typedef Thing = void;\n"), "%s", code);
	assert(code.contains("extern fn Thing* thing_make()"), "%s", code);
}

fn void test_clang_output_with_large_stderr_does_not_block() @feat(POSIX)
{
	posix_signal::alarm(30);
	defer posix_signal::alarm(0);
	DString source;
	source.tinit();
	for (int i = 0; i < 3000; i++)
	{
		source.appendf("#define BAD_%d int int\nstatic const __auto_type probe_%d = (BAD_%d);\nstatic const int good_%d = %d;\n", i, i, i, i, i);
	}
	Path dir = path::temp_directory(tmem)!!;
	String header = (String)dir.tappend("c3_ls_large_stderr_probe.c")!!;
	file::save(header, source.str_view())!!;
	defer (void)file::delete(header);

	BindgenOptions opts = { .header_path = header };
	String? out = bindgen::run_clang(tmem, opts, { "-Xclang", "-ast-dump=json", "-fsyntax-only", "-ferror-limit=0" });
	if (catch out) return;

	assert(out.starts_with("{"));
	assert(out.contains("good_2999"));
	(void)json::unmarshal(tmem, out, ClangNode)!!;
}

<*
 Whether clang can be started, which the tests that run the full bindgen need.
*>
macro bool clang_available() @local
{
	Process? proc = process::spawn({ "clang", "--version" });
	if (catch proc) return false;
	defer (void)proc.destroy();
	return (proc.join() ?? 1) == 0;
}

macro void save_test_file(Path dir, String name, String content) @local
{
	path::mkdir(dir, recursive: true)!!;
	file::save(dir.tappend(name)!!, content)!!;
}

<*
 A minimal Windows Kits layout: `um_name` in um/, shared/WinApiFamily.h, and ucrt/corecrt.h, which
 includes the MSVC CRT's vcruntime.h.
*>
macro void save_fake_kit(Path kit, String um_name, String um_header) @local
{
	save_test_file(kit.tappend("um")!!, um_name, um_header);
	save_test_file(kit.tappend("shared")!!, "WinApiFamily.h", "#define KIT_FAMILY 1\n");
	save_test_file(kit.tappend("ucrt")!!, "corecrt.h", "#include <vcruntime.h>\n");
}

<*
 Runs the body with C3_MSVC_SDK pointing at an SDK whose include/crt holds vcruntime.h.
*>
macro void @with_fake_msvc_sdk(Path sdk; @body) @local
{
	save_test_file(sdk.tappend("include", "crt")!!, "vcruntime.h", "typedef unsigned long long kit_size_t;\n");
	String? old_sdk = env::tget_var("C3_MSVC_SDK");
	env::set_var("C3_MSVC_SDK", (String)sdk);
	defer
	{
		if (try old_sdk) env::set_var("C3_MSVC_SDK", old_sdk);
		if (catch old_sdk) env::clear_var("C3_MSVC_SDK");
	}
	@body();
}

<*
 Bindings generated for `header`, with `include_dirs`, by the full bindgen.
*>
macro String generate_bindings(Path root, Path header, String[] include_dirs = {}) @local
{
	String output = (String)root.tappend("bindings.c3")!!;
	BindgenOptions opts = { .header_path = (String)header, .output_path = output, .module_name = "bindings", .include_dirs = include_dirs };
	test::eq(bindgen::run_bindgen(opts), 0);
	return (String)file::load_temp(output)!!;
}

const String MSVC_ONLY_RECORD = `
typedef struct {
	long l;
#ifdef _MSC_VER
	int msvc_only;
#endif
} UserRecord;
`;
const String MSVC_ONLY_RECORD_C3 = "struct UserRecord\n{\n\tCLong l;\n\tint msvc_only;\n}";

fn void test_windows_kit_header_uses_msvc_target_and_kit_includes()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_kit")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path kit = root.tappend("Include", "10.0.1.0")!!;
	save_test_file(kit.tappend("um")!!, "KitPeer.h", "typedef struct { int a; } KitPeer;\n");
	save_fake_kit(kit, "Kit.h", `
#include <KitPeer.h>
#include <winapifamily.h>
#include <corecrt.h>
typedef struct {
	long l;
	kit_size_t n;
#ifdef _MSC_VER
	int msvc_only;
#endif
} KitRecord;
`);

	@with_fake_msvc_sdk(root.tappend("msvc_sdk")!!)
	{
		String code = generate_bindings(root, kit.tappend("um", "Kit.h")!!);
		assert(code.contains("struct KitRecord\n{\n\tCLong l;\n\tKitSizeT n;\n\tint msvc_only;\n}"), "%s", code);
		assert(code.contains("struct KitPeer\n{\n\tint a;\n}"), "%s", code);
	};
}

fn void test_kernel_header_uses_km_includes_and_arch_define()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_kit_km")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path kit = root.tappend("Include", "10.0.1.0")!!;
	save_test_file(kit.tappend("shared")!!, "NtDef.h", "typedef long NTSTATUS;\n");
	save_test_file(kit.tappend("km", "crt")!!, "excpt.h", "typedef int EXCEPTION_DISPOSITION;\n");
	save_test_file(kit.tappend("km")!!, "Drv.h", `
#include <ntdef.h>
#include <excpt.h>
typedef struct {
	NTSTATUS status;
	EXCEPTION_DISPOSITION disposition;
#if defined(_AMD64_) && defined(_KERNEL_MODE)
	int kernel_x64;
#endif
} DrvRecord;
`);

	String code = generate_bindings(root, kit.tappend("km", "Drv.h")!!);
	assert(code.contains("struct DrvRecord\n{\n\tNtstatus status;\n\tExceptionDisposition disposition;\n\tint kernel_x64;\n}"), "%s", code);
}

fn void test_long_bitfield_storage_follows_target_long_width()
{
	if (!clang_available()) return;
	String header = "struct bits { unsigned long a : 5; unsigned long b : 3; };\n";
	String code = bindings_of_header("c3_ls_long_bitfields", header, "x86_64-pc-windows-msvc")!!;
	assert(code.contains("bitstruct Bits : uint"), "%s", code);
	code = bindings_of_header("c3_ls_long_bitfields", header, "x86_64-pc-linux-gnu")!!;
	assert(code.contains("bitstruct Bits : ulong"), "%s", code);
}

fn void test_target_names_map_to_c3c_triples()
{
	test::eq(bindgen::target_triple("windows-x64")!!, "x86_64-pc-windows-msvc");
	test::eq(bindgen::target_triple("windows-aarch64")!!, "aarch64-pc-windows-msvc");
	test::eq(bindgen::target_triple("linux-aarch64")!!, "aarch64-unknown-linux-gnu");
	test::eq(bindgen::target_triple("macos-aarch64")!!, "aarch64-apple-macosx");
	assert(@catch(bindgen::target_triple("windows-arm")) == bindgen::UNKNOWN_TARGET);
	assert(bindgen::target_names().contains("windows-aarch64"));
}

fn void test_kernel_header_arch_define_follows_target()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_kit_km_arm64")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path kit = root.tappend("Include", "10.0.1.0")!!;
	save_test_file(kit.tappend("shared")!!, "ntdef.h", "");
	save_test_file(kit.tappend("km", "crt")!!, "excpt.h", "");
	save_test_file(kit.tappend("km")!!, "Drv.h", `
typedef struct {
	int always;
#ifdef _ARM64_
	int arm64_only;
#endif
#ifdef _AMD64_
	int amd64_only;
#endif
} DrvRecord;
`);

	String output = (String)root.tappend("bindings.c3")!!;
	BindgenOptions opts = { .header_path = (String)kit.tappend("km", "Drv.h")!!, .output_path = output, .module_name = "bindings", .target = bindgen::target_triple("windows-aarch64")!! };
	test::eq(bindgen::run_bindgen(opts), 0);
	String code = (String)file::load_temp(output)!!;
	assert(code.contains("struct DrvRecord\n{\n\tint always;\n\tint arm64_only;\n}"), "%s", code);
}

fn void test_missing_windows_h_with_windows_target_falls_back_to_c3c_msvc_sdk()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_h_fallback_target")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path sdk = root.tappend("msvc_sdk")!!;
	save_fake_kit(sdk.tappend("include", "arm64")!!, "Windows.h", "#include <corecrt.h>\ntypedef int FAKE_KIT_INT;\n");
	save_test_file(root.tappend("user")!!, "user.h", "#include <windows.h>\ntypedef struct { FAKE_KIT_INT k; } KitUser;\n");

	@with_fake_msvc_sdk(sdk)
	{
		String output = (String)root.tappend("bindings.c3")!!;
		BindgenOptions opts = { .header_path = (String)root.tappend("user", "user.h")!!, .output_path = output, .module_name = "bindings", .target = bindgen::target_triple("windows-aarch64")!! };
		test::eq(bindgen::run_bindgen(opts), 0);
		String code = (String)file::load_temp(output)!!;
		assert(code.contains("struct KitUser\n{\n\tFakeKitInt k;\n}"), "%s", code);
	};
}

fn void test_msvc_bitfields_use_declared_type_storage_units()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_msvc_bitfields", `
#pragma pack(push, 1)
struct arm_err { unsigned short v; unsigned char a : 2; unsigned char b : 4; unsigned char c : 3; unsigned long long r : 35; };
#pragma pack(pop)
#pragma pack(push, 2)
struct pack2 { char c; unsigned int x : 3; };
#pragma pack(pop)
#pragma pack(push, 4)
struct pack4 { unsigned int x : 1; unsigned int y : 1; };
#pragma pack(pop)
struct mixed { unsigned char a : 4; unsigned short b : 4; };
struct two_units { int a : 7; int b : 25; int c : 1; };
`, bindgen::target_triple("windows-x64")!!)!!;

	assert(code.contains("struct ArmErr @packed\n{\n\tushort v;\n\tbitstruct bits : char[10]\n\t{\n\t\tchar a : 0..1;\n\t\tchar b : 2..5;\n\t\tchar c : 8..10;\n\t\tulong r : 16..50;\n\t}\n}"), "%s", code);
	assert(code.contains("struct Pack2 @align(2)\n{\n\tchar c;\n\tbitstruct bits : char[5]\n\t{\n\t\tuint x : 8..10;\n\t}\n}"), "%s", code);
	assert(code.contains("bitstruct Pack4 : uint\n{\n\tuint x : 0..0;\n\tuint y : 1..1;\n}"), "%s", code);
	assert(code.contains("bitstruct Mixed : uint @align(2)\n{\n\tchar a : 0..3;\n\tushort b : 16..19;\n}"), "%s", code);
	assert(code.contains("bitstruct TwoUnits : ulong @align(4)\n{\n\tint a : 0..6;\n\tint b : 7..31;\n\tint c : 32..32;\n}"), "%s", code);
}

fn void test_tag_named_like_typedef_of_other_record_keeps_underscore()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_tag_typedef_collision", `
typedef struct _IMAGE_OPTIONAL_HEADER { int a; } IMAGE_OPTIONAL_HEADER32;
typedef struct _IMAGE_OPTIONAL_HEADER64 { long long a; } IMAGE_OPTIONAL_HEADER64;
typedef IMAGE_OPTIONAL_HEADER64 IMAGE_OPTIONAL_HEADER;
void use_header(IMAGE_OPTIONAL_HEADER* header, IMAGE_OPTIONAL_HEADER32* header32);
`)!!;
	assert(code.contains("struct _ImageOptionalHeader\n{\n\tint a;\n}"), "%s", code);
	assert(code.contains("alias ImageOptionalHeader = ImageOptionalHeader64;"), "%s", code);
	assert(code.contains("extern fn void use_header(ImageOptionalHeader* header, ImageOptionalHeader32* header32)"), "%s", code);
}

<*
 Clang before 22 wraps a typedef's referenced type in an ElaboratedType, so a typedef of a typedef
 reaches the record through the inner typedef.
*>
fn void test_typedef_of_typedef_through_elaborated_type_is_alias()
{
	BindgenOptions opts = { .header_path = "image.h", .module_name = "image" };
	CTranslationUnit tu;
	parse_ast(&tu, `
	{
		"kind": "TranslationUnitDecl",
		"inner": [
			{
				"id": "0x1", "kind": "RecordDecl", "name": "_HEADER64", "tagUsed": "struct", "completeDefinition": true,
				"loc": { "file": "image.h" },
				"inner": [ { "kind": "FieldDecl", "name": "a", "type": { "qualType": "long long" } } ]
			},
			{
				"id": "0x2", "kind": "TypedefDecl", "name": "HEADER64",
				"loc": { "file": "image.h" },
				"type": { "qualType": "struct _HEADER64" },
				"inner": [ {
					"kind": "ElaboratedType", "type": { "qualType": "struct _HEADER64" }, "ownedTagDecl": { "id": "0x1", "kind": "RecordDecl", "name": "_HEADER64" },
					"inner": [ { "kind": "RecordType", "type": { "qualType": "struct _HEADER64" }, "decl": { "id": "0x1", "kind": "RecordDecl", "name": "_HEADER64" } } ]
				} ]
			},
			{
				"id": "0x3", "kind": "TypedefDecl", "name": "HEADER",
				"loc": { "file": "image.h" },
				"type": { "desugaredQualType": "struct _HEADER64", "qualType": "HEADER64" },
				"inner": [ {
					"kind": "ElaboratedType", "type": { "qualType": "HEADER64" },
					"inner": [ {
						"kind": "TypedefType", "type": { "qualType": "HEADER64" }, "decl": { "id": "0x2", "kind": "TypedefDecl", "name": "HEADER64" },
						"inner": [ {
							"kind": "ElaboratedType", "type": { "qualType": "struct _HEADER64" },
							"inner": [ { "kind": "RecordType", "type": { "qualType": "struct _HEADER64" }, "decl": { "id": "0x1", "kind": "RecordDecl", "name": "_HEADER64" } } ]
						} ]
					} ]
				} ]
			}
		]
	}
	`, opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("struct Header64\n{\n\tlong a;\n}"), "%s", code);
	assert(code.contains("alias Header = Header64;"), "%s", code);
	assert(!code.contains("struct Header\n"), "%s", code);
}

fn void test_anonymous_member_alignment_in_packed_records()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_packed_anonymous_members", `
#pragma pack(push, 8)
typedef struct { union { void* p; int i; }; short vt; } Desc;
#pragma pack(pop)
#pragma pack(push, 2)
typedef struct { char c; union { int i; short s; }; } Pack2;
#pragma pack(pop)
#pragma pack(push, 8)
typedef struct tagVARIANT VARIANT;
struct tagVARIANT { union { struct { short vt; union { long long ll; int i; }; }; double d; }; };
#pragma pack(pop)
`)!!;
	assert(code.contains("union DescField2\n{\n\tvoid* p;\n\tint i;\n}"), "%s", code);
	assert(code.contains("struct Desc\n{\n\tDescField2 _field2;\n\tshort vt;\n}"), "%s", code);
	assert(code.contains("union Pack2Field3 @packed @align(2)\n{\n\tint i;\n\tshort s;\n}"), "%s", code);
	assert(code.contains("struct Pack2\n{\n\tchar c;\n\tPack2Field3 _field3;\n}"), "%s", code);
	assert(code.contains("struct TagVARIANT\n{\n\tTagVARIANTField"), "%s", code);
}

fn void test_windows_kit_found_through_include_dir()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_kit_include_dir")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path kit = root.tappend("Include", "10.0.1.0")!!;
	save_fake_kit(kit, "Kit.h", "#include <corecrt.h>\n");
	save_test_file(root.tappend("user")!!, "user.h", "#include <kit.h>\n" +++ MSVC_ONLY_RECORD);

	@with_fake_msvc_sdk(root.tappend("msvc_sdk")!!)
	{
		String code = generate_bindings(root, root.tappend("user", "user.h")!!, { (String)kit.tappend("um")!! });
		assert(code.contains(MSVC_ONLY_RECORD_C3), "%s", code);
	};
}

fn void test_missing_windows_h_falls_back_to_c3c_msvc_sdk()
{
	if (!clang_available()) return;
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_windows_h_fallback")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	Path sdk = root.tappend("msvc_sdk")!!;
	save_fake_kit(sdk.tappend("include", "x64")!!, "Windows.h", "#include <corecrt.h>\n");
	save_test_file(root.tappend("user")!!, "user.h", "#include <windows.h>\n" +++ MSVC_ONLY_RECORD);

	@with_fake_msvc_sdk(sdk)
	{
		String code = generate_bindings(root, root.tappend("user", "user.h")!!);
		assert(code.contains(MSVC_ONLY_RECORD_C3), "%s", code);
	};
}

fn void test_temp_paths_are_unique_within_one_second()
{
	String first = (String)bindgen::unique_temp_path("c3_bindgen_probe", ".c")!!;
	String second = (String)bindgen::unique_temp_path("c3_bindgen_probe", ".c")!!;
	assert(first != second, "%s", first);
	assert(first.ends_with(".c"), "%s", first);
}

fn void test_msvc_crt_dir_requires_vcruntime_header()
{
	Path root = path::temp_directory(tmem)!!.tappend("c3_ls_msvc_sdk_without_crt")!!;
	(void)path::rmtree(root);
	defer (void)path::rmtree(root);
	path::mkdir(root.tappend("include/crt")!!, recursive: true)!!;

	assert(@catch(bindgen::find_msvc_crt_dir({ (String)root })) == bindgen::MSVC_CRT_NOT_FOUND);
	file::save(root.tappend("include/crt/vcruntime.h")!!, "")!!;
	test::eq(bindgen::find_msvc_crt_dir({ (String)root })!!, (String)root.tappend("include/crt")!!);
}

fn void test_field_alignment_matches_pragma_pack_and_aligned_fields()
{
	if (!clang_available()) return;
	String source = `
#pragma pack(push, 4)
struct pack4 { char c; double d; short s; };
#pragma pack(pop)
#pragma pack(push, 8)
typedef struct { void* p; int x; } noop8;
#pragma pack(pop)
#pragma pack(push, 2)
struct pack2 { char c; struct { char a; int b; } in; };
#pragma pack(pop)
struct over { unsigned char data[64] __attribute__((aligned(8))); };
`;
	String code = bindings_of_header("c3_ls_field_align", source)!!;

	assert(code.contains("struct Pack4 @packed\n{\n\tchar c;\n\tdouble d @align(4);\n\tshort s;\n}"), "%s", code);
	assert(code.contains("struct Noop8\n{\n\tvoid* p;\n\tint x;\n}"), "%s", code);
	assert(code.contains("\tchar a;\n\tint b @align(2);\n}"), "%s", code);
	assert(code.contains("struct Over @align(8)\n{\n\tchar[64] data;\n}"), "%s", code);
}

fn void test_external_typedef_to_underscored_tag()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `void use_handle(ext_alias_t h);`, opts, included: `
typedef struct _ExtHandle *ExtHandle;
typedef struct _ExtHandle *ext_alias_t;
`);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("alias ExtAliasT = _ExtHandle*;\n"), "%s", code);
	assert(code.contains("typedef _ExtHandle = void;\n"), "%s", code);
	assert(code.contains("extern fn void use_handle(ExtAliasT h)"), "%s", code);
}

fn void test_pointer_typedef_to_unnamed_struct_names_the_struct()
{
	if (!clang_available()) return;
	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit tu;
	parse_header(&tu, `
typedef struct { int fd; char *name; } *PrivPtr, *OtherPtr;
int priv_fd(PrivPtr p);
`, opts);

	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);

	assert(code.contains("struct _PrivPtr\n{\n\tint fd;\n\tchar* name;\n}"), "%s", code);
	assert(code.contains("alias PrivPtr = _PrivPtr*;\n"), "%s", code);
	assert(code.contains("alias OtherPtr = _PrivPtr*;\n"), "%s", code);
	assert(code.contains("extern fn int priv_fd(PrivPtr p)"), "%s", code);
	assert(!code.contains("Void"), "%s", code);
}

fn void test_simd_vector_types_map_to_simd_typedefs()
{
	if (!clang_available()) return;
	CTranslationUnit tu;
	tu.init(tmem);

	test::eq(mapped(&tu, "__attribute__((__vector_size__(4 * sizeof(float)))) float"), "SimdFloatx4");
	test::eq(mapped(&tu, "float __attribute__((ext_vector_type(4)))"), "SimdFloatx4");
	test::eq(mapped(&tu, "__attribute__((neon_vector_type(4))) float"), "SimdFloatx4");
	test::eq(mapped(&tu, "__attribute__((__vector_size__(4 * sizeof(int)))) int *"), "SimdIntx4*");
	test::eq(mapped(&tu, "__attribute__((__vector_size__(2 * sizeof(__int128)))) __int128"), "SimdInt128x2");
	test::eq(mapped(&tu, "__attribute__((__vector_size__(2 * sizeof(unsigned __int128)))) unsigned __int128"), "SimdUint128x2");
	test::eq(mapped(&tu, "float __attribute__((ext_vector_type(3)))"), "SimdFloatx4");
	test::eq(mapped(&tu, "__attribute__((__vector_size__(3 * sizeof(float)))) float"), "SimdFloatx4");
	test::eq(mapped(&tu, "double __attribute__((ext_vector_type(3)))"), "SimdDoublex4");
	test::eq(mapped(&tu, "char __attribute__((ext_vector_type(5)))"), "SimdCharx8");
	Type* vector = bindgen::read_c_type(&tu.types, "float __attribute__((ext_vector_type(4)))");
	test::eq(vector.kind, TypeKind.TYPE_VECTOR);
	test::eq(vector.root().name, "float");

	BindgenOptions opts = {
		.header_path = "test.h",
		.module_name = "test"
	};
	CTranslationUnit parsed;
	parse_header(&parsed, `
typedef float float4 __attribute__((ext_vector_type(4)));
typedef __int128 i128x2 __attribute__((__vector_size__(2 * sizeof(__int128))));
struct Particle { char tag; __m128 pos; float4 vel; __attribute__((__vector_size__(2 * sizeof(float)))) float raw; };
__m128 scale(__m128 v, float k);
`, opts, included: `typedef float __m128 __attribute__((__vector_size__(4 * sizeof(float))));`);

	String code = bindgen::emit_c3_bindings(tmem, &parsed, opts);

	assert(code.contains("typedef SimdFloatx4 = float[<4>] @simd;\n"), "%s", code);
	assert(code.contains("typedef SimdFloatx2 = float[<2>] @simd;\n"), "%s", code);
	assert(code.contains("typedef SimdInt128x2 = int128[<2>] @simd;\n"), "%s", code);
	assert(code.contains("alias M128_t = SimdFloatx4;\n"), "%s", code);
	assert(code.contains("alias Float4 = SimdFloatx4;\n"), "%s", code);
	assert(code.contains("alias I128x2 = SimdInt128x2;\n"), "%s", code);
	assert(code.contains("\tM128_t pos;\n\tFloat4 vel;\n\tSimdFloatx2 raw;\n"), "%s", code);
	assert(code.contains("extern fn M128_t scale(M128_t v, float k)"), "%s", code);
	assert(!code.contains("SimdVoid"), "%s", code);
	test::eq(code.index_of("typedef SimdFloatx4") ?? 0, code.rindex_of("typedef SimdFloatx4") ?? 1);
}

fn void test_translation_unit_init_and_free_every_container()
{
	CTranslationUnit tu;
	tu.init(mem);
	$foreach $m : CTranslationUnit::members:
		$if $defined(tu.$m.is_initialized()):
			assert(tu.$m.is_initialized());
			$if $defined(tu.$m.push({})):
				tu.$m.push({});
			$else
				$if $defined(tu.$m.add({})):
					tu.$m.add({});
				$else
					tu.$m.set("x", {});
				$endif
			$endif
		$endif
	$endforeach
	tu.free();
}

fn void test_clang_inherits_environment() => @pool()
{
	$if env::POSIX:
		Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_clang_env_test")!!;
		(void)path::mkdir(dir, true);
		defer (void)path::rmtree(dir);
		String script = (String)dir.tappend("fake_clang")!!;
		file::save(script, "#!/bin/sh\nprintf '%s' \"$CPATH\"\n")!!;
		file::chmod(script, USER_READ | USER_WRITE | USER_EXEC)!!;

		env::set_var("CPATH", "/custom/include");
		defer env::clear_var("CPATH");

		BindgenOptions options = { .clang_path = script, .header_path = "x.h" };
		test::eq(bindgen::run_clang(tmem, options, {})!!, "/custom/include");
	$endif
}

<*
 Runs the whole bindgen on `header` and returns the bindings.
*>
macro String? bindings_of_header(String name, String header, String target = "") @local
{
	Path dir = path::temp_directory(tmem)!!.tappend(name)!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir, "main.h", header);
	String output = (String)dir.tappend("out.c3")!!;
	BindgenOptions options = { .header_path = (String)dir.tappend("main.h")!!, .output_path = output, .target = target };
	if (bindgen::run_bindgen(options) != 0) return NOT_FOUND~;
	return (String)file::load_temp(output);
}

fn void test_header_with_errors_is_rejected()
{
	if (!clang_available()) return;
	assert(!@ok(bindings_of_header("c3_ls_missing_include", "#include <no_such_header.h>\nno_such_type get(void);\n")));
	assert(!@ok(bindings_of_header("c3_ls_unknown_type", "no_such_type get(void);\n")));
	assert(@ok(bindings_of_header("c3_ls_valid_header", "int get(void);\n")));
}

fn void test_enums_are_stored_as_in_c()
{
	if (!clang_available()) return;
	String header = `
		enum fixed : unsigned char { FA = 1, FB = 7 };
		enum __attribute__((packed)) small { PA, PB };
		enum wide { WA = 0xFFFFFFFFFFFFFFFF, WB = 1 };
		enum high { HA = 0x80000000u };
		struct holder { enum : unsigned short { XA } tag; enum { YA } kind; };
	`;
	String code = bindings_of_header("c3_ls_enum_sizes", header)!!;
	assert(code.contains("constdef Fixed : char\n{\n\tFA = 1,\n\tFB = 7\n}"), "%s", code);
	assert(code.contains("enum Small : char\n"), "%s", code);
	assert(code.contains("constdef Wide : ulong\n{\n\tWA = 18446744073709551615UL,\n\tWB = 1\n}"), "%s", code);
	assert(code.contains("constdef High : uint\n{\n\tHA = 2147483648u\n}"), "%s", code);
	assert(code.contains("\tushort tag;\n\tint kind;\n"), "%s", code);

	code = bindings_of_header("c3_ls_msvc_enum", "enum high { HA = 0x80000000u };\n", "x86_64-pc-windows-msvc")!!;
	assert(code.contains("constdef High : int\n{\n\tHA = -2147483648\n}"), "%s", code);
}

fn void test_types_without_a_c3_one_are_stored()
{
	if (!clang_available()) return;
	String header = "struct wide { long double value; }; typedef long double (*wide_fn)(int); struct user { wide_fn call; };\n"
		"extern long double pi; long double by_value(int a); int holds(struct wide w); long double *by_pointer(void);\n"
		"_Float16 half(_Float16 a); __bf16 brain(void); struct bits { _BitInt(24) a; };\n";
	String code = bindings_of_header("c3_ls_long_double", header, "x86_64-pc-linux-gnu")!!;
	assert(code.contains("struct CLongDouble @align(16)\n{\n\tchar[16] bytes;\n}"), "%s", code);
	assert(code.contains("struct CBitInt24 @align(4)\n{\n\tchar[4] bytes;\n}"), "%s", code);
	assert(code.contains("alias WideFn = void*;"), "%s", code);
	assert(code.contains("extern CLongDouble pi "), "%s", code);
	assert(!code.contains("@cname(\"by_value\")"), "%s", code);
	assert(!code.contains("@cname(\"holds\")"), "%s", code);
	assert(code.contains("extern fn CLongDouble* by_pointer()"), "%s", code);
	assert(code.contains("extern fn float16 half(float16 a)"), "%s", code);
	assert(code.contains("extern fn bfloat brain()"), "%s", code);

	foreach (triple : (String[]) { "aarch64-unknown-linux-gnu", "riscv64-unknown-linux-gnu", "x86_64-linux-android" })
	{
		code = bindings_of_header("c3_ls_quad", "struct wide { long double value; }; long double by_value(struct wide w); typedef long double (*wide_fn)(int);\n", triple)!!;
		assert(code.contains("typedef CLongDouble = char[<16>] @simd;"), "%s", code);
		assert(code.contains("extern fn CLongDouble by_value(Wide w)"), "%s", code);
		assert(code.contains("alias WideFn = fn CLongDouble(int);"), "%s", code);
	}

	code = bindings_of_header("c3_ls_wasm_long_double", "long double by_value(void);\n", "wasm32-unknown-unknown")!!;
	assert(!code.contains("extern fn"), "%s", code);

	code = bindings_of_header("c3_ls_msvc_long_double", "long double by_value(void);\n", "x86_64-pc-windows-msvc")!!;
	assert(code.contains("extern fn double by_value()"), "%s", code);
}

fn void test_symbols_are_what_the_linker_looks_for()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_symbols", `
		int renamed(int) __asm__("actual");
		extern int variable __asm__("actual_variable");
		extern _Thread_local int counter;
		int plain(void);
	`)!!;
	assert(code.contains(`extern fn int renamed(int arg0) @cname("actual");`), "%s", code);
	assert(code.contains(`extern int variable @cname("actual_variable");`), "%s", code);
	assert(code.contains(`extern tlocal int counter @cname("counter");`), "%s", code);
	assert(code.contains(`extern fn int plain() @cname("plain");`), "%s", code);
}

fn void test_names_c3_does_not_allow()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_names", `
		typedef int _8bits;
		struct _3d { _8bits _2; int cost$; };
		enum _5 { _5a, _5b };
		int caf\u00e9(struct _3d *, enum _5);
	`)!!;
	assert(code.contains("alias V8bits = int;"), "%s", code);
	assert(code.contains("struct V3d\n{\n\tV8bits _v2;\n\tint cost_;\n}"), "%s", code);
	assert(code.contains("enum V5_t\n{\n\t_V5A,\n\t_V5B\n}"), "%s", code);
	assert(code.contains(`(V3d* arg0, V5_t arg1) @cname("café");`), "%s", code);
}

<*
 A header can declare or alias a type that a header it includes defines.
*>
fn void test_types_defined_in_included_headers()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_included_types")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("other")!!, "types.h", "struct address { int bits; }; struct socket { int id; };\n");
	path::mkdir(dir.tappend("own")!!)!!;
	Path header = dir.tappend("own", "main.h")!!;
	file::save((String)header, "#include <types.h>\nstruct address;\ntypedef struct socket socket;\nstruct hidden;\nstruct user { struct address where; socket what; struct hidden *p; };\n")!!;
	String code = generate_bindings(dir, header, { (String)dir.tappend("other")!! });
	assert(code.contains("struct Address\n{\n\tint bits;\n}"), "%s", code);
	assert(code.contains("struct Socket\n{\n\tint id;\n}"), "%s", code);
	assert(code.contains("struct User\n{\n\tAddress where;\n\tSocket what;\n\tHidden* p;\n}"), "%s", code);
	assert(code.contains("typedef Hidden = void;"), "%s", code);
}

fn void test_typedefs_that_set_an_alignment()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_aligned_typedefs", `
		typedef int wide __attribute__((aligned(16)));
		typedef wide wide_alias;
		typedef long narrow __attribute__((aligned(2)));
		typedef struct { int a; } record __attribute__((aligned(16)));
		typedef int same __attribute__((aligned(4)));
		typedef struct { int a[4]; } cell __attribute__((aligned(16)));
		typedef cell cell_alias;
		typedef cell_alias cells[2];
		typedef cells rows[3];
		typedef union { int a; } either __attribute__((aligned(16)));
		typedef enum { ONE } kind __attribute__((aligned(16)));
		struct user { char c; wide_alias w; narrow n[2]; record r; same s; wide *p; };
		struct unnamed { char c; cell_alias a; char d; rows b; char e; either u; char f; kind k; };
	`)!!;
	assert(code.contains("\tchar c;\n\tWideAlias w @align(16);\n\tNarrow[2] n;\n\tRecord r @align(16);\n\tSame s;\n\tWide* p;\n"), "%s", code);
	assert(code.contains("\tchar c;\n\tCellAlias a @align(16);\n\tchar d;\n\tRows b @align(16);\n\tchar e;\n\tEither u @align(16);\n\tchar f;\n\tKind k @align(16);\n"), "%s", code);
}

fn void test_sizeof_constants_have_the_type_of_c()
{
	if (!clang_available()) return;
	String header = "#define SIZE sizeof(int)\n#define DISTANCE ((char *)8 - (char *)4)\n"
		"__SIZE_TYPE__ count(__SIZE_TYPE__ (*next)(__SIZE_TYPE__ size));\n";
	String code = bindings_of_header("c3_ls_sizeof", header, "x86_64-pc-linux-gnu")!!;
	assert(code.contains("const CULong SIZE = 4;"), "%s", code);
	assert(code.contains("const CLong DISTANCE = 4;"), "%s", code);
	assert(code.contains("alias CountNextFn = fn CULong(CULong);"), "%s", code);
	assert(code.contains("extern fn CULong count("), "%s", code);
	code = bindings_of_header("c3_ls_sizeof", header, "x86_64-pc-windows-msvc")!!;
	assert(code.contains("const ulong SIZE = 4;"), "%s", code);
	assert(code.contains("const long DISTANCE = 4;"), "%s", code);
	assert(code.contains("alias CountNextFn = fn ulong(ulong);"), "%s", code);
	code = bindings_of_header("c3_ls_sizeof", header, "i386-pc-linux-gnu")!!;
	assert(code.contains("const uint SIZE = 4;"), "%s", code);
	assert(code.contains("const int DISTANCE = 4;"), "%s", code);
}

fn void test_functions_named_like_a_tag()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_tag_names", `
		struct status { int code; };
		int status(struct status *);
		enum mode { FAST, SLOW };
		extern enum mode mode;
	`)!!;
	assert(code.contains(`extern fn int status(Status* arg0) @cname("status");`), "%s", code);
	assert(code.contains(`extern Mode mode @cname("mode");`), "%s", code);
}

fn void test_types_with_several_names_are_declared_once()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_several_names", `
		typedef struct _n { struct _n *next; } Item;
		typedef struct { int z; } First, Second;
		typedef enum _lvl { LOW, HIGH } Level;
	`)!!;
	assert(code.contains("alias Item = N_t;") && code.contains("struct N_t\n{\n\tN_t* next;\n}"), "%s", code);
	assert(code.contains("alias Second = First;") && !code.contains("struct Second"), "%s", code);
	assert(code.contains("alias Level = Lvl;") && !code.contains("enum Level"), "%s", code);
}

fn void test_types_spelled_with_typeof()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_typeof", `
		struct point { int x; };
		extern struct point origin;
		extern __typeof__(origin.x) offset;
		typedef __typeof__(sizeof(int)) size;
		__typeof__(struct point) move(__typeof__(struct point *) p);
	`)!!;
	assert(code.contains(`extern int offset @cname("offset");`), "%s", code);
	assert(code.contains("alias Size = CULong;") || code.contains("alias Size = ulong;"), "%s", code);
	assert(code.contains("extern fn Point move(Point* p)"), "%s", code);
}

fn void test_typeof_expressions_have_their_type()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_typeof_expressions", `
		#define SAME(first, second) _Static_assert(__builtin_types_compatible_p(first, second), "")
		struct item { int a; };
		extern struct item base;
		extern int count;
		extern const char letter;
		__typeof__(count) total(void);
		__typeof__(base) change(__typeof__(base) *in, __typeof__(count) by);
		void scoped(short first, __typeof__(first) *second, __typeof__(letter) *text);
		struct holder { __typeof__(base) items[2]; void (*call)(short n, __typeof__(n) *out); };
		typedef struct { void (*call)(short n, __typeof__(n) *out); } unnamed;
		SAME(__typeof__(total), int (void));
		SAME(__typeof__(change), struct item (struct item *, int));
		SAME(__typeof__(scoped), void (short, short *, const char *));
		SAME(__typeof__(((struct holder *)0)->items), struct item [2]);
		SAME(__typeof__(((struct holder *)0)->call), void (*)(short, short *));
		SAME(__typeof__(((unnamed *)0)->call), void (*)(short, short *));
	`)!!;
	assert(code.contains("extern fn int total()"), "%s", code);
	assert(code.contains("extern fn Item change(Item* in, int by)"), "%s", code);
	assert(code.contains("extern fn void scoped(short first, short* second, ZString text)"), "%s", code);
	assert(code.contains("Item[2] items;"), "%s", code);
	assert(code.contains("alias HolderCallFn = fn void(short, short*);"), "%s", code);
	assert(code.contains("alias UnnamedCallFn = fn void(short, short*);"), "%s", code);
}

const String TAGS_NAMED_LIKE_TYPEDEFS @local = `
	struct kind { int a; };
	typedef enum { KIND_A, KIND_B } kind;
	struct shape { int a; };
	typedef union { int i; double d; } shape;
	enum color { RED, GREEN };
	typedef struct { int r; } color;
	struct num { long long n; };
	typedef int num;
	struct uint { char u; };
`;

const String USES_OF_TAGS_NAMED_LIKE_TYPEDEFS @local = `
	struct use { struct kind s; kind k; };
	void draw(struct shape *a, shape b, enum color *c, color d);
	void add(struct num *a, num b, struct uint *c);
	#define DIFFERENT(first, second) _Static_assert(!__builtin_types_compatible_p(first, second), "")
	DIFFERENT(struct kind, kind);
	DIFFERENT(struct shape, shape);
	DIFFERENT(enum color, color);
	DIFFERENT(struct num, num);
	_Static_assert(sizeof(struct use) == 2 * sizeof(int), "");
	_Static_assert(sizeof(struct uint) == 1, "");
`;

macro void check_tags_named_like_typedefs(CTranslationUnit* tu, BindgenOptions options) @local
{
	String code = bindgen::emit_c3_bindings(tmem, tu, options);
	assert(code.contains("struct _Kind\n{\n\tint a;\n}") && code.contains("enum Kind\n{"), "%s", code);
	assert(code.contains("\t_Kind s;\n\tKind k;\n"), "%s", code);
	assert(code.contains("struct _Shape\n{\n\tint a;\n}") && code.contains("union Shape\n{"), "%s", code);
	assert(code.contains("enum _Color\n{") && code.contains("struct Color\n{\n\tint r;\n}"), "%s", code);
	assert(code.contains("struct _Num\n{\n\tlong n;\n}") && code.contains("alias Num = int;"), "%s", code);
	assert(code.contains("struct Uint\n{\n\tchar u;\n}"), "%s", code);
	assert(code.contains("extern fn void draw(_Shape* a, Shape b, _Color* c, Color d)"), "%s", code);
}

fn void test_tags_named_like_unrelated_typedefs()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "names.h", .module_name = "names" };
	CTranslationUnit tu;
	parse_header(&tu, TAGS_NAMED_LIKE_TYPEDEFS.tconcat(USES_OF_TAGS_NAMED_LIKE_TYPEDEFS), opts);
	check_tags_named_like_typedefs(&tu, opts);
}

fn void test_unnamed_records_of_included_typedefs_and_functions()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "handles.h", .module_name = "handles" };
	CTranslationUnit tu;
	parse_header(&tu, `
		struct { int code; } *last_error(void);
		void close(handle h, callbacks *list);
		_Static_assert(sizeof(((handle)0)->b) == sizeof(long long), "");
		_Static_assert(sizeof(last_error()->code) == sizeof(int), "");
	`, opts, included: `
		typedef struct { char a; long long b; } *handle;
		typedef int (*callbacks[2])(handle);
	`);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("alias Handle = _Handle*;"), "%s", code);
	assert(code.contains("struct _Handle\n{\n\tchar a;\n\tlong b;\n}"), "%s", code);
	assert(code.contains("alias CallbacksFn = fn int(Handle);"), "%s", code);
	assert(code.contains("extern fn void close(Handle h, Callbacks* list)"), "%s", code);
	assert(code.contains("struct LastErrorReturn\n{\n\tint code;\n}"), "%s", code);
	assert(code.contains("extern fn LastErrorReturn* last_error()"), "%s", code);
	assert(!code.contains("void*"), "%s", code);
}

fn void test_included_tags_named_like_unrelated_typedefs()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "names.h", .module_name = "names" };
	CTranslationUnit tu;
	parse_header(&tu, USES_OF_TAGS_NAMED_LIKE_TYPEDEFS, opts, included: TAGS_NAMED_LIKE_TYPEDEFS);
	check_tags_named_like_typedefs(&tu, opts);
}

fn void test_initializer_macros_keep_their_members()
{
	if (!clang_available()) return;
	String header = `
		struct point { union { struct { float x, y; }; float el[2]; }; };
		struct row { int n; int cells[3]; };
		struct flags { unsigned a : 3, b : 5; };
		#define POINT ((struct point){ .el = { 1, 2 } })
		#define CORNER ((struct point){ { { 3, 4 } } })
		#define ROW ((struct row){ 1, { 4 } })
		#define FLAGS ((struct flags){ 1, 2 })
	`;
	String code = bindings_of_header("c3_ls_initializers", header)!!;
	assert(code.contains("const Point POINT = { { .el = { 1.0f, 2.0f } } };"), "%s", code);
	assert(code.contains("const Point CORNER = { { ._field1 = { 3.0f, 4.0f } } };"), "%s", code);
	assert(code.contains("const Row ROW = { 1, { [0] = 4 } };"), "%s", code);
	assert(!code.contains("FLAGS"), "%s", code);
}

fn void test_typedefs_of_float128_are_stored()
{
	if (!clang_available()) return;
	String header = "typedef _Complex float __cfloat128 __attribute__((__mode__(__TC__)));\ntypedef __float128 _Float128;\n";
	String code = bindings_of_header("c3_ls_same_name", header, "x86_64-pc-linux-gnu")!!;
	assert(code.contains("typedef CFloat128 = char[<16>] @simd;"), "%s", code);
	assert(code.contains("alias Float128 = CFloat128;"), "%s", code);
	assert(code.contains("alias Cfloat128 = CFloat128[2];"), "%s", code);
}

fn void test_int_and_double_follow_target()
{
	if (!clang_available()) return;
	String header = "struct sizes { int a; unsigned b; double c; __INT32_TYPE__ d; };\nenum order { EA, EB };\nint get(unsigned value);\n";
	String code = bindings_of_header("c3_ls_avr", header, "avr-unknown-unknown")!!;
	assert(code.contains("\tshort a;\n\tushort b;\n\tfloat c;\n"), "%s", code);
	assert(code.contains("enum Order : short\n"), "%s", code);
	assert(code.contains("extern fn short get(ushort value)"), "%s", code);
}

fn void test_macros_compile_as_c3()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_macro_types")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("other")!!, "types.h", "typedef enum { IA, IB } ext_enum; typedef int ext_int; typedef struct { int a; ext_enum kind; } ext_struct; struct unused { int a; };\n");
	String header = (String)dir.tappend("own", "main.h")!!;
	path::mkdir(dir.tappend("own")!!)!!;
	file::save(header, "#include <types.h>\n#define HALF .5\n#define KIND ((ext_enum)1)\n#define COUNT ((ext_int)7)\n#define PAIR ((ext_struct){ 5, IB })\n#define SECOND IB\n#define IA IA\n#define BAD ((ext_enum)9)\n")!!;
	String output = (String)dir.tappend("out.c3")!!;
	test::eq(bindgen::run_bindgen({ .header_path = header, .output_path = output, .include_dirs = { (String)dir.tappend("other")!! } }), 0);
	String code = (String)file::load_temp(output)!!;
	assert(code.contains("const double HALF = 0.5;"), "%s", code);
	assert(code.contains("const ExtEnum KIND = (ExtEnum)(1);"), "%s", code);
	assert(code.contains("enum ExtEnum\n{\n\tIA,\n\tIB\n}"), "%s", code);
	assert(code.contains("const ExtStruct PAIR = { 5, (ExtEnum)(1) };"), "%s", code);
	assert(code.contains("struct ExtStruct\n{\n\tint a;\n\tExtEnum kind;\n}"), "%s", code);
	assert(code.contains("const int SECOND = 1;"), "%s", code);
	assert(!code.contains("const int IA"), "%s", code);
	assert(!code.contains("BAD"), "%s", code);
	assert(code.contains("const ExtInt COUNT = 7;"), "%s", code);
}

fn void test_records_declared_before_their_body()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_forward_records")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("other")!!, "types.h", "struct ext; typedef struct ext ext_t; struct ext { int a; }; struct ext;\ntypedef struct _handle *handle;\ntypedef float __pair __attribute__((vector_size(8)));\n");
	String header = (String)dir.tappend("own", "main.h")!!;
	path::mkdir(dir.tappend("own")!!)!!;
	file::save(header, "#include <types.h>\nstruct holder { ext_t member; };\nvoid use(handle value);\ntypedef union { float s[2]; __pair v; } pair;\nextern const struct _handle only_address;\n")!!;
	String output = (String)dir.tappend("out.c3")!!;
	test::eq(bindgen::run_bindgen({ .header_path = header, .output_path = output, .include_dirs = { (String)dir.tappend("other")!! } }), 0);
	String code = (String)file::load_temp(output)!!;
	assert(code.contains("struct Ext\n{\n\tint a;\n}"), "%s", code);
	assert(code.contains("alias ExtT = Ext;"), "%s", code);
	assert(code.contains("alias Handle = _Handle*;"), "%s", code);
	assert(code.contains("union Pair\n{\n\tfloat[2] s;\n\t_Pair v;\n}"), "%s", code);
	assert(code.contains("extern char only_address @cname(\"only_address\");"), "%s", code);
}

fn void test_sizeless_array_typedefs_take_no_space()
{
	if (!clang_available()) return;
	String header = "typedef char pad[0]; typedef pad pads[3]; typedef long tail[];\n"
		"struct through { pad first; pads second; char third[2][0]; long value; };\n"
		"struct aligned { char first; long align[2][0]; char value; };\n"
		"struct open { int count; tail items; };\n";
	String code = bindings_of_header("c3_ls_sizeless", header, "x86_64-pc-linux-gnu")!!;
	foreach (member : (String[]) { " first;\n\tCLong", " second", " third", " align;" }) assert(!code.contains(member), "%s", code);
	assert(code.contains("char value @align(8);"), "%s", code);
	assert(code.contains("struct Open\n{\n\tint count;\n\tCLong[*] items;\n}"), "%s", code);
}

fn void test_static_declarations_are_left_out()
{
	if (!clang_available()) return;
	String header = "static int hidden(void); int hidden(void) { return 1; }\nstatic inline int helper(int a) { return a; }\n"
		"static int state; inline int shared(int a) { return a; }\nint real(void); extern int visible;\n";
	String code = bindings_of_header("c3_ls_static", header)!!;
	foreach (name : (String[]) { "hidden", "helper", "state" }) assert(!code.contains(name), "%s", code);
	foreach (name : (String[]) { "shared", "real", "visible" }) assert(code.contains(name), "%s", code);
}

fn void test_only_plain_char_pointers_are_strings()
{
	if (!clang_available()) return;
	String header = "typedef unsigned char byte; typedef char letter;\n"
		"void take(const char *text, const letter *word, const unsigned char *raw, const byte *data);\n";
	String code = bindings_of_header("c3_ls_bytes", header)!!;
	assert(code.contains("take(ZString text, ZString word, char* raw, Byte* data)"), "%s", code);
}

fn void test_types_with_similar_names_stay_distinct()
{
	if (!clang_available()) return;
	String header = "typedef unsigned char FLAG; typedef int Flag; typedef char *String; struct item_a { int x; }; struct item_A { long y; };\n"
		"enum my_kind { FIRST }; enum MY_KIND { SECOND = 7 }; typedef float fooBar; typedef long FooBar;\n"
		"typedef struct _node node; struct _node { int z; };\n"
		"void take(String s, struct item_a a, struct item_A b, enum my_kind c, enum MY_KIND d, fooBar e, FooBar f, node g, FLAG h, Flag i);\n";
	String code = bindings_of_header("c3_ls_similar_names", header)!!;
	assert(code.contains("alias _String = char*;"), "%s", code);
	assert(code.contains("take(_String s, ItemA a, _ItemA b, MyKind c, _MyKind d, _FooBar e, FooBar f, Node g, _Flag h, Flag i)"), "%s", code);
	assert(code.contains("struct ItemA\n{\n\tint x;\n}"), "%s", code);
	assert(code.contains("struct _ItemA\n{\n\tCLong y;\n}"), "%s", code);
}

fn void test_functions_after_a_builtin_that_follows_an_include()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_after_builtin")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("other")!!, "defs.h", "typedef int number;\n");
	Path header = dir.tappend("own", "main.h")!!;
	save_test_file(dir.tappend("own")!!, "main.h", "#include <defs.h>\nextern int toupper(int c);\nextern int second(int c);\n");
	String code = generate_bindings(dir, header, { (String)dir.tappend("other")!! });
	assert(code.contains("extern fn int toupper(int c)"), "%s", code);
	assert(code.contains("extern fn int second(int c)"), "%s", code);
}

fn void test_macros_defined_again_by_another_header()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_macros_again")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("other")!!, "null.h", "#undef NOTHING\n#define NOTHING ((void *)0)\n#undef GONE\n#undef CALL\n#define CALL(x) x\n");
	Path header = dir.tappend("own", "main.h")!!;
	save_test_file(dir.tappend("own")!!, "main.h", "#define NOTHING 0\n#define GONE 1\n#define CALL 2\n#include <null.h>\n");
	String code = generate_bindings(dir, header, { (String)dir.tappend("other")!! });
	assert(code.contains("const void* NOTHING = null;"), "%s", code);
	assert(!code.contains("GONE") && !code.contains("CALL"), "%s", code);
}

fn void test_literals_too_large_for_c_are_left_out()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_large_literal", "#define UUID 0x0000000000001000800000805F9B34FB\n#define LARGEST 0xFFFFFFFFFFFFFFFF\n#define OCTAL 0755\n")!!;
	assert(!code.contains("UUID"), "%s", code);
	assert(code.contains(" LARGEST = 0xFFFFFFFFFFFFFFFF;"), "%s", code);
	assert(code.contains("const int OCTAL = 0o755;"), "%s", code);
}

fn void test_header_with_only_static_constants()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_only_statics", "static const unsigned INVALID_ID = 0xFFFFFFFF;\n")!!;
	assert(code.contains("const uint INVALID_ID = 4294967295;"), "%s", code);
}

fn void test_functions_passing_types_without_a_body()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_no_body", `
typedef struct address address_t;
address_t current(void);
address_t *find(int id);
typedef address_t (*parser)(int id);
struct user { parser parse; };
`)!!;
	assert(code.contains("// current passes a type by value that C3 does not have."), "%s", code);
	assert(code.contains("extern fn Address* find(int id)") || code.contains("extern fn AddressT* find(int id)"), "%s", code);
	assert(code.contains("alias Parser = void*;"), "%s", code);
}

fn void test_prefix_followed_by_several_underscores()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "encoder.h", .module_name = "encoder" };
	CTranslationUnit tu;
	parse_header(&tu, "int encoder__reset(void); int encoder_stop(void); int encoder_2d(void);", opts);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("extern fn int reset() @cname(\"encoder__reset\");"), "%s", code);
	assert(code.contains("extern fn int stop() @cname(\"encoder_stop\");"), "%s", code);
	assert(code.contains("extern fn int encoder_2d() @cname(\"encoder_2d\");"), "%s", code);
}

fn void test_enum_constants_in_camel_case_are_split_into_words()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_camel_case_constants", `
typedef enum { TransportStopped, TransportNetStarting = 4 } transport;
enum { kFlagFirst = 1, kFlagUseSSE2 = 2 };
enum key { KEY_R8G8, KEY_dead };
`)!!;
	assert(code.contains("constdef Transport : int\n{\n\tSTOPPED = 0,\n\tNET_STARTING = 4\n}"), "%s", code);
	assert(code.contains("constdef KFlag : inline int\n{\n\tFIRST = 1,\n\tUSE_SSE2 = 2\n}"), "%s", code);
	assert(code.contains("enum Key\n{\n\tR8G8,\n\tDEAD\n}"), "%s", code);
}

fn void test_typedefs_with_common_names_keep_their_type()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_common_names", `
typedef unsigned long long ulong;
typedef unsigned char uint;
struct holder { ulong wide; uint narrow; };
void take(ulong wide, uint *narrow);
`, "x86_64-pc-windows-msvc")!!;
	assert(code.contains("alias Ulong = ulong;"), "%s", code);
	assert(code.contains("alias Uint = char;"), "%s", code);
	assert(code.contains("struct Holder\n{\n\tUlong wide;\n\tUint narrow;\n}"), "%s", code);
	assert(code.contains("take(Ulong wide, Uint* narrow)"), "%s", code);
}

fn void test_header_split_into_others_binds_them_all()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_split_header")!!;
	defer (void)path::rmtree(dir);
	Path lib = dir.tappend("lib")!!;
	save_test_file(lib.tappend("parts")!!, "calls.h", "FUNCTION(sine);\nFUNCTION(cosine);\n");
	save_test_file(lib.tappend("parts")!!, "values.h", "#define PART_VALUE 3\nenum part { PART_A, PART_B };\n");
	save_test_file(lib, "numbers.h", "#define FUNCTION(name) extern double name(double x)\n#include <parts/calls.h>\n#include <parts/values.h>\n");
	String code = generate_bindings(dir, lib.tappend("numbers.h")!!, { (String)lib });
	assert(code.contains("extern fn double sine(double x) @cname(\"sine\");"), "%s", code);
	assert(code.contains("extern fn double cosine(double x) @cname(\"cosine\");"), "%s", code);
	assert(code.contains("const int PART_VALUE = 3;"), "%s", code);
	assert(code.contains("enum Part\n{\n\tA,\n\tB\n}"), "%s", code);
	assert(!code.contains("__clang__"), "%s", code);
}

fn void test_types_clang_declares_itself()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_implicit_types", `
void print(const char *format, __builtin_va_list list);
struct holder { __builtin_va_list list; int count; };
`, "x86_64-linux-gnu")!!;
	assert(code.contains("struct Holder\n{\n\tCVaListData[1] list;\n\tint count;\n}"), "%s", code);
	assert(code.contains("fn void print(ZString format, CVaList list)"), "%s", code);
}

fn void test_va_list_where_c3_has_none()
{
	if (!clang_available()) return;
	String source = `
typedef __builtin_va_list va_list;
void print(const char *format, va_list list);
struct holder { va_list list; int count; };
`;
	String code = bindings_of_header("c3_ls_va_list_struct", source, "aarch64-linux-gnu")!!;
	assert(code.contains("struct CVaList @align(8)\n{\n\tchar[32] bytes;\n}"), "%s", code);
	assert(code.contains("struct Holder\n{\n\tCVaList list;\n\tint count;\n}"), "%s", code);
	assert(code.contains("fn void print(ZString format, CVaList list)"), "%s", code);

	code = bindings_of_header("c3_ls_va_list_pointer", source, "riscv64-linux-gnu")!!;
	assert(!code.contains("CVaList"), "%s", code);
	assert(code.contains("fn void print(ZString format, void* list)"), "%s", code);

	code = bindings_of_header("c3_ls_va_list_apple", source, "arm64-apple-macosx")!!;
	assert(!code.contains("struct CVaList"), "%s", code);
	assert(code.contains("fn void print(ZString format, CVaList list)"), "%s", code);
}

fn void test_enums_named_before_their_body()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_forward_enums", `
typedef enum _POOL POOL;
void early(POOL pool);
typedef enum _POOL { PagedPool, LargePool = 5 } POOL;
enum later;
void use(enum later *value);
enum later { LATER_A, LATER_B };
`)!!;
	test::eq(code.count("Pool :"), 1);
	assert(!code.contains("typedef Pool"), "%s", code);
	assert(code.contains("constdef Pool : int\n{\n\tPAGED_POOL = 0,\n\tLARGE_POOL = 5\n}"), "%s", code);
	assert(code.contains("fn void early(Pool pool)"), "%s", code);
	assert(!code.contains("typedef Later"), "%s", code);
	assert(code.contains("enum Later\n{\n\tA,\n\tB\n}"), "%s", code);
	assert(code.contains("fn void use(Later* value)"), "%s", code);
}

fn void test_prefix_kept_next_to_a_symbol_without_it()
{
	if (!clang_available()) return;
	BindgenOptions opts = { .header_path = "jack.h", .module_name = "jack" };
	CTranslationUnit tu;
	parse_header(&tu, `
void jack_free(void *ptr);
void jack_activate(void *client);
extern int jack_errno;
`, opts, included: `void free(void *ptr); extern int errno;`);
	String code = bindgen::emit_c3_bindings(tmem, &tu, opts);
	assert(code.contains("fn void free(void* ptr) @cname(\"free\")"), "%s", code);
	assert(code.contains("fn void jack_free(void* ptr) @cname(\"jack_free\")"), "%s", code);
	assert(code.contains("fn void activate(void* client) @cname(\"jack_activate\")"), "%s", code);
	assert(code.contains("extern int errno @cname(\"errno\")"), "%s", code);
	assert(code.contains("extern int jack_errno @cname(\"jack_errno\")"), "%s", code);
}

fn void test_vectors_c3c_does_not_allow_keep_their_storage()
{
	if (!clang_available()) return;
	String code = bindings_of_header("c3_ls_oversized_vectors", `
typedef int tile __attribute__((vector_size(1024), aligned(64)));
typedef int largest __attribute__((vector_size(512)));
struct holder { unsigned short row; tile data; };
void use(struct holder *held, largest *vector);
tile load(void);
`)!!;
	assert(code.contains("struct SimdIntx256 @align(1024)\n{\n\tint[256] elements;\n}"), "%s", code);
	assert(code.contains("typedef SimdIntx128 = int[<128>] @simd;"), "%s", code);
	assert(code.contains("fn void use(Holder* held, Largest* vector)"), "%s", code);
	assert(!code.contains("extern fn Tile load"), "%s", code);
}

fn void test_package_whose_directory_is_an_include_dir()
{
	if (!clang_available()) return;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_package_include_dir")!!;
	defer (void)path::rmtree(dir);
	Path package = dir.tappend("package")!!;
	save_test_file(package, "part.h", "int part(void);\n");
	save_test_file(package, "all.h", "#include <part.h>\n");
	String code = generate_bindings(dir, package.tappend("all.h")!!, { (String)package });
	assert(code.contains("extern fn int part()"), "%s", code);
}

fn void test_directory_given_as_a_relative_path()
{
	if (!clang_available()) return;
	Path working = path::cwd(tmem)!!;
	Path dir = path::temp_directory(tmem)!!.tappend("c3_ls_relative_directory")!!;
	defer (void)path::rmtree(dir);
	save_test_file(dir.tappend("lib")!!, "first.h", "int first(void);\n");
	save_test_file(dir.tappend("lib")!!, "second.h", "int second(void);\n");
	path::chdir(dir)!!;
	defer path::chdir(working)!!;
	foreach (name : (String[]) { "lib", "./lib/", "../c3_ls_relative_directory/lib" })
	{
		String output = (String)dir.tappend("out.c3")!!;
		test::eq(bindgen::run_bindgen({ .header_path = name, .output_path = output }), 0);
		String code = (String)file::load_temp(output)!!;
		assert(code.contains("int first()") && code.contains("int second()"), "%s: %s", name, code);
	}
}

module lsp::bindgen_test::posix_signal;

extern fn uint alarm(uint seconds) @cname("alarm");
