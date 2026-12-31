module lsp::value_members_test;
import analyzer, lsp, uri, lsp::marked_source_fixture, std::collections::list, std::sort;

const String PATH = "/virtual/app.c3";

struct MembersCase
{
	<* `main` is written after these. *>
	String decls;
	<* Declares the variable `value`, or names a type. *>
	String subject;
	<* The members c3c finds in it, sorted. *>
	String members;
}

const String CURSOR = "module app;\nstruct Cursor { int state; }\nfn void Cursor.init(&self) {}\n";
const String BOX = "module app;\nstruct Box <Type> { Type item; }\nfn void Box.put(&self) {}\n";
const String COLOR = "module app;\nenum Color : (int hex) { RED { 1 } }\nfn void Color.paint(self) {}\n";
const String SHADE = "module app;\nenum Shade { DARK }\nfn void Shade.paint(self) {}\n";
const String RUNNER = "module app;\ninterface Base { fn void stop(); }\ninterface Runner : Base { fn void run(); fn void rest() @optional; }\nfn void Runner.of_runner(self) {}\n";
const String RACER = RUNNER +++ "struct Racer (Runner) { int speed; }\nfn void Racer.run(&self) @dynamic {}\nfn void Racer.stop(&self) @dynamic {}\n";
const String SHAPES = "module app;\nstruct First { int first; }\nfn void First.of_first(&self) {}\nstruct Second { int second; }\nfn void Second.of_second(&self) {}\nalias Chosen = false ? First : Second;\n";

const String NAME = "module app;\nconstdef Name : String { ON = \"on\" }\nfn void String.of_string(self) {}\n";

const MembersCase[*] INHERITED = {
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\n", "Outer value;", "init inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer value;", "init inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nalias Again = Alias;\nstruct Outer { inline Again inner; }\n", "Outer value;", "init inner state" },
	{ CURSOR +++ "alias Alias = $Typeof((Cursor) {});\nstruct Outer { inline Alias inner; }\n", "Outer value;", "init inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nfn void Alias.on_alias(&self) {}\nstruct Outer { inline Alias inner; }\n", "Outer value;", "init inner on_alias state" },
	{ SHAPES +++ "struct Outer { inline Chosen inner; }\n", "Outer value;", "inner of_second second" },
	{ CURSOR +++ "typedef Def = Cursor;\nfn void Def.of_def(&self) {}\nstruct Outer { inline Def inner; }\n", "Outer value;", "inner of_def state" },
	{ CURSOR +++ "typedef Def = inline Cursor;\nfn void Def.of_def(&self) {}\nstruct Outer { inline Def inner; }\n", "Outer value;", "init inner of_def state" },
	{ CURSOR +++ "typedef Def = inline Cursor;\nalias Alias = Def;\nstruct Outer { inline Alias inner; }\n", "Outer value;", "init inner state" },
	{ BOX +++ "struct Outer { inline Box{int} inner; }\n", "Outer value;", "inner item put" },
	{ BOX +++ "alias Alias = Box{int};\nstruct Outer { inline Alias inner; }\n", "Outer value;", "inner item put" },
	{ BOX +++ "fn void Box{int}.of_int(&self) {}\nfn void Box{float}.of_float(&self) {}\nalias Alias = Box{int};\nstruct Outer { inline Alias inner; }\n", "Outer value;", "inner item of_int put" },
	{ BOX +++ "typedef Def <Type> = inline Box{Type};\nstruct Outer { inline Def{int} inner; }\n", "Outer value;", "inner item put" },
	{ BOX +++ "struct Outer <Type> { inline Box{Type} inner; }\n", "Outer{int} value;", "inner item put" },
	{ CURSOR +++ "struct Outer <Type> { inline Type inner; }\n", "Outer{Cursor} value;", "init inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nstruct Outer <Type> { inline Type inner; }\nalias Bound = Outer{Alias};\n", "Bound value;", "init inner state" },
	{ CURSOR +++ "struct Outer <Type> { inline Type inner; }\nalias Twice = Outer{Outer{Cursor}};\n", "Twice value;", "init inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nstruct Middle { inline Alias inner; }\nalias Again = Middle;\nstruct Outer { inline Again middle; }\n", "Outer value;", "init inner middle state" },
	{ "module app;\nunion Cursor { int state; float other; }\nalias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer value;", "inner other state" },
	{ "module app;\nbitstruct Cursor : int { int state : 0..3; }\nalias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer value;", "inner state" },
	{ "module app;\nstruct Cursor { int first; struct { int state; } struct nested { int deep; } }\nalias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer value;", "first inner nested state" },
	{ CURSOR +++ "struct Outer { int own; struct nested { inline Cursor inner; } }\n", "Outer outer; var value @safeinfer = outer.nested;", "init inner state" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\n", "Outer outer; Outer* value = &outer;", "init inner state" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\nalias Pointer = Outer*;\n", "Pointer value;", "init inner state" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\n", "Outer outer; Outer* pointer = &outer; Outer** value = &pointer;", "" },
	// An `inline` pointer passes on no members.
	{ CURSOR +++ "struct Outer { inline Cursor* inner; }\n", "Outer value;", "inner" },
	{ CURSOR +++ "alias Pointer = Cursor*;\nstruct Outer { inline Pointer inner; }\n", "Outer value;", "inner" },
	{ CURSOR +++ "typedef Pointer = inline Cursor*;\n", "Pointer value;", "" },
	{ CURSOR +++ "typedef Pointer = Cursor*;\n", "Pointer value;", "" },
	// A typedef without `inline` only has the fields its base type declares itself.
	{ CURSOR +++ "typedef Def = Cursor;\n", "Def value;", "state" },
	{ CURSOR +++ "alias Alias = Cursor;\ntypedef Def = Alias;\n", "Def value;", "state" },
	{ CURSOR +++ "typedef Def = inline Cursor;\n", "Def value;", "init state" },
	{ CURSOR +++ "typedef Middle = Cursor;\nfn void Middle.of_middle(&self) {}\ntypedef Def = inline Middle;\n", "Def value;", "of_middle state" },
	{ CURSOR +++ "typedef Middle = inline Cursor;\nfn void Middle.of_middle(&self) {}\ntypedef Def = Middle;\n", "Def value;", "state" },
	{ CURSOR +++ "typedef Middle = inline Cursor;\nfn void Middle.of_middle(&self) {}\ntypedef Def = inline Middle;\n", "Def value;", "init of_middle state" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\ntypedef Def = Outer;\n", "Def value;", "inner" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\ntypedef Def = inline Outer;\n", "Def value;", "init inner state" },
	{ SHAPES +++ "typedef Def = inline Chosen;\n", "Def value;", "of_second second" },
	{ COLOR +++ "typedef Def = Color;\n", "Def value;", "description hex ordinal" },
	{ COLOR +++ "typedef Def = inline Color;\n", "Def value;", "description hex ordinal paint" },
	{ RUNNER +++ "typedef Def = Runner;\n", "Def value;", "ptr rest run stop type" },
	{ RUNNER, "Runner value;", "of_runner ptr rest run stop type" },
	// Methods added to an interface only reach the interfaces directly extending it.
	{ RUNNER +++ "fn void Base.of_base(self) {}\n", "Runner value;", "of_base of_runner ptr rest run stop type" },
	{ RUNNER +++ "fn void Base.of_base(self) {}\ninterface Deep : Runner { fn void dive(); }\n", "Deep value;", "dive of_runner ptr rest run stop type" },
	{ RUNNER +++ "fn void Base.of_base(self) {}\ntypedef Def = inline Runner;\n", "Def value;", "of_base of_runner ptr rest run stop type" },
	{ RACER, "Racer value;", "run speed stop" },
	{ RACER +++ "struct Outer { inline Racer inner; }\n", "Outer value;", "inner run speed stop" },
	{ COLOR +++ "struct Outer { inline Color inner; }\n", "Outer value;", "description hex inner ordinal paint" },
	{ "module app;\nstruct Outer { inline char[] inner; }\nfn void char[].of_slice(self) {}\n", "Outer value;", "inner len of_slice ptr" },
	{ "module app;\nalias Bytes = char[];\nstruct Outer { inline Bytes inner; }\n", "Outer value;", "inner len ptr" },
	{ "module app;\ntypedef Bytes = char[];\nstruct Outer { inline Bytes inner; }\n", "Outer value;", "inner len ptr" },
	{ "module app;\nstruct Outer { inline char[4] inner; }\n", "Outer value;", "inner len" },
	{ "module app;\nstruct Outer { inline String inner; }\nfn void String.of_string(self) {}\nfn void char[].of_slice(self) {}\n", "Outer value;", "inner len of_slice of_string ptr" },
	{ "module app;\nalias Pair = float[<2>];\nstruct Outer { inline Pair inner; }\nfn void float[<2>].of_vector(self) {}\n", "Outer value;", "g inner len of_vector r x xx xy y yx yy" },
	{ "module app;\ntypedef Pair = inline float[<2>];\n", "Pair value;", "g len r x xx xy y yx yy" },
	{ "module app;\nstruct Outer { inline typeid inner; }\n", "Outer value;", "inner kind len names parent size" },
	{ "module app;\nstruct Outer { inline any inner; }\n", "Outer value;", "inner ptr" },
	{ "module app;\ntypedef Def = inline any;\n", "Def value;", "ptr type" },
	{ "module app;\ntypedef Name = String;\nfn void String.of_string(self) {}\n", "Name value;", "len ptr" },
	{ "module app;\ntypedef Name = inline String;\nfn void String.of_string(self) {}\n", "Name value;", "len of_string ptr" },
	{ "module app;\nfn void void*.of_pointer(self) {}\n", "void* value;", "of_pointer" },
	{ "module app;\nfn void void*.of_pointer(self) {}\ntypedef Handle = inline void*;\n", "Handle value;", "of_pointer" },
	{ "module app;\nconstdef Flag : inline int { ON = 1 }\nfn void int.of_int(self) {}\nfn void Flag.of_flag(self) {}\n", "Flag value;", "of_flag of_int" },
	{ "module app;\nconstdef Flag : int { ON = 1 }\nfn void int.of_int(self) {}\nfn void Flag.of_flag(self) {}\n", "Flag value;", "of_flag" },
	{ "module app;\nconstdef Name : inline String { ON = \"on\" }\nfn void String.of_string(self) {}\n", "Name value;", "len of_string ptr" },
	{ "module app;\nconstdef Flag : inline int { ON = 1 }\nfn void int.of_int(self) {}\nstruct Outer { inline Flag inner; }\n", "Outer value;", "inner of_int" },
	// A constdef without `inline` only has the built-in properties of its backing type.
	{ NAME, "Name value;", "len ptr" },
	{ NAME +++ "typedef Def = inline Name;\n", "Def value;", "len ptr" },
	{ NAME +++ "alias Alias = Name;\n", "Alias value;", "len ptr" },
	{ NAME, "Name name; Name* value = &name;", "len ptr" },
	{ NAME, "var value @safeinfer = Name.ON;", "len ptr" },
	{ "module app;\nalias Pair = float[<2>];\nconstdef Lane : Pair { LEFT = { 1, 2 } }\n", "Lane value;", "g len r x xx xy y yx yy" },
	{ "module app;\nfaultdef BAD;\nconstdef Issue : fault { ONE = BAD }\n", "Issue value;", "description type" },
	{ COLOR +++ "constdef Pick : Color { ONE = Color.RED }\n", "Pick value;", "description ordinal" },
	{ CURSOR +++ "constdef Spot : Cursor { ORIGIN = { 1 } }\n", "Spot value;", "" },
	{ CURSOR +++ "constdef Spot : inline Cursor { ORIGIN = { 1 } }\n", "Spot value;", "init state" },
};

<*
 Members of the type itself: inherited methods, but no inherited fields.
*>
const MembersCase[*] NAMED = {
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\n", "Outer", "init inner" },
	{ CURSOR +++ "alias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer", "init inner" },
	{ CURSOR +++ "typedef Def = Cursor;\n", "Def", "state" },
	{ CURSOR +++ "typedef Def = inline Cursor;\n", "Def", "init state" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\ntypedef Def = inline Outer;\n", "Def", "init inner" },
	{ SHADE, "Shade", "DARK paint" },
	{ SHADE +++ "alias Alias = Shade;\n", "Alias", "DARK paint" },
	{ SHADE +++ "typedef Def = Shade;\n", "Def", "" },
	{ SHADE +++ "typedef Def = inline Shade;\n", "Def", "paint" },
	{ SHADE +++ "struct Outer { inline Shade inner; }\n", "Outer", "inner paint" },
	{ RUNNER, "Runner", "of_runner rest run" },
	{ RUNNER +++ "fn void Base.of_base(self) {}\n", "Runner", "of_runner rest run" },
	{ "module app;\nstruct Outer { inline char[] inner; }\nfn void char[].of_slice(self) {}\n", "Outer", "inner of_slice" },
};

<*
 An initializer can also set the inherited fields, even those behind a typedef.
*>
const MembersCase[*] INITIALIZED = {
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\n", "Outer", "inner state" },
	{ CURSOR +++ "alias Alias = Cursor;\nstruct Outer { inline Alias inner; }\n", "Outer", "inner state" },
	{ CURSOR +++ "typedef Def = inline Cursor;\nstruct Outer { inline Def inner; }\n", "Outer", "inner state" },
	{ CURSOR +++ "typedef Def = Cursor;\nstruct Outer { inline Def inner; }\n", "Outer", "inner state" },
	{ CURSOR +++ "struct Middle { inline Cursor inner; }\ntypedef Def = Middle;\nstruct Outer { inline Def middle; }\n", "Outer", "inner middle state" },
	{ CURSOR +++ "struct Outer { inline Cursor* inner; }\n", "Outer", "inner" },
	{ BOX +++ "alias Alias = Box{int};\nstruct Outer { inline Alias inner; }\n", "Outer", "inner item" },
	{ CURSOR +++ "typedef Def = Cursor;\n", "Def", "state" },
	{ CURSOR +++ "constdef Spot : Cursor { ORIGIN = { 1 } }\n", "Spot", "state" },
	{ CURSOR +++ "constdef Spot : inline Cursor { ORIGIN = { 1 } }\ntypedef Def = Spot;\n", "Def", "state" },
};

struct HidingCase
{
	String decls;
	<* Uses a member; `|` marks its name. *>
	String use;
	<* The declaration c3c picks. The ones it hides have other types. *>
	String shown;
}

const String HIDDEN_FIELD = "module app;\nenum Kind { ONE }\nstruct Cursor { Kind state; }\ntypedef Def = Cursor;\nfn char Def.state(&self) => 0;\n";

const HidingCase[*] HIDING = {
	{ CURSOR +++ "struct Outer { inline Cursor inner; char init; }\n", "Outer value; value.|init;", "char init" },
	{ CURSOR +++ "struct Outer { inline Cursor inner; }\nfn char Outer.state(&self) => 0;\n", "Outer value; value.|state;", "fn char Outer.state(&self)" },
	{ "module app;\nstruct Outer { inline int[] inner; char len; }\n", "Outer value; value.|len;", "char len" },
	{ "module app;\nstruct Outer { inline int[] inner; }\nfn char Outer.len(&self) => 0;\n", "Outer value; value.|len;", "fn char Outer.len(&self)" },
	{ RUNNER +++ "typedef Def = Runner;\nfn char Def.run(self) => 0;\n", "Def value; value.|run;", "fn char Def.run(self)" },
	{ CURSOR +++ "typedef Middle = inline Cursor;\nfn char Middle.state(&self) => 0;\nstruct Outer { inline Middle inner; }\n", "Outer value; value.|state;", "fn char Middle.state(&self)" },
	// Fields win over the methods of the typedefs in between.
	{ "module app;\nstruct Cursor { char state; }\ntypedef Middle = inline Cursor;\nfn int Middle.state(&self) => 0;\ntypedef Def = inline Middle;\n", "Def value; value.|state;", "char state" },
	{ HIDDEN_FIELD, "Def value; value.|state;", "fn char Def.state(&self)" },
	// In an initializer the name is always the field, not the method.
	{ HIDDEN_FIELD, "Def value = { .|state = ONE };", "Kind state" },
	{ HIDDEN_FIELD, "Def value = { |ONE };", "Kind.ONE" },
	{ CURSOR +++ "constdef Spot : Cursor { ORIGIN = { 1 } }\n", "Spot value = { .|state = 1 };", "int state" },
};

const String HOLDER = "struct Holder @public { Cursor held; }\nstruct Outer @public { inline Cursor inner; }\ntypedef Def @public = inline Cursor;\nfn Cursor make() @public => {};\n";
const String METHODS = "fn void Cursor.init(&self) {}\nmacro int Cursor.twice(&self) => self.state * 2;\nfn Cursor Cursor.plus(self, Cursor other) @operator(+) => other;\nfn Cursor Cursor.at(&self, sz idx) @operator([]) => *self;\n";
const String IN_PRIVATE_MODULE = "module lib @private;\nstruct Cursor { int state; }\n" +++ METHODS +++ HOLDER +++ "module app;\nimport lib;\n";
const String IN_LOCAL_MODULE = "module lib @local;\nstruct Cursor { int state; }\n" +++ METHODS +++ HOLDER +++ "module app;\nimport lib;\n";
const String ON_PRIVATE_TYPE = "module lib;\nstruct Cursor @private { int state; }\n" +++ METHODS +++ HOLDER +++ "module app;\nimport lib;\n";
const String ON_LOCAL_TYPE = "module lib;\nstruct Cursor @local { int state; }\n" +++ METHODS +++ HOLDER +++ "module app;\nimport lib;\n";
const String MARKED_THEMSELVES = "module lib;\nstruct Cursor { int state; }\nfn void Cursor.init(&self) @private {}\nmacro int Cursor.twice(&self) @local => self.state * 2;\nfn Cursor Cursor.plus(self, Cursor other) @operator(+) @private => other;\nfn Cursor Cursor.at(&self, sz idx) @operator([]) @local => *self;\n" +++ HOLDER +++ "module app;\nimport lib;\n";
const String[*] HIDDEN = { IN_PRIVATE_MODULE, IN_LOCAL_MODULE, ON_PRIVATE_TYPE, ON_LOCAL_TYPE, MARKED_THEMSELVES };

<*
 A local variable, and its members other than those of `Cursor`.
*>
struct ReachedCase
{
	String local;
	String others;
}

const ReachedCase[*] REACHED = {
	{ "var value @safeinfer = lib::make();", "" },
	{ "Holder holder; var value @safeinfer = holder.held;", "" },
	{ "Holder holder; var value @safeinfer = &holder.held;", "" },
	{ "Outer value;", "inner" },
	{ "Def value;", "" },
	{ "Holder holder; var value @safeinfer = holder.held + holder.held;", "" },
	{ "Holder holder; var value @safeinfer = holder.held[0];", "" },
};

<*
 A method added to each kind of type, and the members a value of that type then has.
*>
const MembersCase[*] EXTENDED = {
	{ "fn void Cursor.extra(&self) {}", "Cursor value;", "extra state" },
	{ "fn void Color.extra(self) {}", "Color value;", "description extra ordinal" },
	{ "fn void int.extra(self) {}", "int value;", "extra" },
	{ "fn void int[].extra(self) {}", "int[] value;", "extra len ptr" },
	{ "fn void int[3].extra(self) {}", "int[3] value;", "extra len" },
	{ "macro void int[*].extra(self) {}", "int[3] value;", "extra len" },
	{ "macro void int[<*>].extra(self) {}", "int[<2>] value;", "extra g len r x xx xy y yx yy" },
	{ "fn void String.extra(self) {}", "String value;", "extra len ptr" },
	{ "fn void fault.extra(self) {}", "fault value;", "description extra type" },
	{ "fn void typeid.extra(self) {}", "typeid value;", "extra inner kind len names parent size" },
	{ "fn void any.extra(self) {}", "any value;", "extra ptr type" },
};

fn String source_of(String decls, String use) => string::tformat("%sfn void main()\n{\n\t%s\n}\n", decls, use);

fn String sorted(String[] names) @local
{
	quicksort(names);
	return string::join(tmem, names, " ");
}

fn String members_offered(String marked) @local
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	MarkedSource source = marked_source_fixture::parse(marked);
	proj.workspace.process_file(PATH, source.text);
	List{String} labels;
	labels.tinit();
	foreach (item : completion::resolve(&proj, uri::from_file_path(tmem, PATH), source.at, { .triggerKind = INVOKED })!!) labels.push(item.label.tcopy());
	return sorted(labels.array_view());
}

fn String hover_at(String marked) @local
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	MarkedSource source = marked_source_fixture::parse(marked);
	proj.workspace.process_file(PATH, source.text);
	return hover::hover(&proj, uri::from_file_path(tmem, PATH), source.at)!!;
}

<*
 Checks that completion at the `|` in `use` lists exactly `members`, and that each has a hover and, unless built in,
 a definition.
*>
fn void check_members(String decls, String use, String members) @local => @pool()
{
	String offered = members_offered(source_of(decls, use));
	assert(offered == members, "%s\n%s\noffers: %s\nnot: %s", decls, use, offered, members);
	if (!members) return;
	foreach (name : members.tsplit(" "))
	{
		String marked = source_of(decls, use.treplace("|", string::tformat("|%s", name)));
		assert(hover_at(marked).contains(name), "%s\n%s\nno hover on %s", decls, use, name);
		if (@ok(ValueProperty::lookup_field(name, name)) || query::is_swizzle(name)) continue;
		LspProject proj;
		proj.init(mem);
		defer proj.free();
		MarkedSource source = marked_source_fixture::parse(marked);
		proj.workspace.process_file(PATH, source.text);
		assert((definition::goto_definition(&proj, uri::from_file_path(tmem, PATH), source.at) ?? {}).len, "%s\n%s\nno definition of %s", decls, use, name);
	}
}

fn void check_value(String decls, String local, String members) @local => check_members(decls, string::tformat("%s value.|;", local), members);

fn void a_value_has_what_its_type_embeds() @test
{
	foreach (entry : INHERITED) check_value(entry.decls, entry.subject, entry.members);
}

fn void a_type_has_its_own_fields_and_all_methods() @test
{
	foreach (entry : NAMED) check_members(entry.decls, string::tformat("%s.|;", entry.subject), entry.members);
}

fn void an_initializer_sets_every_embedded_field() @test
{
	foreach (entry : INITIALIZED) check_members(entry.decls, string::tformat("%s value = { .| = {} };", entry.subject), entry.members);
}

fn void the_nearest_member_hides_the_others() @test => @pool()
{
	foreach (entry : HIDING)
	{
		String shown = hover_at(source_of(entry.decls, entry.use));
		assert(shown.contains(entry.shown), "%s\n%s\nshows: %s\nnot: %s", entry.decls, entry.use, shown, entry.shown);
	}
}

fn void a_field_named_as_a_swizzle_shows_its_docs() @test => @pool()
{
	String shown = hover_at("module app;\nstruct Point { <* The docs. *> float x; }\nfn void main() { Point value; value.|x; }\n");
	assert(shown.contains("The docs."), "%s", shown);
}

fn void a_type_is_what_the_platform_of_the_code_makes_it() @test => @pool()
{
	const STRUCT = "struct Handle @feat(CUSTOM) { int state; }\n";
	const ALIAS = "alias Handle @feat(!CUSTOM) = void;\n";
	foreach (decls : (String[]) { STRUCT +++ ALIAS, ALIAS +++ STRUCT })
	{
		test::eq(members_offered(string::tformat("module app;\n$featdef CUSTOM;\n%sfn void use(Handle* value) @feat(CUSTOM)\n{\n\tvalue.|;\n}\n", decls)), "state");
	}
}

fn void a_long_chain_of_structs_is_followed() @test => @pool()
{
	DString decls;
	decls.tinit();
	decls.append("module app;\nstruct Link0 { int state; }\nfn void Link0.init(&self) {}\n");
	DString fields;
	fields.tinit();
	for (int depth = 1; depth <= 20; depth++)
	{
		decls.appendf("struct Link%d { inline Link%d link%d; }\n", depth, depth - 1, depth);
		fields.appendf("link%d ", depth);
	}
	check_value(decls.str_view(), "Link20 value;", sorted(string::tformat("%sinit state", fields.str_view()).tsplit(" ")));
}

fn void a_method_of_a_private_module_is_referenced_outside() @test => @pool()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	MarkedSource lib = marked_source_fixture::parse("module lib @private;\nstruct Cursor @public { int state; }\nfn void Cursor.|init(&self) {}\n");
	proj.workspace.process_file("/virtual/lib.c3", lib.text);
	proj.workspace.process_file(PATH, "module app;\nimport lib;\nfn void main()\n{\n\tCursor value;\n\tvalue.init();\n}\n");
	LspLocation[] found = references::find_references(&proj, uri::from_file_path(tmem, "/virtual/lib.c3"), lib.at, {})!!;
	test::eq(found.len, 1);
	test::eq(found[0].range.start.line, 5);
}

fn void a_method_is_reached_whatever_hides_its_module() @test
{
	foreach (decls : HIDDEN)
	{
		foreach (entry : REACHED) check_value(decls, entry.local, sorted(string::tformat("at init plus state twice %s", entry.others).trim().tsplit(" ")));
	}
}

fn void a_method_is_reached_without_importing_its_module() @test
{
	foreach (attribute : (String[]) { "", " @private", " @local" })
	{
		foreach (entry : EXTENDED)
		{
			String decls = string::tformat("module lib;\nstruct Cursor { int state; }\nenum Color { RED }\nmodule ext%s;\nimport lib;\n%s\nmodule app;\nimport lib;\n", attribute, entry.decls);
			check_value(decls, entry.subject, entry.members);
		}
	}
}
