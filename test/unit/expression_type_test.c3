module lsp::expression_type_test;

import lsp, uri, lsp::marked_source_fixture;

const String SOURCE = `
module app::ops;
typedef Clock = ulong;
typedef NanoDuration = long;
struct Vec2
{
	float x;
	float y;
}
struct Bag
{
	Vec2[] items;
}
fn long NanoDuration.to_ms(self) => (long)self / 1_000_000;
fn NanoDuration Clock.diff(self, Clock other) @operator(-) => (NanoDuration)((ulong)self - (ulong)other);
fn Clock Clock.sub(self, NanoDuration d) @operator(-) => (Clock)((ulong)self - (ulong)d);
fn Vec2 Vec2.add(self, Vec2 o) @operator(+) => { self.x + o.x, self.y + o.y };
fn Vec2 Vec2.scale(self, float f) @operator_s(*) => { self.x * f, self.y * f };
fn Vec2 Bag.get(&self, sz i) @operator([]) => self.items[i];
fn sz Bag.len(&self) @operator(len) => self.items.len;
fn int int.twice(self) => self * 2;
fn long long.dbl(self) => self * 2;
const sz FIRST = 0;
fn void main()
{
	Clock now;
	Clock due;
	long ms = (due - now).to_ms();
	Clock earlier = (now - (NanoDuration)5).sub((NanoDuration)1);
	Clock later = (now + 1).sub((NanoDuration)1);
	Vec2 v;
	float fx = (v + v).x + (2.0f * v).y;
	Bag bag;
	foreach (item : bag)
	{
		float z = item.x + bag[0].y;
	}
	char c;
	short s;
	uint u;
	long l;
	int a = (c + s).twice() + (int)(u + l).dbl();
	Vec2* vp = &v;
	float px = (*vp).x + vp[0].x + (&v).y;
	Vec2[] vs;
	float sx = vs[0].x + vs[1..2][0].x;
	bool ok;
	sz n;
	float tx = vs[ok ? 0 : 1].x + vs[n ?: 1].x + vs[app::ops::FIRST].x;
	sz sl = vs[ok ? 0 : 1 .. 2].len;
	float tail = vs[^1].y + vs[^2..].len;
	foreach (int k, Vec2 copy : vs) fx = copy.x + k;
	foreach (&ref : vs)
	{
		float q = (*ref).y;
	}
}
`;

fn LspPosition at(String needle, sz offset = 0)
{
	sz index = SOURCE.index_of(needle)!!;
	String before = SOURCE[:index];
	sz line_start = (before.rindex_of_char('\n') ?? -1) + 1;
	return { .line = before.count("\n"), .character = index - line_start + offset };
}

macro @with_project(; @body(LspProject* proj, Uri u))
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/ops.c3", SOURCE);
	@body(&proj, uri::from_file_path(tmem, "/virtual/ops.c3"));
}

fn String hover_at(LspProject* proj, Uri u, String needle, sz offset = 0) => hover::hover(proj, u, at(needle, offset)) ?? "";

fn void operator_overloads_type_binary_expressions() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "to_ms();").contains("fn long NanoDuration.to_ms(self)"));
		assert(hover_at(proj, u, "sub((NanoDuration)1);\n\tClock later").contains("fn Clock Clock.sub("));
		assert(hover_at(proj, u, "x + (2.0f").contains("float x"));
		assert(hover_at(proj, u, "y;\n\tBag").contains("float y"));
	};
}

fn void numeric_operands_are_promoted() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "twice() +").contains("fn int int.twice(self)"));
		assert(hover_at(proj, u, "dbl()").contains("fn long long.dbl(self)"));
		assert(hover_at(proj, u, "sub((NanoDuration)1);\n\tVec2").contains("fn Clock Clock.sub("));
	};
}

fn void indexing_and_foreach_use_element_type() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "x + bag[0]").contains("float x"));
		assert(hover_at(proj, u, "y;\n\t}").contains("float y"));
		assert(hover_at(proj, u, "x + vs[1").contains("float x"));
		assert(hover_at(proj, u, "x;\n\tbool ok").contains("float x"));
	};
}

fn void pointer_operators_keep_pointee_type() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "x + vp[0]").contains("float x"));
		assert(hover_at(proj, u, "x + (&v)").contains("float x"));
		assert(hover_at(proj, u, "y;\n\tVec2[]").contains("float y"));
	};
}

fn bool completes(LspProject* proj, Uri u, String needle, String label)
{
	foreach (item : completion::resolve(proj, u, at(needle))!!)
	{
		if (item.label == label) return true;
	}
	return false;
}

fn void completion_tells_index_from_slice() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(completes(proj, u, "x + vs[n", "x") && !completes(proj, u, "x + vs[n", "len"));
		assert(completes(proj, u, "x + vs[app", "x"));
		assert(completes(proj, u, "x;\n\tsz sl", "x"));
		assert(completes(proj, u, "len;\n\tfloat tail", "len") && !completes(proj, u, "len;\n\tfloat tail", "x"));
	};
}

fn void from_end_index_and_reference_foreach() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "y + vs[^2").contains("float y"));
		assert(completes(proj, u, "len;\n\tforeach", "len") && !completes(proj, u, "len;\n\tforeach", "y"));
		assert(hover_at(proj, u, "y;\n\t}\n}").contains("float y"));
	};
}

fn void completion_types_receivers_in_crlf_files() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String source = "module app;\r\nstruct Vec2\r\n{\r\n\tfloat x;\r\n}\r\nfn void main()\r\n{\r\n\tVec2[] vs;\r\n\tbool ok;\r\n\tfloat a = vs[ok ? 0 : 1].x;\r\n}\r\n";
	proj.workspace.process_file("/virtual/crlf.c3", source);
	Uri u = uri::from_file_path(tmem, "/virtual/crlf.c3");
	bool found;
	foreach (item : completion::resolve(&proj, u, { .line = 9, .character = 27 })!!)
	{
		if (item.label == "x") found = true;
	}
	assert(found);
}

fn void edited_out_methods_stop_resolving() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String with_method = "module app;\nstruct Vec2\n{\n\tfloat x;\n}\nfn float Vec2.len2(self) => self.x;\nfn void main()\n{\n\tVec2 v;\n\tfloat a = v.len2();\n}\n";
	String without = "module app;\nstruct Vec2\n{\n\tfloat x;\n}\nfn void main()\n{\n\tVec2 v;\n\tfloat a = v.len2();\n}\n";
	Uri u = uri::from_file_path(tmem, "/virtual/edit.c3");
	proj.workspace.process_file("/virtual/edit.c3", with_method);
	assert((hover::hover(&proj, u, { .line = 9, .character = 14 }) ?? "").contains("Vec2.len2"));
	proj.workspace.process_file("/virtual/edit.c3", without);
	assert(!(hover::hover(&proj, u, { .line = 8, .character = 14 }) ?? "").contains("Vec2.len2"));
}

fn void vector_methods_resolve_by_element_type() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String source = `module app::vec;
macro double double[<*>].total(double[<*>] x) => x[0];
macro float float[<*>].total(float[<*>] x) => x[0];

module app::shape <Num>;
import app::vec;
struct Box
{
	Num[<2>] size;
}
fn Num Box.area(self) => (Num)self.size.total();

module app;
import app::vec, app::shape;
fn void main()
{
	double[<3>] f;
	double t = f.total();
}
`;
	proj.workspace.process_file("/virtual/vec.c3", source);
	Uri u = uri::from_file_path(tmem, "/virtual/vec.c3");
	sz exact = source.index_of("total();\n}")!!;
	sz generic = source.index_of("total();\n\nmodule")!!;
	assert((hover::hover(&proj, u, { .line = source[:exact].count("\n"), .character = 14 }) ?? "").contains("double[<*>].total"));
	LspPosition at_generic = { .line = source[:generic].count("\n"), .character = 41 };
	String both = hover::hover(&proj, u, at_generic) ?? "";
	assert(both.contains("double[<*>].total") && both.contains("float[<*>].total"), "%s", both);
	assert(definition::goto_definition(&proj, u, at_generic)!!.len == 2);
	assert(!(hover::hover(&proj, u, at_generic) ?? "").contains("Macro Expansion"));
}

fn void hover_shows_foreach_binding_types() @test
{
	@with_project(; LspProject* proj, Uri u)
	{
		assert(hover_at(proj, u, "item : bag").contains("Vec2 item"), "%s", hover_at(proj, u, "item : bag"));
		assert(hover_at(proj, u, "ref : vs").contains("Vec2* ref"));
		assert(hover_at(proj, u, "k, Vec2").contains("int k"));
		assert(hover_at(proj, u, "copy : vs").contains("Vec2 copy"));
	};
}

fn void members_of_compound_literals_resolve() @test
{
	String source = "module demo;\nstruct Point { int x; }\nfn int Point.twice(self) => self.x * 2;\nfn int f() => (Point){ .x = 1 }.twice();\nfn int g() => (Point){ 1 }.x;\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	Uri u = uri::from_file_path(mem, "/virtual/literal.c3");
	defer u.free();
	proj.workspace.process_file("/virtual/literal.c3", source);
	String method = hover::hover(&proj, u, { .line = 3, .character = 33 }) ?? "";
	assert(method.contains("fn int Point.twice(self)"), "%s", method);
	String field = hover::hover(&proj, u, { .line = 4, .character = 27 }) ?? "";
	assert(field.contains("int x"), "%s", field);
}

fn void members_behind_the_address_of_an_optional_resolve() @test
{
	String source = "module demo;\nstruct Point { int side; }\nfn Point? make() => {};\nfn void main()\n{\n\tPoint? made = make();\n\tvar address @safeinfer = &made;\n\t(void)address.side;\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/address.c3", source);
	String field = hover::hover(&proj, uri::from_file_path(tmem, "/virtual/address.c3"), { .line = 7, .character = 15 }) ?? "";
	assert(field.contains("int side"), "%s", field);
}

fn void slicing_a_slice_keeps_its_type() @test
{
	String source = `module app::slices;
typedef Text = char[];
alias Words = Text;
typedef Quad = int[4];
fn Text Text.trim(self) => self;
fn Words Words.first(self) => self;
fn int int[].sum(self) => self[0];
fn void main()
{
	Text t;
	Words w;
	Quad q;
	int[4] a;
	Text r = t[1..].trim();
	Words f = w[:1].first();
	int s = q[:2].sum() + a[1..].sum();
}
`;
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/slices.c3", source);
	Uri u = uri::from_file_path(tmem, "/virtual/slices.c3");
	assert((hover::hover(&proj, u, { .line = 13, .character = 18 }) ?? "").contains("Text.trim"));
	assert((hover::hover(&proj, u, { .line = 14, .character = 18 }) ?? "").contains("Words.first"));
	assert((hover::hover(&proj, u, { .line = 15, .character = 16 }) ?? "").contains("int[].sum"));
	assert((hover::hover(&proj, u, { .line = 15, .character = 32 }) ?? "").contains("int[].sum"));
}

fn void conditions_after_try_unwrap_resolve() @test
{
	String source = `module app::cond;
typedef Text = char[];
fn Text Text.trim(self) => self;
fn sz? Text.find(self) => 0;
fn void main()
{
	Text h;
	if (try c = h.find() && h[:c].trim().len == 0) {}
	if (try c = h.find() && h.trim().len == 0 && try d = h.find() && h.trim().len == d) {}
}
`;
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/cond.c3", source);
	Uri u = uri::from_file_path(tmem, "/virtual/cond.c3");
	assert((hover::hover(&proj, u, { .line = 7, .character = 32 }) ?? "").contains("Text.trim"));
	assert((hover::hover(&proj, u, { .line = 8, .character = 28 }) ?? "").contains("Text.trim"));
	assert((hover::hover(&proj, u, { .line = 8, .character = 68 }) ?? "").contains("Text.trim"));
	assert(definition::goto_definition(&proj, u, { .line = 8, .character = 82 })!!.len == 1);
}

fn void aliases_of_compile_time_types_resolve() @test
{
	// As the stdlib declares `CInt`: what a compile-time macro returns for a target constant.
	String source = "module app::cinterop;\nmacro typeid signed_from(sz $bits)\n{\n\t$switch $bits:\n\t\t$case 64: return long;\n\t\t$case 32: return int;\n\t\t$default: $error(\"Invalid bitsize\");\n\t$endswitch\n}\nconst C_INT = $$C_INT_SIZE;\nalias CInt = signed_from(C_INT);\nalias Other = $Typefrom(int::typeid);\nfn int int.twice(self) => self * 2;\nfn void main()\n{\n\tCInt c = 1;\n\tOther o = 2;\n\tint r = c.twice() + o.twice();\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/ct.c3", source);
	Uri u = uri::from_file_path(tmem, "/virtual/ct.c3");
	assert((hover::hover(&proj, u, { .line = 17, .character = 12 }) ?? "").contains("int.twice"));
	assert((hover::hover(&proj, u, { .line = 17, .character = 24 }) ?? "").contains("int.twice"));
}

struct TypeCase
{
	String decls;
	<* Statements in which `item|` marks the variable whose type is checked. *>
	String code;
	String type;
}

const String ITEMS = "struct Items { long[4] all; }\nfn long Items.at(&self, sz idx) @operator([]) => 1;\nfn sz Items.count(&self) @operator(len) => 4;\n";
const String TABLE = "struct Table { long all; }\nfn long? Table.at(&self, String key) @operator([]) => 1;\nfn long* Table.ref(&self, String key) @operator(&[]) => &self.all;\n";
const String CELLS = "struct Cells { long[4] all; }\nfn long* Cells.ref(&self, sz idx) @operator(&[]) => &self.all[idx];\nfn sz Cells.count(&self) @operator(len) => 4;\n";

const TypeCase[*] INDEXED = {
	// Indexing through an `inline` member, an alias and a typedef.
	{ "struct Buf { inline int[] all; }", "Buf buf; var item @safeinfer = buf[0]; item|;", "int" },
	{ "struct Buf { inline int[4] all; }", "Buf buf; var item @safeinfer = buf[^1]; item|;", "int" },
	{ "struct Buf { inline int[] all; }\nstruct Outer { inline Buf buf; }", "Outer outer; var item @safeinfer = outer[0]; item|;", "int" },
	{ "struct Buf { inline int[] all; }\nalias Alias = Buf;", "Alias buf; var item @safeinfer = buf[0]; item|;", "int" },
	{ "struct Buf <Type> { inline Type[] all; }", "Buf{char} buf; var item @safeinfer = buf[0]; item|;", "char" },
	{ ITEMS +++ "struct Buf { inline Items all; }", "Buf buf; var item @safeinfer = buf[0]; item|;", "long" },
	{ ITEMS +++ "alias Alias = Items;", "Alias items; var item @safeinfer = items[0]; item|;", "long" },
	{ "typedef Def = int[4];", "Def def; var item @safeinfer = def[0]; item|;", "int" },
	{ "constdef Name : String { ONE = \"one\" }", "Name name = ONE; var item @safeinfer = name[0]; item|;", "char" },
	// Invalid C3: a typedef gets neither the overloads nor the `inline` member of its base type.
	{ ITEMS +++ "typedef Def = inline Items;", "Def def; var item @safeinfer = def[0]; item|;", "var" },
	{ "struct Buf { inline int[] all; }\ntypedef Def = Buf;", "Def def; var item @safeinfer = def[0]; item|;", "var" },
	// The overload of the struct wins over the one of its `inline` member.
	{ "struct Buf { inline int[] all; }\nfn char Buf.at(&self, sz idx) @operator([]) => 1;", "Buf buf; var item @safeinfer = buf[0]; item|;", "char" },
	// Addresses.
	{ "struct Buf { inline int[] all; }", "Buf buf; var item @safeinfer = &buf[0]; item|;", "int*" },
	{ TABLE, "Table table; var item @safeinfer = &table[\"one\"]; item|;", "long*" },
	{ TABLE, "Table table; var item @safeinfer = table[\"one\"]; (void)item|;", "long?" },
	{ "typedef Text = char*;", "Text text; var item @safeinfer = &text[0]; item|;", "Text" },
	// Slices.
	{ "struct Buf { inline int[] all; }", "Buf buf; var item @safeinfer = buf[0..1]; item|;", "int[]" },
	{ "struct Buf { inline int[] all; }\ntypedef Def = Buf;", "Def def; var item @safeinfer = def[0..1]; item|;", "int[]" },
	{ "struct Buf { inline int[] all; }\nfn char Buf.at(&self, sz idx) @operator([]) => 1;", "Buf buf; var item @safeinfer = buf[0..1]; item|;", "int[]" },
	{ "", "void* data; var item @safeinfer = data[0..1]; item|;", "char[]" },
	// Iteration, also through a pointer.
	{ "", "int[4]* numbers; foreach (item : numbers) { item|; }", "int" },
	{ "", "int[4]* numbers; foreach (&item : numbers) { item|; }", "int*" },
	{ ITEMS, "Items* items; foreach (item : items) { item|; }", "long" },
	{ CELLS, "Cells cells; foreach (item : cells) { item|; }", "long" },
	{ CELLS, "Cells* cells; foreach (&item : cells) { item|; }", "long*" },
	{ "enum Kind { FIRST, SECOND }\nstruct Buf { int[2] all; }\nfn int Buf.at(&self, Kind kind) @operator([]) => 1;\nfn sz Buf.count(&self) @operator(len) => 2;", "Buf buf; foreach (item, value : buf) { item|; }", "Kind" },
	{ ITEMS, "Items items; foreach (item, value : items) { item|; }", "sz" },
	// Invalid C3: `foreach` does not look into an `inline` member.
	{ "struct Buf { inline int[] all; }", "Buf buf; foreach (item : buf) { item|; }", "var" },
};

<* Type completion shows for the variable `item` at the mark of `source`. *>
fn String item_type(LspProject* proj, MarkedSource source) @local
{
	proj.workspace.process_file("/virtual/app.c3", source.text);
	foreach (item : completion::resolve(proj, uri::from_file_path(tmem, "/virtual/app.c3"), source.at)!!)
	{
		if (item.label == "item") return item.detail;
	}
	return "";
}

fn void check_types(TypeCase[] samples) @local
{
	foreach (sample : samples)
	{
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		MarkedSource source = marked_source_fixture::parse(string::tformat("module app;\n%s\nfn void main()\n{\n\t%s\n}\n", sample.decls, sample.code));
		String type = item_type(&proj, source);
		assert(type == sample.type, "'%s' is not '%s' in\n%s", type, sample.type, source.text);
	}
}

fn void indexes_slices_and_iteration_have_the_type_of_the_element() @test => check_types(&INDEXED);

const String POINT = "struct Point { int x; int[] all; }\nfn int Point.get(&self) => 1;\nfn int twice(int arg) => arg;\nmacro int @lazy(#arg) => 1;\nalias Call = fn int(int);\nalias Pointer = int*;\ntypedef Number = int;\nstruct Vec { int x; }\nfn Vec Vec.add(self, Vec other) @operator(+) => self;";

const TypeCase[*] OPTIONALS = {
	{ POINT, "Point? opt = {}; var item @safeinfer = opt.x; (void)item|;", "int?" },
	{ POINT, "Point? opt = {}; var item @safeinfer = opt.get(); (void)item|;", "int?" },
	{ POINT, "Point? opt = {}; var item @safeinfer = opt.all[0]; (void)item|;", "int?" },
	{ POINT, "Point? opt = {}; var item @safeinfer = opt.all[0..1]; (void)item|;", "int[]?" },
	{ POINT, "Point? opt = {}; var item @safeinfer = &opt.all[0]; (void)item|;", "int*?" },
	{ POINT, "Point? opt = {}; var item @safeinfer = opt!!.x; item|;", "int" },
	{ POINT, "Point point; int? num = 1; var item @safeinfer = point.all[num]; (void)item|;", "int?" },
	{ POINT, "int? num = 1; var item @safeinfer = twice(num); (void)item|;", "int?" },
	{ POINT, "int? num = 1; var item @safeinfer = @lazy(num); item|;", "int" },
	{ POINT, "Call? call = &twice; var item @safeinfer = call(1); (void)item|;", "int?" },
	{ POINT, "int? num = 1; int one = 1; var item @safeinfer = num + one; (void)item|;", "int?" },
	{ POINT, "int? num = 1; int one = 1; var item @safeinfer = one << num; (void)item|;", "int?" },
	{ POINT, "Vec? opt = {}; Vec vec; var item @safeinfer = vec + opt; (void)item|;", "Vec?" },
	{ POINT, "int? num = 1; var item @safeinfer = num > 1; (void)item|;", "bool?" },
	{ POINT, "int? num = 1; var item @safeinfer = !num; (void)item|;", "bool?" },
	{ POINT, "int? num = 1; var item @safeinfer = (Number)num; (void)item|;", "Number?" },
	{ POINT, "int? num = 1; var item @safeinfer = (Point) { .x = num }; (void)item|;", "Point?" },
	{ POINT, "int? num = 1; var item @safeinfer = num ?? 1; item|;", "int" },
	{ POINT, "int? num = 1; var item @safeinfer = num = 2; item|;", "int" },
	{ POINT, "int*? ptr = null; var item @safeinfer = *ptr; (void)item|;", "int?" },
	{ POINT, "Pointer ptr; var item @safeinfer = *ptr; item|;", "int" },
};

fn void an_expression_is_optional_when_an_operand_is() @test => check_types(&OPTIONALS);

const TypeCase[*] LITERALS = {
	{ "", "var item @safeinfer = 2147483647; item|;", "int" },
	{ "", "var item @safeinfer = 4294967295; item|;", "long" },
	{ "", "var item @safeinfer = 9223372036854775808; item|;", "int128" },
	{ "", "var item @safeinfer = 1u; item|;", "uint" },
	{ "", "var item @safeinfer = 4294967296U; item|;", "ulong" },
	{ "", "var item @safeinfer = 1L; item|;", "long" },
	{ "", "var item @safeinfer = 1ul; item|;", "ulong" },
	{ "", "var item @safeinfer = 1ll; item|;", "int128" },
	{ "", "var item @safeinfer = 1ull; item|;", "uint128" },
	{ "", "var item @safeinfer = 0xFFFF_FFFF; item|;", "uint" },
	{ "", "var item @safeinfer = 0x100000000; item|;", "long" },
	{ "", "var item @safeinfer = 0xFFFFFFFFFFFFFFFF; item|;", "ulong" },
	{ "", "var item @safeinfer = 0b11; item|;", "int" },
	{ "", "var item @safeinfer = 1.0; item|;", "double" },
	{ "", "var item @safeinfer = 1.0f; item|;", "float" },
	{ "", "var item @safeinfer = -1e3F; item|;", "float" },
	{ "", "var item @safeinfer = 0x1p3f; item|;", "float" },
	{ "", "var item @safeinfer = 'a'; item|;", "char" },
	{ "", "var item @safeinfer = '\\x41'; item|;", "char" },
	{ "", "var item @safeinfer = 'a\\n'; item|;", "ushort" },
	{ "", "var item @safeinfer = 'abc'; item|;", "uint" },
	{ "", "var item @safeinfer = 'abcde'; item|;", "ulong" },
	{ "", "var item @safeinfer = 'abcdefghi'; item|;", "uint128" },
	{ "", "var item @safeinfer = 'é';\n\titem|;", "ushort" },
	{ "", "var item @safeinfer = '\\U0001F600'; item|;", "uint" },
	{ "", "var item @safeinfer = 'a' + 'b'; item|;", "int" },
	{ "", "var item @safeinfer = x\"ab cd\"; item|;", "char[2]" },
};

fn void literals_have_the_type_of_their_value_and_suffix() @test => check_types(&LITERALS);

const String KINDS = "struct Point { int x; }\nfn int Point.get(&self) => 1;\nstruct Embedding { inline Point base; }\nstruct Sized { int x; }\nfn uint Sized.count(&self) @operator(len) => 1;\nstruct Box <Type> { Type held; }\nfn Type Box.get(&self) => self.held;\nfn int twice(int arg) => arg;\ninterface Runner {}\ntypedef Id = int;\ntypedef Scale = inline double;\nalias Small = char;\nconstdef Level : inline int { LOW = 1 }\nfaultdef BAD;\nconst int COUNT = 3;";
const String VALUES = "Point point; Embedding embedding; bool yes; int one; long big; char letter; Id id; Scale scale; Small small; Level level; int[] all; int[4] array; String text; char[] bytes; int[<2>] vec; any anything; Runner runner; ";

const TypeCase[*] EXPRESSIONS = {
	// `a ? b : c` has the type both sides convert to.
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? point : point; item|;", "Point" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? 1 : 2.0; item|;", "double" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? letter : letter; item|;", "char" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? letter : big; item|;", "long" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? &point : null; item|;", "void*" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? &embedding : &point; item|;", "Point*" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? &array : all; item|;", "int[]" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? all : &one; item|;", "int*" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? text : bytes; item|;", "char[]" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? runner : anything; item|;", "any" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? one : vec; item|;", "int[<2>]" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? -1 : id; item|;", "Id" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? level : one; item|;", "int" },
	{ KINDS, VALUES +++ "var item @safeinfer = yes ? one : BAD~; (void)item|;", "int?" },
	{ KINDS, VALUES +++ "var item @safeinfer = true ??? 1 : 2.0; item|;", "int" },
	{ KINDS, VALUES +++ "var item @safeinfer = one ?: big; item|;", "long" },
	{ KINDS, "int? opt = 1; long big; var item @safeinfer = opt ?? big; item|;", "long" },
	{ KINDS, "int? opt = 1; long? big = 1; var item @safeinfer = opt ?? big; (void)item|;", "long?" },
	// Arithmetic on small integers gives an `int`.
	{ KINDS, VALUES +++ "var item @safeinfer = small + small; item|;", "int" },
	{ KINDS, VALUES +++ "var item @safeinfer = id + COUNT; item|;", "Id" },
	{ KINDS, VALUES +++ "var item @safeinfer = scale * -2.0; item|;", "Scale" },
	{ KINDS, VALUES +++ "var item @safeinfer = level & 1; item|;", "Level" },
	{ KINDS, VALUES +++ "var item @safeinfer = level + one; item|;", "int" },
	// Functions and faults are values.
	{ KINDS, "var item @safeinfer = &twice; item|;", "fn int(int)" },
	{ KINDS, "var held @safeinfer = &twice; var item @safeinfer = &held; item|;", "fn int(int)*" },
	{ KINDS, "var item @safeinfer = &Point.get; item|;", "fn int(Point*)" },
	{ KINDS, "var item @safeinfer = &Box{char}.get; item|;", "fn char(Box{char}*)" },
	{ KINDS, "Box{char} box; var item @safeinfer = Box{char}.get(&box); item|;", "char" },
	{ KINDS, "var item @safeinfer = fn int(int arg) => arg; item|;", "fn int(int)" },
	{ KINDS, "var item @safeinfer = BAD; item|;", "fault" },
	// Compiler functions and constants.
	{ KINDS, VALUES +++ "var item @safeinfer = lengthof(all); item|;", "sz" },
	{ KINDS, "Sized sized; var item @safeinfer = lengthof(sized); item|;", "uint" },
	{ KINDS, VALUES +++ "var item @safeinfer = $defined(one); item|;", "bool" },
	{ KINDS, VALUES +++ "var item @safeinfer = $stringify(one); item|;", "String" },
	{ KINDS, "var item @safeinfer = $embed(\"app.c3\"); item|;", "char[]" },
	{ KINDS, "var item @safeinfer = $embed(\"app.c3\", 4)[0]; item|;", "char" },
	{ KINDS, "var item @safeinfer = $$LINE; item|;", "sz" },
	{ KINDS, "var item @safeinfer = $$FILE; item|;", "String" },
	{ KINDS, "var item @safeinfer = $$C_INT_SIZE; item|;", "int" },
	{ KINDS, "var item @safeinfer = &$$FUNCTION; item|;", "fn void()" },
	{ KINDS, "var held @safeinfer = fn char(int arg) { var item @safeinfer = &$$FUNCTION; item|; return 'a'; };", "fn char(int)" },
	{ KINDS, "var held @safeinfer = fn int(int arg) { var item @safeinfer = $$FUNCTION(arg); item|; return item; };", "int" },
};

fn void choices_functions_and_compiler_values_have_a_type() @test => check_types(&EXPRESSIONS);

const String MACROS = `struct Point { int x; Point* next; }
struct Outer { inline Point base; }
enum Kind { FIRST, SECOND }
fn int? parse(int value) => value;
fn int twice(int value) => value;
macro types(value) { if (value > 1) return value; return 2.0; }
macro fails(value) { if (value > 1) return NOT_FOUND~; return value; }
macro only_fails() { return NOT_FOUND~; }
macro @rethrows(#value) { var copy = #value!; return copy; }
macro empty(value) {}
macro dead(value) { return value; return 2.0; }
macro switched(value) { switch (value) { case 1: return value; default: return value; } return "a"; }
macro by_type(value) { $if $Typeof(value) == int: return 1; $else return "a"; $endif }
macro by_kind(value) { $switch $Typeof(value)::kind: $case SIGNED_INT: $case UNSIGNED_INT: return 1ul; $case POINTER: return *value; $default: return value; $endswitch }
macro case_type($Type) { $switch $Type: $case Point: return "a"; $default: return 1; $endswitch }
macro by_field(value) { $if $defined(value.x): return value.x; $else return value; $endif }
macro @in_range($value) { $switch $value: $case 0..9: return 'a'; $default: return 2.0; $endswitch }
macro @in_words($word) { $switch $word: $case "one": return 1; $default: return $word; $endswitch }
macro @by_value($kind) { $if $kind == Kind.FIRST: return 1; $else return "a"; $endif }
macro local(value) { var copy = value; return copy; }
macro alias_type(value) { var $Base = $Typeof(*value); $Base copy = *value; return copy; }
macro in_branch(value) { $if $Typeof(value) == int: long out = value; $else String out = "a"; $endif return out; }
macro preset(first, second = 2.0) => second;
macro given($Type, #init = ...) @safemacro { $if $defined(#init): return 1; $else return 2.0; $endif }
macro @code(#value) => #value;
macro first_arg(...) => $vaarg[0];
macro last_arg(...) => $vaarg[^1];
macro count_args(...) => $vaarg.len;
macro pass_on(...) => first_arg(...$vaarg);
macro apply(func, value) => func(value);
macro Point.ref(&self) => self;
macro Point.copy(self) => self;
macro Point.scaled(self, by) => self.x * by;
alias OuterAlias = Outer;
macro by_parent(value) { $if $Typeof(value)::parent == Point: return 1; $else $if $Typeof(value)::parent == void: return "a"; $endif $endif }
macro stop() @noreturn { while (true) {} }
macro @each(list; @body(each)) { foreach (value : list) @body(value); }
macro @each_long(list; @body(long each)) { @body(1); }
macro @with(value; @body(each)) { $if $Typeof(value)::kind == POINTER: @body(*value); $else @body(value); $endif }`;
const String ARGUMENTS = "Point point; Point* ref = &point; Point[] points; int one; long big; double real; int? maybe; bool yes; ";

const TypeCase[*] MACRO_RESULTS = {
	// All returned values convert to one type, which is optional when one of them can fail.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = types(one); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = types(maybe); (void)item|;", "double?" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = fails(one); (void)item|;", "int?" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @rethrows(parse(1)); (void)item|;", "int?" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = yes ? one : stop(); item|;", "int" },
	// A `return` that is never reached is ignored.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = dead(one); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = switched(one); item|;", "int" },
	// `$if` and `$switch` only compile the branch these arguments select.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_type(one); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_type(big); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_kind(one); item|;", "ulong" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_kind(ref); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_kind(real); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = case_type(Outer); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = case_type(int); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_field(point); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_field(real); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @in_range(3); item|;", "char" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @in_range(30); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @in_words(\"one\"); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @in_words(\"two\"); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @by_value(Kind.FIRST); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @by_value(Kind.SECOND); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = in_branch(one); item|;", "long" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = in_branch(real); item|;", "String" },
	// A parameter has the type of its argument.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = local(point); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = alias_type(ref); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = preset(1); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = preset(1, one); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = preset(1, second: one); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = given(int); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = given(int, 3); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @code(maybe); (void)item|;", "int?" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = @code(point).x; item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = first_arg(point, 1); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = last_arg(point, 1); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = count_args(1, 2); item|;", "sz" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = pass_on(point); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = apply(&twice, 1); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = local(types(local(one))); item|;", "double" },
	// `parent` is the type of the `inline` member, or `void`.
	{ MACROS, "Outer outer; var item @safeinfer = by_parent(outer); item|;", "int" },
	{ MACROS, "OuterAlias outer; var item @safeinfer = by_parent(outer); item|;", "int" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_parent(point); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_parent(one); item|;", "String" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = by_parent(ref); item|;", "String" },
	// `self` has the type of the value the macro is called on.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = point.ref(); item|;", "Point*" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = ref.copy(); item|;", "Point" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = point.scaled(2.0); item|;", "double" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = point.ref().copy().scaled(big); item|;", "long" },
	// The trailing body gets the values the macro passes to `@body`.
	{ MACROS, ARGUMENTS +++ "@each(points; item) { item|; };", "Point" },
	{ MACROS, ARGUMENTS +++ "@each_long(points; item) { item|; };", "long" },
	{ MACROS, ARGUMENTS +++ "@with(ref; item) { item|; };", "Point" },
	{ MACROS, ARGUMENTS +++ "@with(one; item) { item|; };", "int" },
	// Invalid C3: no variable can hold these.
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = only_fails(); (void)item|;", "void?" },
	{ MACROS, ARGUMENTS +++ "var item @safeinfer = empty(one); item|;", "void" },
};

fn void a_macro_call_has_the_type_its_body_returns_for_the_arguments() @test => check_types(&MACRO_RESULTS);

const String LENGTHS = "const int[*] LIST = { 1, 2, 3 };\nconst String TEXT = \"four\";\nconst String RAW = `a``\\n\"`;\nmacro int[*] open_array() => (int[*]) { 1, 2, 3 };\nmacro sized(int[*] value) => value;\nmacro text(char[*] value) => value;\nmacro pass($value) => text($value);\nmacro endless(char[*] value) => endless($Typeof(value)::name);";

const TypeCase[*] INFERRED_LENGTHS = {
	{ LENGTHS, "int[*] held = { 1, 2, 3 }; var item @safeinfer = held; item|;", "int[3]" },
	{ LENGTHS, "int[*] held = { [5] = 1 }; var item @safeinfer = held; item|;", "int[6]" },
	{ LENGTHS, "int[*] held = { [1..3] = 1, [2] = 3 }; var item @safeinfer = held; item|;", "int[4]" },
	{ LENGTHS, "int[<*>] held = { 1, 2 }; var item @safeinfer = held; item|;", "int[<2>]" },
	{ LENGTHS, "int[2][*] held = { { 1, 2 }, { 3, 4 }, { 5, 6 } }; var item @safeinfer = held; item|;", "int[2][3]" },
	{ LENGTHS, "int[4] fixed; int[*] held = fixed; var item @safeinfer = held; item|;", "int[4]" },
	{ LENGTHS, "char[*] held = \"abc\"; var item @safeinfer = held; item|;", "char[3]" },
	{ LENGTHS, "char[*] held = \"a\\n\\x41é\"; var item @safeinfer = held; item|;", "char[5]" },
	{ LENGTHS, "char[*] held = \"ab\" \"cd\"; var item @safeinfer = held; item|;", "char[4]" },
	{ LENGTHS, "char[*] held = \"ab\" +++ \"c\"; var item @safeinfer = held; item|;", "char[3]" },
	{ LENGTHS, "char[*] held = TEXT; var item @safeinfer = held; item|;", "char[4]" },
	{ LENGTHS, "char[*] held = RAW; var item @safeinfer = held; item|;", "char[5]" },
	{ LENGTHS, "ichar[*] held = \"abc\"; var item @safeinfer = held; item|;", "ichar[3]" },
	{ LENGTHS, "char[<*>] held = \"abc\"; var item @safeinfer = held; item|;", "char[<3>]" },
	{ LENGTHS, "char[*] held = x\"ab cd\"; var item @safeinfer = held; item|;", "char[2]" },
	{ LENGTHS, "var item @safeinfer = (int[*]) { 1, 2 }; item|;", "int[2]" },
	{ LENGTHS, "var item @safeinfer = open_array(); item|;", "int[3]" },
	{ LENGTHS, "var item @safeinfer = sized({ 1, 2 }); item|;", "int[2]" },
	{ LENGTHS, "var item @safeinfer = &LIST; item|;", "int[3]*" },
	{ LENGTHS, "var item @safeinfer = pass(\"abc\"); item|;", "char[3]" },
	// Invalid C3: the macro never stops calling itself.
	{ LENGTHS, "var item @safeinfer = endless(\"abc\"); item|;", "var" },
};

fn void an_open_array_has_the_length_of_its_value() @test => check_types(&INFERRED_LENGTHS);

const String GENERICS = "module gen <Type>;\nstruct Box { Type held; }\nfn Type Box.get(&self) => self.held;\nmodule pair <First, Second>;\nstruct Pair { First one; Second two; }\nmodule app;\nimport gen, pair;\nstruct Point { int x; }\nalias Any <Kind> = Box{Kind};\nalias Half <Kind> = Pair{Kind, int};\nalias Swap <Left, Right> = Pair{Right, Left};\nalias Slices <Kind> = Box{Kind[]};\nfn Kind Any.first(&self) => self.held;\nfn Kind* Any.ref(&self) => &self.held;\nfn Kind Any.at(&self, sz idx) @operator([]) => self.held;\nmacro Any.like(&self) { Kind other; return other; }\nfn Kind Half.last(&self) => self.one;\nfn Right Swap.last_of(&self) => self.one;\nfn Kind Slices.head(&self) => self.held[0];\nfn Type Box.more(&self) => self.held;\n";
const String GENERIC_VALUES = "Any{Point} some; Box{Point} box; Half{Point} half; Swap{int, Point} swap; Slices{Point} slices; ";

const TypeCase[*] GENERIC_METHODS = {
	// Methods declared on an alias that names its own parameters.
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some.first(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = box.first(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some.first().x; item|;", "int" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some.ref(); item|;", "Point*" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some[0]; item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some.like(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = half.last(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = swap.last_of(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = slices.head(); item|;", "Point" },
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = some.get(); item|;", "Point" },
	// A method declared outside the module of the generic type.
	{ GENERICS, GENERIC_VALUES +++ "var item @safeinfer = box.more(); item|;", "Point" },
};

fn void a_method_of_a_generic_type_names_the_parameters_of_its_receiver() @test => check_types(&GENERIC_METHODS);

const String RECURSIVE = "struct Point { int x; }\nstruct Outer { inline Point base; }\nmacro root($Type) { $if $Type::parent != void: return root($Type::parent); $else return ($Type){}; $endif }\nmacro down($num) { $if $num == 0: return 1.5; $else return down($num - 1); $endif }\nmacro last(...) { $if $vaarg.len == 1: return $vaarg[0]; $else return last(...$vaarg[1..]); $endif }\nmacro target(value) { $if $Typeof(value)::kind == POINTER: return target(*value); $else return value; $endif }\nmacro forever(value) => forever(value);\nmacro spread(value) { if (value) return spread(spread(value)); return spread(spread(value)); }\nmacro first($arg) { $switch second($arg): $case second(1): return 1; $default: return first(second($arg)); $endswitch }\nmacro second($arg) { $if first($arg) == second(first($arg)): return 1; $else return first(1); $endif }\n";

const TypeCase[*] RECURSIONS = {
	{ RECURSIVE, "var item @safeinfer = root(Outer); item|;", "Point" },
	{ RECURSIVE, "var item @safeinfer = down(3); item|;", "double" },
	{ RECURSIVE, "var item @safeinfer = last(1, 2.0, true); item|;", "bool" },
	{ RECURSIVE, "Point** deep; var item @safeinfer = target(deep); item|;", "Point" },
	// Invalid C3: these macros never stop calling themselves.
	{ RECURSIVE, "var item @safeinfer = forever(1); item|;", "var" },
	{ RECURSIVE, "var item @safeinfer = spread(1); item|;", "var" },
	{ RECURSIVE, "var item @safeinfer = first(1); item|;", "var" },
	{ RECURSIVE, "var item @safeinfer = second(2); item|;", "var" },
};

fn void a_macro_can_call_itself() @test => check_types(&RECURSIONS);

const String OPERANDS = "int one = 1; long big = 2; int? maybe = 1; bool yes; void* raw; int[<4>] ints; int[<6>] six; float[<4>] floats; bool[<4>] mask; int*[<4>] ptrs; ";

const TypeCase[*] BUILTINS = {
	// Returns the type of an argument.
	{ "", OPERANDS +++ "var item @safeinfer = $$max(one, 2); item|;", "int" },
	{ "", OPERANDS +++ "var item @safeinfer = $$sqrt(floats); item|;", "float[<4>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$abs(maybe); (void)item|;", "int?" },
	{ "", OPERANDS +++ "var item @safeinfer = $$select(mask, ints, ints); item|;", "int[<4>]" },
	// Returns the type a pointer points to, or the element of a vector.
	{ "", OPERANDS +++ "var item @safeinfer = $$volatile_load(&big); item|;", "long" },
	{ "", OPERANDS +++ "var item @safeinfer = $$reduce_add(ints); item|;", "int" },
	{ "", OPERANDS +++ "var item @safeinfer = $$reduce_fadd(floats, 1.0); item|;", "float" },
	// A stored value takes the type of the target, or keeps its own when the target is a `void*`.
	{ "", OPERANDS +++ "var item @safeinfer = $$volatile_store(&big, 1); item|;", "long" },
	{ "", OPERANDS +++ "var item @safeinfer = $$volatile_store(&big, maybe); (void)item|;", "long?" },
	{ "", OPERANDS +++ "var item @safeinfer = $$atomic_fetch_add(&big, one, false, 2, 0); item|;", "long" },
	{ "", OPERANDS +++ "var item @safeinfer = $$compare_exchange(&big, 1, 2, false, false, 2, 2, 0); item|;", "long" },
	{ "", OPERANDS +++ "var item @safeinfer = $$atomic_store(raw, one, false, 0, 0); item|;", "int" },
	// Always returns the same type.
	{ "", OPERANDS +++ "var item @safeinfer = $$any_make(&one, int::typeid); item|;", "any" },
	{ "", OPERANDS +++ "var item @safeinfer = $$get_rounding_mode(); item|;", "int" },
	{ "", OPERANDS +++ "var item @safeinfer = $$str_hash(\"a\"); item|;", "uint" },
	{ "", OPERANDS +++ "var item @safeinfer = $$sysclock(); item|;", "ulong" },
	{ "", OPERANDS +++ "var item @safeinfer = $$rnd(); item|;", "double" },
	{ "", OPERANDS +++ "var item @safeinfer = $$str_find(\"abc\", \"b\"); item|;", "sz" },
	{ "", OPERANDS +++ "var item @safeinfer = $$syscall(39); item|;", "uptr" },
	{ "", OPERANDS +++ "var item @safeinfer = $$wasm_memory_grow(0, 1); item|;", "iptr" },
	{ "", OPERANDS +++ "var item @safeinfer = $$str_upper(\"a\"); item|;", "String" },
	{ "", OPERANDS +++ "var item @safeinfer = $$frameaddress(0); item|;", "void*" },
	// Returns a type built from the arguments.
	{ "", OPERANDS +++ "var item @safeinfer = $$overflow_add(one, one, &one); item|;", "bool" },
	{ "", OPERANDS +++ "var item @safeinfer = $$veccomplt(ints, ints); item|;", "bool[<4>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$swizzle(ints, 0, 1); item|;", "int[<2>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$swizzle2(ints, ints, 0, 5, 2); item|;", "int[<3>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$gather(ptrs, mask, ints, 0); item|;", "int[<4>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$int_to_mask(one, 5); item|;", "bool[<5>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$mask_to_int(mask); item|;", "char" },
	{ "", OPERANDS +++ "var item @safeinfer = $$mask_to_int((bool[<20>]){}); item|;", "uint" },
	{ "", OPERANDS +++ "var item @safeinfer = $$matrix_mul(six, six, 2, 3, 2); item|;", "int[<4>]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$wstr16(\"héy\"); item|;", "ushort[4]" },
	{ "", OPERANDS +++ "var item @safeinfer = $$wstr32(\"ab\", false); item|;", "uint[2]" },
	// Invalid C3: nothing to hold, or wrong arguments.
	{ "", OPERANDS +++ "var item @safeinfer = $$trap(); item|;", "void" },
	{ "", OPERANDS +++ "var item @safeinfer = $$select(mask); item|;", "var" },
	{ "", OPERANDS +++ "var item @safeinfer = $$swizzle(ints); item|;", "var" },
	{ "", OPERANDS +++ "var item @safeinfer = $$int_to_mask(one, one); item|;", "var" },
	{ "", OPERANDS +++ "var item @safeinfer = $$wstr16(\"ab\", yes); item|;", "var" },
	{ "", OPERANDS +++ "var item @safeinfer = $$max(); item|;", "var" },
};

fn void a_builtin_call_has_the_type_c3c_gives_it() @test => check_types(&BUILTINS);

const String VECTORS = "typedef Def = inline int[<4:simd>];\nstruct Gen <Type> { Type[<4:simd>] simd; Type[<4>] plain; }\nmacro kind_of(value) { $if $Typeof(value) == int[<4:simd>]: return 'a'; $else return 1.5; $endif }\nfn char int[<4:simd>].who(self) => 'a';\nfn double int[<4>].who(self) => 1.5;\nmacro int int[<*>].any_len(self) => self[0];\n";
const String VECTOR_VALUES = "int[<4:simd>] simd; int[<4>] plain; float[<4:simd>] floats; int*[<4:simd>] ptrs; Def def; bool yes; Gen{int} gen; ";

const TypeCase[*] SIMD_VECTORS = {
	// A SIMD vector wins over a plain one, on either side.
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd + plain; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = plain + simd; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = yes ? simd : plain; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = yes ? plain : simd; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = plain + plain; item|;", "int[<4>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd * 2; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = 2 * simd; item|;", "int[<4:simd>]" },
	// A typedef converts to the other side, as it is.
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = def + plain; item|;", "int[<4>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = plain + def; item|;", "int[<4>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = def + simd; item|;", "int[<4:simd>]" },
	// What is made from a SIMD vector is one.
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = -simd; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd.xy; item|;", "int[<2:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = plain.xy; item|;", "int[<2>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd[0..1]; item|;", "int[]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = $$veccomplt(simd, simd); item|;", "bool[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = $$swizzle(simd, 0, 1); item|;", "int[<2:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = $$gather(ptrs, (bool[<4:simd>]){}, simd, 4); item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = $$matrix_mul(floats, floats, 2, 2, 2); item|;", "float[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = gen.simd; item|;", "int[<4:simd>]" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = gen.plain; item|;", "int[<4>]" },
	// The two are different types, each with its own methods.
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = kind_of(simd); item|;", "char" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = kind_of(plain); item|;", "double" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd.who(); item|;", "char" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = plain.who(); item|;", "double" },
	{ VECTORS, VECTOR_VALUES +++ "var item @safeinfer = simd.any_len(); item|;", "int" },
};

fn void simd_vectors_are_types_of_their_own() @test => check_types(&SIMD_VECTORS);

struct TargetBits
{
	OsType os;
	ArchType arch;
	<* `$$C_SHORT_SIZE`, `$$C_INT_SIZE`, `$$C_LONG_SIZE`, `$$C_LONG_LONG_SIZE` and `$$POINTER_SIZE`, as c3c has them. *>
	int[5] bits;
}

fn void sizes_of_c_types_follow_the_target() @test
{
	const String[*] NAMES = { "$$C_SHORT_SIZE", "$$C_INT_SIZE", "$$C_LONG_SIZE", "$$C_LONG_LONG_SIZE", "$$POINTER_SIZE" };
	foreach (target : (TargetBits[*]){
		{ LINUX, X86_64, { 16, 32, 64, 64, 64 } },
		{ WIN32, X86_64, { 16, 32, 32, 64, 64 } },
		{ LINUX, X86, { 16, 32, 32, 64, 32 } },
		{ UNKNOWN, AVR, { 16, 16, 32, 64, 16 } },
	})
	{
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		foreach (idx, name : NAMES)
		{
			proj.workspace.ctx.target.os = target.os;
			proj.workspace.ctx.target.arch = target.arch;
			MarkedSource source = marked_source_fixture::parse(string::tformat("module app;\nmacro pick() { $switch %s: $case 16: return 'a'; $case 32: return 1; $case 64: return 1l; $endswitch }\nfn void main()\n{\n\tvar item @safeinfer = pick();\n\titem|;\n}\n", name));
			String type = item_type(&proj, source);
			test::eq(type, target.bits[idx] == 16 ? "char" : target.bits[idx] == 32 ? "int" : "long");
		}
	}
}
