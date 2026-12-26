module lsp::alias_receiver_test;
import lsp, uri;

const String PATH = "/virtual/app.c3";

const String TYPES = `module shapes;
struct Box <Type> { Type value; }
alias FloatBox = Box{float};
alias IntBox = Box{int};
struct Point { int x; }
alias Spot = Point;
alias Place = Spot;
enum Color { RED }
module app;
import shapes;
`;

struct ReceiverCase
{
	<* Declares the method `mark`. *>
	String method;
	<* Type of the value `mark` is called on. *>
	String type;
	<* Whether c3c finds the method. *>
	bool applies;
}

const ReceiverCase[*] CASES = {
	{ "fn void FloatBox.mark(self) {}", "FloatBox", true },
	{ "fn void FloatBox.mark(self) {}", "Box{float}", true },
	{ "fn void FloatBox.mark(self) {}", "IntBox", false },
	{ "fn void shapes::FloatBox.mark(self) {}", "FloatBox", true },
	{ "alias Other = shapes::FloatBox; fn void Other.mark(self) {}", "FloatBox", true },
	{ "fn void Box{float}.mark(self) {}", "FloatBox", true },
	{ "fn void Box{float}.mark(self) {}", "IntBox", false },
	{ "alias Any <Type> = Box{Type}; fn void Any{int}.mark(self) {}", "IntBox", true },
	{ "alias Any <Type> = Box{Type}; fn void Any{int}.mark(self) {}", "FloatBox", false },
	{ "alias Places = Box{Place}; fn void Places.mark(self) {}", "Box{Point}", true },
	{ "alias Inner = Box{Place[]}; alias Nested = Box{Inner}; alias Points = Box{Point[]}; fn void Nested.mark(self) {}", "Box{Points}", true },
	{ "alias Inner = Box{Place[]}; alias Nested = Box{Inner}; alias Ints = Box{int[]}; fn void Nested.mark(self) {}", "Box{Ints}", false },
	{ "fn void Spot.mark(self) {}", "Point", true },
	{ "fn void Spot.mark(self) {}", "Place", true },
	{ "fn void Place.mark(&self) {}", "Point", true },
	{ "fn void Place.mark(&self) {}", "Spot", true },
	{ "macro void Place.mark(self) {}", "Point", true },
	{ "alias Number = int; fn void Number.mark(self) {}", "int", true },
	{ "alias Text = String; fn void Text.mark(self) {}", "String", true },
	{ "alias Triple = float[<3>]; fn void Triple.mark(self) {}", "float[<3>]", true },
	{ "alias Triple = float[<3>]; fn void Triple.mark(self) {}", "float[<4>]", false },
	{ "alias Triple = float[3]; fn void Triple.mark(self) {}", "float[3]", true },
	{ "alias Floats = float[]; fn void Floats.mark(self) {}", "float[]", true },
	{ "alias Hue = Color; fn void Hue.mark(self) {}", "Color", true },
	{ "typedef Pin = inline Point; fn void Place.mark(self) {}", "Pin", true },
	{ "struct Pin { inline Point at; } fn void Place.mark(self) {}", "Pin", true },
	{ "alias Same = $Typeof((Point) {}); fn void Same.mark(self) {}", "Point", true },
};

fn String source_of(ReceiverCase entry) => string::tformat("%s%s\nfn void main()\n{\n\t%s a;\n\ta.mark();\n}\n", TYPES, entry.method, entry.type);

fn LspPosition call_position(String source)
{
	String before = source[:source.index_of("\ta.mark")!!];
	return { before.count("\n"), 3 };
}

fn bool offers_mark(LspProject* proj, LspPosition pos)
{
	foreach (item : completion::resolve(proj, uri::from_file_path(tmem, PATH), pos, { .triggerKind = INVOKED }) ?? {})
	{
		if (item.label == "mark") return true;
	}
	return false;
}

fn void a_method_on_an_alias_is_one_of_the_type_it_names() @test
{
	foreach (entry : CASES)
	{
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		String source = source_of(entry);
		proj.workspace.process_file(PATH, source);
		LspPosition pos = call_position(source);
		assert(offers_mark(&proj, pos) == entry.applies, "completion: %s on %s", entry.method, entry.type);
		LspLocation[] found = definition::goto_definition(&proj, uri::from_file_path(tmem, PATH), pos) ?? {};
		assert((found.len == 1) == entry.applies, "definition: %s on %s", entry.method, entry.type);
	}
}

fn void each_instance_has_its_own_method() @test
{
	String source = TYPES +++ "fn void FloatBox.mark(self) {}\nfn int IntBox.mark(self) => 1;\nfn void main()\n{\n\tIntBox a;\n\ta.mark();\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	String text = hover::hover(&proj, uri::from_file_path(tmem, PATH), call_position(source))!!;
	assert(text.contains("fn int"), "%s", text);
}

fn void an_operator_on_an_alias_applies_to_the_type() @test
{
	String source = TYPES +++ "fn FloatBox Place.add(self, Place other) @operator(+) => {};\nfn void FloatBox.mark(self) {}\nfn void main()\n{\n\tPoint p;\n\tPoint q;\n\t(p + q).mark();\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	String before = source[:source.index_of("mark();")!!];
	LspPosition pos = { before.count("\n"), 9 };
	assert(offers_mark(&proj, pos));
}

fn void a_changed_alias_moves_its_methods() @test
{
	String source = "module app;\nimport other;\nstruct Point { int x; }\nstruct Size { int w; }\nfn void Moved.mark(self) {}\nfn void main()\n{\n\tPoint a;\n\ta.mark();\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	LspPosition pos = call_position(source);
	assert(!offers_mark(&proj, pos));
	proj.workspace.process_file("/virtual/other.c3", "module other;\nimport app;\nalias Moved = Point;\n");
	assert(offers_mark(&proj, pos));
	proj.workspace.process_file("/virtual/other.c3", "module other;\nimport app;\nalias Moved = Size;\n");
	assert(!offers_mark(&proj, pos));
}

fn void a_method_on_an_alias_implements_the_interface() @test
{
	String[2] sources = {
		"module app;\ninterface Runner\n{\n\tfn void run();\n}\nstruct Point (Runner) { int x; }\nalias Spot = Point;\nfn void Spot.run(&self) @dynamic {}\nfn void main()\n{\n\tPoint a;\n\ta.run();\n}\n",
		"module app;\ninterface Runner\n{\n\tfn void run();\n}\nalias Racer = Runner;\nstruct Point (Racer) { int x; }\nfn void Point.run(&self) @dynamic {}\nfn void main()\n{\n\tPoint a;\n\ta.run();\n}\n",
	};
	foreach (source : sources)
	{
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		proj.workspace.process_file(PATH, source);
		Uri doc = uri::from_file_path(tmem, PATH);
		LspLocation[] declared = implementation::find_declarations(&proj, doc, { 7, 15 })!!;
		test::eq(declared.len, 1);
		test::eq(declared[0].range.start.line, 3);
		LspLocation[] implementing = implementation::find_implementations(&proj, doc, { 3, 10 })!!;
		test::eq(implementing.len, 1);
		test::eq(implementing[0].range.start.line, 7);
	}
}

fn void instances_on_an_alias_and_its_type_are_the_same() @test
{
	String source = TYPES +++ "struct Pin { int id; }\nstruct Left { int left; }\nstruct Right { int right; }\nfn Right Pin.plus_box(self, Box{Place} other) @operator(+) => {};\nfn Left Pin.plus_number(self, Box{int} other) @operator(+) => {};\nfn void main()\n{\n\tPin pin;\n\tBox{Point} box;\n\tint sum = (pin + box).right;\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	String before = source[:source.index_of("right;\n}\n")!!];
	String text = hover::hover(&proj, uri::from_file_path(tmem, PATH), { before.count("\n"), 23 })!!;
	assert(text.contains("int right"), "%s", text);
}

const String CHOICE = `module app;
$featdef CUSTOM;
struct First { int first; }
struct Second { int second; }
struct Third { int third; }
const bool YES = true;
const bool CUSTOM_SET = $feat(CUSTOM);
%s
fn void main()
{
	%s value;
	value.second = 1;
}
`;

struct ChoiceCase
{
	String alias_decl;
	String type;
	<* The members offered: those of `Second`, which c3c chooses, then those of what another target chooses. *>
	String members;
}

const ChoiceCase[*] CHOICES = {
	{ "alias Chosen = false ? First : Second;", "Chosen", "second mark" },
	{ "alias Chosen = true ? Second : First;", "Chosen", "second mark" },
	{ "alias Chosen = !YES ? First : Second;", "Chosen", "second mark" },
	{ "alias Chosen = (false ? First : Second);", "Chosen", "second mark" },
	{ "alias Chosen = false ? First : (false ? Third : Second);", "Chosen", "second mark" },
	{ "alias Chosen = false ? First : false ? Third : Second;", "Chosen", "second mark" },
	{ "alias Chosen = false ??? First : Second;", "Chosen", "second mark" },
	{ "alias Chosen = int::size == 8 ? First : Second;", "Chosen", "second mark" },
	{ "alias Chosen = $feat(CUSTOM) ? First : Second;", "Chosen", "second mark first" },
	{ "alias Chosen = CUSTOM_SET ? First : Second;", "Chosen", "second mark first" },
	{ "alias Chosen = false ? First : Second;", "Second", "second mark" },
	{ "alias Chosen = $feat(CUSTOM) ? First : Second;", "Second", "second mark" },
	{ "alias Chosen = false ? First : (false ? Third : Second);", "Second", "second mark" },
	{ "alias Other <Type> = Type::size == 8 ? First : Second; alias Chosen = Other{int};", "Other{int}", "second mark" },
};

fn void an_alias_chosen_by_a_ternary_is_the_chosen_type() @test
{
	foreach (entry : CHOICES)
	{
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		String source = string::tformat(CHOICE, entry.alias_decl.tconcat("\nfn void Chosen.mark(self) {}"), entry.type);
		proj.workspace.process_file(PATH, source);
		String before = source[:source.index_of("\tvalue.second")!!];
		DString labels;
		labels.tinit();
		foreach (item : completion::resolve(&proj, uri::from_file_path(tmem, PATH), { before.count("\n"), 7 }, { .triggerKind = INVOKED })!!)
		{
			labels.appendf(labels.len() ? " %s" : "%s", item.label);
		}
		assert(labels.str_view() == entry.members, "%s of type %s: %s", entry.alias_decl, entry.type, labels);
	}
}

struct ShownCase
{
	LspPosition pos;
	String hover;
	int[2] lines;
}

fn void every_type_the_target_can_choose_is_shown() @test
{
	String source = "module app;\n$featdef CUSTOM;\nstruct First { int size; }\nstruct Second { int size; }\nfn void First.get(&self) {}\nfn void Second.get(&self) {}\nalias Chosen = $feat(CUSTOM) ? First : Second;\nfn void main()\n{\n\tChosen value;\n\tvalue.size = 1;\n\tvalue.get();\n\tChosen* ptr = &value;\n\tptr.get();\n}\n";
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	Uri doc = uri::from_file_path(tmem, PATH);
	const FIELDS = "```c3\nint size; // Second\nint size; // First\n```";
	const METHODS = "```c3\nfn void Second.get(&self);\nfn void First.get(&self);\n```";
	foreach (entry : (ShownCase[]) { { { 10, 8 }, FIELDS, { 3, 2 } }, { { 11, 8 }, METHODS, { 5, 4 } }, { { 13, 6 }, METHODS, { 5, 4 } } })
	{
		LspLocation[] found = definition::goto_definition(&proj, doc, entry.pos)!!;
		test::eq(found.len, 2);
		foreach (idx, line : entry.lines) test::eq(found[idx].range.start.line, line);
		test::eq(hover::hover(&proj, doc, entry.pos)!!, entry.hover);
	}
}

fn void a_method_on_a_choice_is_one_of_every_type() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String source = "module app;\n$featdef CUSTOM;\nstruct First { int size; }\nstruct Second { int size; }\nalias Chosen = $feat(CUSTOM) ? First : Second;\nfn void Chosen.mark(self) {}\nfn void main() @feat(CUSTOM)\n{\n\tFirst value;\n\tvalue.mark();\n}\n";
	proj.workspace.process_file(PATH, source);
	assert(offers_mark(&proj, { 9, 8 }));
}

fn void a_known_choice_shows_only_its_type() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, "module app;\nstruct First { int size; }\nstruct Second { int size; }\nalias Chosen = false ? First : Second;\nfn void main()\n{\n\tChosen value;\n\tvalue.size = 1;\n}\n");
	LspLocation[] found = definition::goto_definition(&proj, uri::from_file_path(tmem, PATH), { 7, 8 })!!;
	test::eq(found.len, 1);
	test::eq(found[0].range.start.line, 2);
}

fn void an_alias_choosing_by_itself_ends() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, "module app;\nalias Chosen = Chosen::size == 4 ? int : Chosen;\nfn void main()\n{\n\tChosen value;\n\tvalue.a;\n}\n");
	(void)completion::resolve(&proj, uri::from_file_path(tmem, PATH), { 5, 7 }, { .triggerKind = INVOKED });
}

fn void an_interface_listed_by_an_alias_elsewhere_is_implemented() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/lib.c3", "module lib;\ninterface Runner\n{\n\tfn void run();\n}\nalias Racer = Runner;\n");
	proj.workspace.process_file(PATH, "module app;\nimport lib;\nstruct Point (Racer) { int x; }\nfn void Point.run(&self) @dynamic {}\n");
	Uri lib = uri::from_file_path(tmem, "/virtual/lib.c3");
	LspLocation[] types = implementation::find_implementations(&proj, lib, { 1, 12 })!!;
	test::eq(types.len, 1);
	test::eq(types[0].range.start.line, 2);
	LspLocation[] methods = implementation::find_implementations(&proj, lib, { 3, 10 })!!;
	test::eq(methods.len, 1);
	test::eq(methods[0].range.start.line, 3);
}
