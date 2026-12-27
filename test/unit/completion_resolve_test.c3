module lsp::completion_resolve_test @test;
import lsp, uri;

<*
 Resolved documentation of the item labelled `label` offered at the `|` of `marked`.
*>
macro String docs_at(String marked, String label)
{
	MarkedSource source = marked_source_fixture::parse(marked);
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/resolve.c3", source.text);
	foreach (item : completion::resolve(&proj, uri::from_file_path(tmem, "/virtual/resolve.c3"), source.at, { .triggerKind = INVOKED })!!)
	{
		if (item.label != label) continue;
		completion::resolve_item(&proj, &item);
		return item.documentation.value.tcopy();
	}
	return "not offered";
}

const String METHODS = `
struct Owner
{
	int unused;
}
<* WRONG *>
fn void Owner.thing(&self) {}
<* WRONG *>
macro void Owner.@thing(&self) {}
<* WRONG *>
fn void Owner.other(&self) {}
`;

fn void symbol_named_like_a_method_resolves_its_own_docs()
{
	String[2][*] symbols = {
		{ "thing", "<* RIGHT *>\nfn void thing() {}" },
		{ "thing", "<* RIGHT *>\nmacro void thing(x) {}" },
		{ "@thing", "<* RIGHT *>\nmacro void @thing(#x) {}" },
		{ "thing", "<* RIGHT *>\nint thing;" },
		{ "thing", "<* RIGHT *>\nalias thing = target;\nfn void target() {}" },
	};
	foreach (symbol : symbols)
	{
		foreach (typed : (String[]){ "foo::thi", "thi" })
		{
			foreach (source : (String[]){ string::tformat("%s%s\n", METHODS, symbol[1]), string::tformat("%s\n%s", symbol[1], METHODS) })
			{
				String docs = docs_at(string::tformat("module asd;\nimport foo;\nfn void main()\n{\n\t%s|\n}\nmodule foo;\n%s", typed, source), symbol[0]);
				assert(docs.contains("RIGHT") && !docs.contains("WRONG"), "%s for %s: %s", typed, symbol[1], docs);
			}
		}
	}
}

fn void every_kind_of_symbol_resolves_its_docs()
{
	String[2][*] symbols = {
		{ "Thing", "<* RIGHT *>\nstruct Thing { int x; }" },
		{ "Thing", "<* RIGHT *>\nunion Thing { int x; }" },
		{ "Thing", "<* RIGHT *>\nenum Thing { ONE }" },
		{ "Thing", "<* RIGHT *>\ntypedef Thing = int;" },
		{ "Thing", "<* RIGHT *>\nalias Thing = int;" },
		{ "Thing", "<* RIGHT *>\ninterface Thing { fn void run(); }" },
		{ "THING", "<* RIGHT *>\nconst int THING = 1;" },
		{ "THING", "faultdef\n\t<* RIGHT *>\n\tTHING;" },
	};
	foreach (symbol : symbols)
	{
		foreach (path : (String[]){ "foo::", "" })
		{
			String docs = docs_at(string::tformat("module asd;\nimport foo;\nfn void main()\n{\n\t%s%s|\n}\nmodule foo;\n%s\n", path, symbol[0][:3], symbol[1]), symbol[0]);
			assert(docs.contains("RIGHT"), "%s for %s: %s", path, symbol[1], docs);
		}
	}
}

fn void item_shows_no_docs_of_a_same_named_symbol()
{
	String wrong = "<* WRONG *>\nfn void x() {}\n<* WRONG *>\nfn void run() {}\n<* WRONG *>\nfn void weight() {}\n";
	String[2][*] cases = {
		{ "x", "fn void f(float[<2>] v)\n{\n\tv.|\n}\n" },
		{ "run", "interface Job\n{\n\t<* RIGHT *>\n\tfn void run();\n}\nfn void f(Job j)\n{\n\tj.|\n}\n" },
		{ "weight", "enum Kind : (int weight) { ONE { 1 } }\nfn void f(Kind k)\n{\n\tk.|\n}\n" },
	};
	foreach (entry : cases)
	{
		String docs = docs_at(string::tformat("module t;\n%s%s", wrong, entry[1]), entry[0]);
		assert(!docs.contains("WRONG") && docs != "not offered", "%s: %s", entry[0], docs);
	}
}

fn void same_named_declarations_resolve_to_the_listed_one()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/resolve.c3", "module asd;\nimport foo;\nfn void main()\n{\n\tfoo::thi\n}\nmodule foo;\nfn void thing(int first) @feat(WIN32) {}\nmacro void thing(second) @feat(!WIN32) {}\n");
	int count;
	foreach (item : completion::resolve(&proj, uri::from_file_path(tmem, "/virtual/resolve.c3"), { 4, 9 }, { .triggerKind = INVOKED })!!)
	{
		if (item.label != "thing") continue;
		completion::resolve_item(&proj, &item);
		assert(item.documentation.value.contains(item.detail), "%s: %s", item.detail, item.documentation.value);
		count++;
	}
	assert(count > 0);
}

fn void builtin_string_type_resolves_its_declaration()
{
	String docs = docs_at("module std::core::string;\n<* RIGHT *>\ntypedef String = inline char[];\nmodule other;\n<* WRONG *>\nstruct Strings { int x; }\nmodule t;\nfn void f(Str|)\n{\n}\n", "String");
	assert(docs.contains("RIGHT"), "%s", docs);
}

fn void attribute_shows_its_docs()
{
	foreach (attribute : (String[]){ "attrdef @Thing = @inline;", "attrdef @Thing = @inline, @nodiscard;", "attrdef @Thing(x) = @align(x);", "attrdef @Thing;" })
	{
		String declared = string::tformat("module foo;\n<* RIGHT *>\n%s\n", attribute);
		foreach (typed : (String[]){ "@Thi", "@" })
		{
			String docs = docs_at(string::tformat("module asd;\nimport foo;\nfn void main() %s|\n{\n}\n%s", typed, declared), "@Thing");
			assert(docs.contains("RIGHT"), "%s for %s: %s", typed, attribute, docs);
		}

		LspProject proj;
		proj.init(mem);
		defer proj.free();
		proj.workspace.process_file("/virtual/attribute.c3", declared);
		String hovered = hover::hover(&proj, uri::from_file_path(tmem, "/virtual/attribute.c3"), { 2, 10 })!!;
		assert(hovered.contains("RIGHT") && hovered.contains("@Thing"), "%s: %s", attribute, hovered);
	}
}

fn void macro_with_a_body_resolves_its_docs()
{
	foreach (declared : (String[]){ "macro void @thing(; @body())", "macro void @thing(int a; @body(int b))", "macro @thing(a, b = 1; @body(c, d))" })
	{
		foreach (typed : (String[]){ "foo::@thi", "@thi" })
		{
			String docs = docs_at(string::tformat("module asd;\nimport foo;\nfn void main()\n{\n\t%s|\n}\nmodule foo;\n<* RIGHT *>\n%s { @body(); }\n", typed, declared), "@thing");
			assert(docs.contains("RIGHT"), "%s for %s: %s", typed, declared, docs);
		}
	}
}

fn void symbol_written_against_its_type_resolves_its_docs()
{
	foreach (type : (String[]){ "int *", "int* ", "int[] ", "int[2]", "List{int}", "List{int} *" })
	{
		String field = docs_at(string::tformat("module t;\nimport std::collections::list;\nstruct Owner\n{\n\t<* RIGHT *>\n\t%sthing;\n}\nfn void main()\n{\n\tOwner o;\n\to.|\n}\n", type), "thing");
		assert(field.contains("RIGHT"), "field %s: %s", type, field);
		String global = docs_at(string::tformat("module t;\nimport std::collections::list;\n<* RIGHT *>\n%sthing;\nfn void main()\n{\n\tthi|\n}\n", type), "thing");
		assert(global.contains("RIGHT"), "global %s: %s", type, global);
	}
}

fn void module_alias_resolves_its_docs()
{
	String docs = docs_at("module foo::bar;\nfn void f() {}\nmodule t;\nimport foo::bar;\n<* RIGHT *>\nalias shortcut = module foo::bar;\nfn void main()\n{\n\tshor|\n}\n", "shortcut");
	assert(docs.contains("RIGHT") && docs.contains("foo::bar"), "%s", docs);
}
