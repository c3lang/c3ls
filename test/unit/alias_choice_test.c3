module lsp::alias_choice_test;
import lsp, uri;

const String PATH = "/virtual/choice.c3";

const String SOURCE = `module app;
$featdef CUSTOM;
struct First { int size; }
struct Second { int size; }
<* Doc of First.get. *>
fn void First.get(&self) {}
<* Doc of Second.get. *>
fn void Second.get(&self) {}
alias Chosen = $feat(CUSTOM) ? First : Second;
fn void run()
{
	Chosen value = { .size = 1 };
	value.get();
	value.size = 2;
}
fn void main()
{
	Second second;
	second.get();
	run();
}
`;

macro void @in_project(String source; @body(LspProject* proj, Uri doc))
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file(PATH, source);
	@body(&proj, uri::from_file_path(tmem, PATH));
}

struct UsesCase
{
	LspPosition pos;
	<* Lines of the references found. *>
	String references;
	<* Lines a rename changes. *>
	String renamed;
}

const UsesCase[*] USES = {
	{ { 5, 15 }, "5 12", "5 7 12 18" },
	{ { 7, 16 }, "7 12 18", "5 7 12 18" },
	{ { 12, 8 }, "5 7 12 18", "5 7 12 18" },
	{ { 18, 9 }, "7 12 18", "5 7 12 18" },
	{ { 2, 20 }, "2 11 13", "2 3 11 13" },
	{ { 3, 21 }, "3 11 13", "2 3 11 13" },
	{ { 11, 19 }, "2 3 11 13", "2 3 11 13" },
	{ { 13, 8 }, "2 3 11 13", "2 3 11 13" },
};

fn void a_member_of_a_choice_is_a_use_of_every_declaration() @test
{
	@in_project(SOURCE; LspProject* proj, Uri doc)
	{
		foreach (entry : USES)
		{
			DString lines;
			lines.tinit();
			foreach (idx, found : references::find_references(proj, doc, entry.pos, { .includeDeclaration = true })!!) lines.appendf(idx ? " %d" : "%d", found.range.start.line);
			assert(lines.str_view() == entry.references, "references at %d: %s", entry.pos.line, lines);

			DString renamed;
			renamed.tinit();
			WorkspaceEdit edit = rename::rename(proj, doc, entry.pos, "other")!!;
			test::eq(edit.documentChanges.len, 1);
			foreach (idx, change : edit.documentChanges[0].edits) renamed.appendf(idx ? " %d" : "%d", change.range.start.line);
			assert(renamed.str_view() == entry.renamed, "rename at %d: %s", entry.pos.line, renamed);
		}
	};
}

fn void a_designator_goes_to_the_field_of_every_type() @test
{
	@in_project(SOURCE; LspProject* proj, Uri doc)
	{
		LspLocation[] found = definition::goto_definition(proj, doc, { 11, 19 })!!;
		test::eq(found.len, 2);
		test::eq(found[0].range.start.line, 3);
		test::eq(found[1].range.start.line, 2);
	};
}

fn void several_declarations_show_no_docs() @test
{
	@in_project(SOURCE; LspProject* proj, Uri doc)
	{
		assert(!hover::hover(proj, doc, { 12, 8 })!!.contains("Doc of"));
		assert(hover::hover(proj, doc, { 18, 9 })!!.contains("Doc of Second.get"));
	};
}

fn void a_call_on_a_choice_calls_every_method() @test
{
	@in_project(SOURCE; LspProject* proj, Uri doc)
	{
		HierarchyItem[] called = call_hierarchy::prepare(proj, doc, { 12, 8 })!!;
		test::eq(called.len, 2);
		test::eq(called[0].detail, "Second");
		test::eq(called[1].detail, "First");
		test::eq(call_hierarchy::incoming(proj, called[0])!!.len, 2);
		CallHierarchyIncomingCall[] calls = call_hierarchy::incoming(proj, called[1])!!;
		test::eq(calls.len, 1);
		test::eq(calls[0].from.name, "run");
		HierarchyItem[] run = call_hierarchy::prepare(proj, doc, { 9, 9 })!!;
		test::eq(call_hierarchy::outgoing(proj, run[0])!!.len, 2);
	};
}

const String INTERFACES = `module app;
$featdef CUSTOM;
interface Reader { fn void go(); }
interface Writer { fn void go(); }
struct Input (Reader) { int id; }
struct Output (Writer) { int id; }
fn void Input.go(&self) @dynamic {}
fn void Output.go(&self) @dynamic {}
alias Stream = $feat(CUSTOM) ? Reader : Writer;
alias Device = $feat(CUSTOM) ? Input : Output;
fn void run(Stream stream, Device* device)
{
	stream.go();
	device.go();
}
`;

fn void a_method_of_a_choice_has_every_declaration_and_implementation() @test
{
	@in_project(INTERFACES; LspProject* proj, Uri doc)
	{
		test::eq(hover::hover(proj, doc, { 12, 9 })!!, "```c3\nfn void go(); // Writer\nfn void go(); // Reader\n```");
		LspLocation[] implementing = implementation::find_implementations(proj, doc, { 12, 9 })!!;
		test::eq(implementing.len, 2);
		test::eq(implementing[0].range.start.line, 7);
		test::eq(implementing[1].range.start.line, 6);
		LspLocation[] declared = implementation::find_declarations(proj, doc, { 13, 9 })!!;
		test::eq(declared.len, 2);
		test::eq(declared[0].range.start.line, 3);
		test::eq(declared[1].range.start.line, 2);
	};
}

fn void a_single_candidate_is_not_ambiguous() @test
{
	@in_project("module vec <Type>;\nmacro float float[<*>].total(self) => 1;\nmacro run(Type[<4>] value) => value.total();\n"; LspProject* proj, Uri doc)
	{
		String text = hover::hover(proj, doc, { 2, 38 })!!;
		assert(text.contains("total") && !text.contains("Ambiguous"), "%s", text);
	};
}
