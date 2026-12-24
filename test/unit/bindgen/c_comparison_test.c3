module lsp::bindgen_comparison_test;
import lsp::bindgen, std;

struct CHeader @local
{
	String name;
	String content;
	<* What the header has to pass without a warning. *>
	String[2] standard;
}

const String[2] ISO_C @local = { "-std=c17", "-pedantic-errors" };
const String[2] GNU_C @local = { "-std=gnu17", "-Wno-pedantic" };

const CHeader[] C_HEADERS @local = {
	{ "records", (String)$embed("c_headers/records.h"), ISO_C },
	{ "enums", (String)$embed("c_headers/enums.h"), ISO_C },
	{ "constants", (String)$embed("c_headers/constants.h"), ISO_C },
	{ "functions", (String)$embed("c_headers/functions.h"), ISO_C },
	{ "extensions", (String)$embed("c_headers/extensions.h"), GNU_C },
	{ "declarations", (String)$embed("c_headers/declarations.h"), ISO_C },
};
const String C_IMPLEMENTATION @local = (String)$embed("c_headers/implementation.c");

<*
 A C type, its C3 type and the members both have.
*>
struct ComparedType @local
{
	String c;
	String c3;
	String members;
}

const ComparedType[] COMPARED_TYPES @local = {
	{ "struct scalars", "records::Scalars", "c s i l ll f d b p ld" },
	{ "struct fixed", "records::Fixed", "a b c d e f" },
	{ "struct arrays", "records::Arrays", "name grid last" },
	{ "struct nested", "records::Nested", "tag at.y named named.b list" },
	{ "struct unnamed", "records::Unnamed", "kind end" },
	{ "union value", "records::Value", "bytes s f" },
	{ "struct holder", "records::Holder", "v after" },
	{ "struct bits", "records::Bits", "tail" },
	{ "struct mixed_bits", "records::MixedBits", "x y z" },
	{ "struct only_bits", "records::OnlyBits", "" },
	{ "struct over_aligned", "records::OverAligned", "c i s" },
	{ "struct flexible", "records::Flexible", "count data" },
	{ "struct callbacks", "records::Callbacks", "compare handlers end" },
	{ "Item", "records::Item", "next value" },
	{ "Second", "records::Second", "c i" },
	{ "struct user", "records::User", "hidden first second" },
	{ "struct same_name", "records::_SameName", "a b" },
	{ "same_name", "records::SameName", "c" },
	{ "struct both_names", "records::BothNames", "first second" },

	{ "enum sequential", "enums::Sequential", "" },
	{ "enum negative", "enums::Negative", "" },
	{ "sparse", "enums::Sparse", "" },
	{ "enum flags", "enums::Flags", "" },
	{ "struct with_enums", "enums::WithEnums", "c s list level" },

	{ "struct packed", "extensions::Packed", "c i d" },
	{ "struct packed_aligned", "extensions::PackedAligned", "c i" },
	{ "struct aligned_record", "extensions::AlignedRecord", "c" },
	{ "struct aligned_member", "extensions::AlignedMember", "c i end" },
	{ "struct pack_two", "extensions::PackTwo", "c i d in in.l" },
	{ "struct after_pack", "extensions::AfterPack", "c d" },
	{ "struct aligned_types", "extensions::AlignedTypes", "c w n d r e" },
	{ "struct packed_member", "extensions::PackedMember", "c i d l" },
	{ "struct packed_inside", "extensions::PackedInside", "c end" },
	{ "struct packed_bits", "extensions::PackedBits", "c" },
	{ "struct with_vector", "extensions::WithVector", "c v" },
	{ "struct zero_length", "extensions::ZeroLength", "count items" },
	{ "enum big", "extensions::Big", "" },
	{ "enum huge", "extensions::Huge", "" },
	{ "struct enum_bits", "extensions::EnumBits", "top" },
	{ "struct typeof_members", "extensions::TypeofMembers", "c list end" },

	{ "__typeof__(lone)", "$Typeof(declarations::lone)", "tag value" },
	{ "__typeof__(several[0])", "$Typeof(declarations::several[0])", "low high" },
	{ "__typeof__(several)", "$Typeof(declarations::several)", "" },
	{ "__typeof__(one_more)", "$Typeof(declarations::one_more)", "low high" },
	{ "__typeof__(*pointed)", "$Typeof(*declarations::pointed)", "id inner inner.d" },
	{ "__typeof__(mixed)", "$Typeof(declarations::mixed)", "whole bytes" },
	{ "__typeof__(packed_flags)", "$Typeof(declarations::packed_flags)", "last" },
	{ "__typeof__(mode)", "$Typeof(declarations::mode)", "" },
	{ "__typeof__(steps)", "$Typeof(declarations::steps)", "" },
	{ "__typeof__(*(leaf_pointer)0)", "declarations::_LeafPointer", "c n" },
	{ "leaf_list", "declarations::LeafList", "" },
	{ "__typeof__(*(tone_pointer)0)", "int", "" },
	{ "struct members", "declarations::Members", "pointer list choice call calls indirect chooser named plain" },
	{ "__typeof__(*((struct members *)0)->pointer)", "declarations::MembersPointer", "a b" },
	{ "unary_pair", "declarations::UnaryPair", "" },
};

<*
 Macros with the same name in C and C3, by header. They are compared byte by byte, as are the variables.
*>
const String[2][] COMPARED_MACROS @local = {
	{ "constants", "DECIMAL HEXADECIMAL OCTAL SMALLEST_INT LARGEST_U64 SMALLEST_I64 TOP_BIT ALL_BITS NARROWED TRUNCATED SHIFTED_DOWN DIVIDED" },
	{ "constants", "REMAINDER PRECEDENCE CHOSEN COMPARED ENUMERATOR TYPE_SIZE MEMBER_OFFSET LETTER NEWLINE" },
	{ "constants", "PI TWO_PI ONE_THIRD NEGATIVE_ZERO NO_LEADING_DIGIT NO_TRAILING_DIGIT HEXADECIMAL_FLOAT LARGEST_FLOAT LARGEST_DOUBLE" },
	{ "constants", "SMALLEST_DOUBLE MIXED_TYPES NO_HANDLE INVALID_HANDLE TRANSIENT REGISTER" },
	{ "extensions", "INFINITE NEGATIVE_INFINITE BINARY REPLACED STATEMENT" },
};
const String COMPARED_VARIABLES @local = "LOWEST ROUNDED RECORD DEEP.r DEEP.u.f DEEP.p GRID GAPS DOUBLES BYTES COMPUTED WIDE HANDLES";
const String[] COMPARED_TEXTS @local = { "TEXT", "JOINED", "EMPTY_TEXT" };

<*
 C constants and their C3 counterparts.
*>
const String[2][] COMPARED_NUMBERS @local = {
	{ "SEQUENTIAL_C", "enums::Sequential.C.ordinal" },
	{ "NEGATIVE_LOW", "(int)enums::Negative.LOW" },
	{ "SPARSE_ELEVEN", "(int)enums::Sparse.ELEVEN" },
	{ "FLAGS_ALL", "(int)enums::Flags.ALL" },
	{ "TWINS_NEXT", "(int)enums::Twins.NEXT" },
	{ "LOOSE_LAST", "(int)enums::Loose.LAST" },
	{ "BIG_TOP", "(uint)extensions::Big.TOP" },
	{ "HUGE_TOP", "(ulong)extensions::Huge.TOP" },

	{ "some_bits.a", "records::some_bits.bits.a" },
	{ "some_bits.b", "records::some_bits.bits.b" },
	{ "some_bits.c", "records::some_bits.bits.c" },
	{ "some_bits.d", "records::some_bits.bits.d" },
	{ "some_bits.e", "(int)records::some_bits.bits.e" },
	{ "some_bits.tail", "records::some_bits.tail" },
	{ "some_mixed_bits.a", "records::some_mixed_bits.bits.a" },
	{ "some_mixed_bits.y", "records::some_mixed_bits.y" },
	{ "some_mixed_bits.b", "records::some_mixed_bits.bits_2.b" },
	{ "some_mixed_bits.c", "records::some_mixed_bits.bits_2.c" },
	{ "some_mixed_bits.z", "records::some_mixed_bits.z" },
	{ "some_only_bits.low", "records::some_only_bits.low" },
	{ "some_only_bits.high", "records::some_only_bits.high" },

	{ "next_sequential(SEQUENTIAL_A)", "enums::next_sequential(A).ordinal" },
	{ "next_sparse(SPARSE_ONE)", "(int)enums::next_sparse(enums::Sparse.ONE)" },
	{ "swap_pair((struct pair){ 1, 2 }).x", "functions::swap_pair({ 1, 2 }).x" },
	{ "double_reals((struct reals){ 1.5f, 2.5 }).a", "functions::double_reals({ 1.5, 2.5 }).a" },
	{ "double_reals((struct reals){ 1.5f, 2.5 }).b", "functions::double_reals({ 1.5, 2.5 }).b" },
	{ "rotate_floats((struct floats){ 1, 2, 3 }).y", "functions::rotate_floats({ 1, 2, 3 }).y" },
	{ "rotate_floats((struct floats){ 1, 2, 3 }).z", "functions::rotate_floats({ 1, 2, 3 }).z" },
	{ "reverse_large((struct large){ { 1, 2, 3, 4, 5 } }).values[1]", "functions::reverse_large({ { 1, 2, 3, 4, 5 } }).values[1]" },
	{ "next_tiny((struct tiny){ 7 }).c", "functions::next_tiny({ 7 }).c" },
	{ "half_number((union number){ .d = 9 }).d", "functions::half_number({ .d = 9 }).d" },
	{ "sum_many(1, -2, 3, 4, 250, 1, 7, 8, 9)", "functions::sum_many(1, -2, 3, 4, 250, true, 7, 8, 9)" },
	{ "mix(1, 2.5f, 3, 4.5)", "functions::mix(1, 2.5, 3, 4.5)" },
	{ "sum_variadic(3, 10, 20, 30)", "functions::sum_variadic(3, 10, 20, 30)" },
	{ "negate(0)", "(int)functions::negate(false)" },
	{ "signed_result(200)", "functions::signed_result(200)" },
	{ "unsigned_result(-1)", "functions::unsigned_result(-1)" },
	{ "apply(subtract, 9, 4)", "functions::apply(&subtract, 9, 4)" },
	{ "sum_grid((int[2][3]){ { 1, 2, 3 }, { 4, 5, 6 } })", "functions::sum_grid(&&(int[3][2]){ { 1, 2, 3 }, { 4, 5, 6 } })" },
	{ `length("four")`, `functions::length("four")` },
	{ "status(&(struct status){ 5 })", "functions::status(&&(functions::Status){ 5 })" },
	{ "getValue()", "functions::get_value()" },
	{ "get_value()", "functions::get_value_2()" },
	{ "fn(9, 2)", "functions::fn_(9, 2)" },
	{ "counter", "functions::counter" },
	{ "table[2]", "functions::table[2]" },
	{ "length(greeting)", "functions::length(functions::greeting)" },

	{ "offset", "extensions::offset" },
	{ "shift(&center).x", "extensions::shift(&extensions::center).x" },
	{ "renamed(4)", "extensions::renamed(4)" },
	{ "renamed_variable", "extensions::renamed_variable" },
	{ "per_thread", "extensions::per_thread" },
	{ "$dollar((struct _3d){ 3, 4 })", "extensions::_dollar({ 3, 4 })" },

	{ "lone.tag", "declarations::lone.tag" },
	{ "lone.value", "declarations::lone.value" },
	{ "several[2].high", "declarations::several[2].high" },
	{ "one_more.low", "declarations::one_more.low" },
	{ "pointed->inner.d", "declarations::pointed.inner.d" },
	{ "mixed.bytes[1]", "declarations::mixed.bytes[1]" },
	{ "packed_flags.rest", "declarations::packed_flags.bits.rest" },
	{ "packed_flags.last", "declarations::packed_flags.last" },
	{ "mode", "declarations::mode" },
	{ "steps[0]", "declarations::steps[0]" },
	{ "unsized_list[3]", "(&declarations::unsized_list)[:4][3]" },
	{ "length(unsized_text)", "functions::length((ZString)&declarations::unsized_text)" },
	{ "unsized_grid[1][2]", "(&declarations::unsized_grid)[:2][1][2]" },
	{ "(&(struct members){ .call = twice })->call(4)", "(&&(declarations::Members){ .call = &twice }).call(4)" },
	{ "(&(struct members){ .calls = { twice, twice } })->calls[1](5)", "(&&(declarations::Members){ .calls = { &twice, &twice } }).calls[1](5)" },
	{ "(&(struct members){ .indirect = callback_list })->indirect[1](6)", "(&&(declarations::Members){ .indirect = declarations::callback_list }).indirect[1](6)" },
	{ "(&(struct members){ .chooser = choose })->chooser(2)(7)", "(&&(declarations::Members){ .chooser = &declarations::choose }).chooser(2)(7)" },
	{ "(&(struct members){ .plain = subtract })->plain(9, 2)", "(&&(declarations::Members){ .plain = &subtract }).plain(9, 2)" },
	{ "callback(1)", "declarations::callback(1)" },
	{ "callbacks[1](1)", "declarations::callbacks[1](1)" },
	{ "callback_list[1](2)", "declarations::callback_list[1](2)" },
	{ "named_callbacks[0](3)", "declarations::named_callbacks[0](3)" },
	{ "pair_of_callbacks[1](4)", "declarations::pair_of_callbacks[1](4)" },
	{ "choose(2)(5)", "declarations::choose(2)(5)" },
	{ "choose_chooser()(2)(6)", "declarations::choose_chooser()(2)(6)" },
	{ "(*list_of_callbacks())[1](7)", "(*declarations::list_of_callbacks())[1](7)" },
	{ "run_all((unary[]){ twice, twice }, 2, 3)", "declarations::run_all(&&(declarations::Unary[2]){ &twice, &twice }, 2, 3)" },
	{ "run_nested(run_inner, 8)", "declarations::run_nested(&run_inner, 8)" },
	{ "run_function(twice, 9)", "declarations::run_function(&twice, 9)" },
	{ "leaf_at((struct leaf[2]){ { 1, 2 }, { 3, 4 } }, 1)->id", "declarations::leaf_at(&&(declarations::Leaf[2]){ { 1, 2 }, { 3, 4 } }, 1).id" },
	{ "leaf_table()[1]->weight", "declarations::leaf_table()[1].weight" },
	{ "(*grid_row(1))[2]", "(*declarations::grid_row(1))[2]" },
};

const String C_PRELUDE @local = `
#include <stdio.h>
#include "records.h"
#include "enums.h"
#include "constants.h"
#include "functions.h"
#include "extensions.h"
#include "declarations.h"
static int subtract(int a, int b) { return a - b; }
static int twice(int value) { return value * 2; }
static int run_inner(int (*inner)(int), int value) { return inner(value) * 3; }
static void print_bytes(const char *name, const void *value, size_t size)
{
	printf("%s", name);
	for (size_t i = 0; i < size; i++) printf(" %02x", ((const unsigned char *)value)[i]);
	printf("\n");
}
int main(void)
{
`;

const String C3_PRELUDE @local = `
module comparison;
import records, enums, constants, functions, extensions, declarations, libc;
fn int subtract(int a, int b) => a - b;
fn int twice(int value) => value * 2;
fn int run_inner(declarations::Unary inner, int value) => inner(value) * 3;
fn void print_bytes(ZString name, char* value, sz size)
{
	libc::printf("%s", name);
	for (sz i = 0; i < size; i++) libc::printf(" %02x", (int)value[i]);
	libc::printf("\n");
}
macro void print_constant(ZString name, value) => print_bytes(name, (char*)&value, $Typeof(value)::size);
fn int main()
{
`;

<*
 Runs a command and gives what it prints, or fails the test with that when it exits with an error.
*>
fn String run_command(String... command) @local
{
	int exit_code;
	char[] buffer = mem::temp_array(char, 1024 * 256);
	String output = process::run_capture_stdout(buffer, command, STDERR_TO_STDOUT | INHERIT_ENV, exit_code: &exit_code)!!;
	assert(exit_code == 0, "%s: %s", command, output);
	return output;
}

fn bool command_exists(String name) @local
{
	Process? process = process::spawn({ name, "--version" }, INHERIT_ENV, out: process::DISCARD, err: process::DISCARD);
	if (catch process) return false;
	defer (void)process.destroy();
	return (process.join() ?? 1) == 0;
}

fn Path save_c_headers(String name) @local
{
	Path dir = path::temp_directory(tmem)!!.tappend(name)!!;
	path::mkdir(dir, recursive: true)!!;
	foreach (header : C_HEADERS) file::save((String)dir.tappend(header.name.tconcat(".h"))!!, header.content)!!;
	file::save((String)dir.tappend("implementation.c")!!, C_IMPLEMENTATION)!!;
	return dir;
}

fn void test_compared_headers_are_valid_c() @test
{
	Path dir = save_c_headers("c3_ls_valid_c");
	defer (void)path::rmtree(dir);
	foreach (header : C_HEADERS)
	{
		// Included twice, as a program can.
		file::save((String)dir.tappend(header.name.tconcat(".c"))!!, string::tformat("#include \"%s.h\"\n#include \"%s.h\"\n", header.name, header.name))!!;
	}
	foreach (compiler : (String[]){ "clang", "gcc" })
	{
		if (!command_exists(compiler)) continue;
		foreach (header : C_HEADERS)
		{
			run_command(compiler, ...header.standard, "-Wall", "-Wextra", "-Werror", "-fsyntax-only", (String)dir.tappend(header.name.tconcat(".c"))!!);
		}
		run_command(compiler, ...GNU_C, "-Wall", "-Wextra", "-Werror", "-fsyntax-only", (String)dir.tappend("implementation.c")!!);
	}
}

<*
 Prints the layouts, constants and results of calls from a C program that includes the headers and from a C3 program
 that imports their bindings.
*>
fn void test_bindings_behave_like_the_headers() @test
{
	if (!command_exists("clang") || !command_exists("c3c")) return;
	Path dir = save_c_headers("c3_ls_c_comparison");
	defer (void)path::rmtree(dir);

	DString c;
	c.tinit();
	c.append(C_PRELUDE);
	DString c3;
	c3.tinit();
	c3.append(C3_PRELUDE);
	foreach (type : COMPARED_TYPES)
	{
		c.appendf("\tprintf(\"%s %%d %%d\\n\", (int)sizeof(%s), (int)_Alignof(%s));\n", type.c, type.c, type.c);
		c3.appendf("\tlibc::printf(\"%s %%d %%d\\n\", (int)%s::size, (int)%s::alignment);\n", type.c, type.c3, type.c3);
		if (!type.members.len) continue;
		foreach (member : type.members.tsplit(" "))
		{
			c.appendf("\tprintf(\"%s.%s %%d\\n\", (int)offsetof(%s, %s));\n", type.c, member, type.c, member);
			c3.appendf("\t{ %s* p = (%s*)(uptr)4096; libc::printf(\"%s.%s %%d\\n\", (int)((uptr)&p.%s - 4096)); }\n", type.c3, type.c3, type.c, member, member);
		}
	}
	foreach (macros : COMPARED_MACROS)
	{
		foreach (name : macros[1].tsplit(" "))
		{
			c.appendf("\t{ static const __typeof__(%s) value = %s; print_bytes(\"%s\", &value, sizeof(value)); }\n", name, name, name);
			c3.appendf("\tprint_constant(\"%s\", %s::%s);\n", name, macros[0], name);
		}
	}
	foreach (name : COMPARED_VARIABLES.tsplit(" "))
	{
		c.appendf("\tprint_bytes(\"%s\", &%s, sizeof(%s));\n", name, name, name);
		c3.appendf("\tprint_constant(\"%s\", constants::%s);\n", name, name);
	}
	foreach (name : COMPARED_TEXTS)
	{
		c.appendf("\tprint_bytes(\"%s\", %s, sizeof(%s));\n", name, name, name);
		c3.appendf("\tprint_bytes(\"%s\", (char*)constants::%s, constants::%s.len() + 1);\n", name, name, name);
	}
	foreach (i, number : COMPARED_NUMBERS)
	{
		c.appendf("\tprintf(\"number %d: %%f\\n\", (double)(%s));\n", i, number[0]);
		c3.appendf("\tlibc::printf(\"number %d: %%f\\n\", (double)(%s));\n", i, number[1]);
	}
	c.append("\treturn 0;\n}\n");
	c3.append("\treturn 0;\n}\n");

	String c_path = (String)dir.tappend("comparison.c")!!;
	String c3_path = (String)dir.tappend("comparison.c3")!!;
	String object = (String)dir.tappend("implementation.o")!!;
	String c_program = (String)dir.tappend("c_program")!!;
	String c3_program = (String)dir.tappend("c3_program")!!;
	file::save(c_path, c.str_view())!!;
	file::save(c3_path, c3.str_view())!!;

	List{String} compile;
	compile.tinit();
	compile.push_all({ "c3c", "compile", "-O1", "--build-dir", (String)dir.tappend("build")!!, "-o", c3_program, c3_path, object });
	foreach (header : C_HEADERS)
	{
		String bindings = (String)dir.tappend(header.name.tconcat(".c3"))!!;
		test::eq(bindgen::run_bindgen({ .header_path = (String)dir.tappend(header.name.tconcat(".h"))!!, .output_path = bindings, .module_name = header.name }), 0);
		compile.push(bindings);
	}
	run_command("clang", ...GNU_C, "-w", "-c", (String)dir.tappend("implementation.c")!!, "-o", object);
	run_command("clang", ...GNU_C, "-w", c_path, object, "-o", c_program);
	run_command(...compile.array_view());

	String[] expected = run_command(c_program).tsplit("\n");
	String[] actual = run_command(c3_program).tsplit("\n");
	foreach (i, line : expected) test::eq(i < actual.len ? actual[i] : "", line);
	test::eq(actual.len, expected.len);
}
