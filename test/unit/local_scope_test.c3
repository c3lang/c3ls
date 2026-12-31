module lsp::local_scope_test @test;
import lsp, uri, std::collections::list;

<*
 Lines the definition of the name at `|` is on, or empty.
*>
macro String definition_lines(String marked)
{
	MarkedSource source = marked_source_fixture::parse(marked);
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/scope.c3", source.text);
	DString out;
	out.tinit();
	foreach (loc : definition::goto_definition(&proj, uri::from_file_path(tmem, "/virtual/scope.c3"), source.at) ?? (LspLocation[]){})
	{
		out.appendf("%d ", loc.range.start.line);
	}
	return out.str_view();
}

<*
 The local variables completion offers at `|`, as `name:type`.
*>
macro String locals_at(String marked)
{
	MarkedSource source = marked_source_fixture::parse(marked);
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/scope.c3", source.text);
	DString out;
	out.tinit();
	foreach (item : completion::resolve(&proj, uri::from_file_path(tmem, "/virtual/scope.c3"), source.at, { .triggerKind = INVOKED })!!)
	{
		if (item.kind == VARIABLE) out.appendf("%s:%s ", item.label, item.detail);
	}
	return out.str_view();
}

const String HEAD = "module t;\nfn int? maybe() => 1;\n";

fn void binding_is_not_visible_before_its_declaration()
{
	// c3c: 'x' could not be found.
	test::eq(definition_lines(string::tformat("%sfn void f()\n{\n\tint y = |x;\n\tif (try x = maybe()) { y = x; }\n}\n", HEAD)), "");
	test::eq(definition_lines(string::tformat("%sfn void f()\n{\n\tint y = 0;\n\tif (try x = maybe()) { y = |x; }\n}\n", HEAD)), "5 ");
	test::eq(locals_at(string::tformat("%sfn void f()\n{\n\tint y = 0;\n\t|\n\tif (try x = maybe()) { y = x; }\n}\n", HEAD)), "y:int ");
}

fn void variable_is_not_visible_in_its_own_initializer()
{
	// c3c: the initialization of the variable was circular.
	test::eq(definition_lines(string::tformat("%sfn void f()\n{\n\tint count = |count + 1;\n}\n", HEAD)), "");
	test::eq(locals_at(string::tformat("%sfn void f()\n{\n\tint count = |\n}\n", HEAD)), "");
	// c3c: `try` unwraps the optional only; a pointer stays a pointer.
	test::eq(locals_at("module t;\nfn int*? ptr() => null;\nfn void f()\n{\n\tif (try x = ptr()) { | }\n}\n"), "x:int* ");
}

fn void bare_name_never_names_a_method()
{
	// c3c: a method is named with its type, `Foo.count`, so `count` alone cannot be one.
	String methods = "module t;\nstruct Foo { int x; }\nfn int Foo.count(&self) => self.x;\n";
	test::eq(definition_lines(string::tformat("%sfn void main()\n{\n\tint count = |count + 1;\n}\n", methods)), "");
	test::eq(definition_lines(string::tformat("%sfn void main()\n{\n\tint y = |count;\n}\n", methods)), "");
}

fn void try_binding_is_visible_only_in_its_branch_and_catch_in_both()
{
	String src = "%sfn void f()\n{\n\tif (try x = maybe()) { %s } else { %s }\n\tif (catch err = maybe()) { %s } else { %s }\n}\n";
	test::eq(locals_at(string::tformat(src, HEAD, "|", "", "", "")), "x:int ");
	test::eq(locals_at(string::tformat(src, HEAD, "", "|", "", "")), "");
	test::eq(locals_at(string::tformat(src, HEAD, "", "", "|", "")), "err:fault ");
	test::eq(locals_at(string::tformat(src, HEAD, "", "", "", "|")), "err:fault ");
	test::eq(definition_lines(string::tformat(src, HEAD, "", "(void)|x;", "", "")), "");
}

fn void locals_have_their_inferred_types()
{
	// c3c: a foreach index is `sz` and the value the element type.
	test::eq(locals_at(string::tformat("%sfn void f(int[] xs)\n{\n\tforeach (i, v : xs)\n\t{\n\t\t|\n\t}\n}\n", HEAD)), "xs:int[] i:sz v:int ");
	test::eq(locals_at(string::tformat("%smacro int m()\n{\n\tvar total = 3;\n\t|\n}\n", HEAD)), "total:int ");
}

fn void unfinished_code_sees_its_locals()
{
	String[] sources = {
		"fn void f()\n{\n\tint one;\n\t|",
		"fn void f()\n{\n\tint one;\n\to|",
		"fn void f()\n{\n\tint one;\n\tone = |",
		"fn void f()\n{\n\tint one;\n\tg(|",
		"fn void f(int one)\n{\n\tif (one) |",
		"fn void f(int one)\n{\n\tif (one)\n\t{\n\t\t|",
		"fn int f(int one)\n{\n\treturn |",
		"fn int f(int one)\n{\n\tswitch (one)\n\t{\n\t\tcase 1:\n\t\t\tone++;\n\t\t\t|",
		"fn int f(int one) => |",
		"fn int f(int one) => o|",
		"macro f(int one) => 1 + |",
	};
	foreach (source : sources) foreach (after : (String[]){ "", "\n\nfn void g() {}\n" })
	{
		String marked = string::tformat("module t;\n%s%s", source, after);
		assert(locals_at(marked) == "one:int ", "%s: %s", marked, locals_at(marked));
	}
	// Without its `;`, a variable is visible from the next line on.
	test::eq(locals_at("module t;\nfn void f()\n{\nint one = 5\no|\n}\n"), "one:int ");
	test::eq(locals_at("module t;\nfn void f(int one) {}|"), "");
	test::eq(locals_at("module t;\nfn void f(int one) {}\n|\nfn void g() {}\n"), "");
}

fn void a_case_goes_on_to_the_next_one()
{
	String source = "module t;\nfn void f()\n{\n\tswitch (1)\n\t{\n\t\tcase 1:\n\t\t\tint one;\n%s\t\tcase 2:\n\t\t\tint two;\n%s\t}\n}\n";
	test::eq(locals_at(string::tformat(source, "\t\t\t|\n", "")), "one:int ");
	test::eq(locals_at(string::tformat(source, "", "\t\t\t|\n")), "two:int ");
}

fn void an_empty_case_body_offers_locals()
{
	String source = "module t;\nfn void f(int one)\n{\n\tswitch (one)\n\t{\n\t\t%s\n\t}\n}\n";
	foreach (label : (String[]){ "case 1: |", "case 1:\n\t\t\t|", "default:\n\t\t\t|", "case 1:\n\t\t\t|\n\t\tcase 2:" })
	{
		test::eq(locals_at(string::tformat(source, label)), "one:int ");
	}
	// Typing the `:` itself asks for nothing.
	test::eq(locals_at(string::tformat(source, "case 1:|")), "");
	test::eq(locals_at(string::tformat(source, "default:|")), "");
}

fn void a_missing_body_leaves_the_brace_to_its_block()
{
	test::eq(locals_at("module t;\nfn void f(int one)\n{\n\t{\n\t\tint two;\n\t\tif (one)\n\t}\n\t|\n}\n"), "one:int ");
}

fn void a_short_lambda_sees_its_parameters()
{
	foreach (body : (String[]){ "|", " |", " o|", " 1 + |", " 1 +|" })
	{
		test::eq(locals_at(string::tformat("module t;\nalias Callback = fn int(int);\nfn void f()\n{\n\tCallback call = fn int(int one) =>%s;\n}\n", body)), "one:int ");
	}
	test::eq(locals_at("module t;\nalias Callback = fn int(int);\nfn void f()\n{\n\tCallback call = fn int(int one) { return one; }|;\n}\n"), "");
}
