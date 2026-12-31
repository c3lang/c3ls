module lsp::name_resolution_test @test;
import lsp, uri;

<* Declarations of every kind in `t` and in the other module `t::other`, which `t` imports. *>
const String HEAD = "module t::other;\nfn void helper() {}\nmacro @twice(x) => x * 2;\nint other_global = 1;\nconst int OTHER_LIMIT = 3;\nfaultdef OTHER_FAULT;\nstruct Shape { int w; }\nfn void exported() @builtin {}\nmodule t;\nimport t::other;\nstruct Point { int x; }\nfn int Point.count(&self) => self.x;\nenum Color\n{\n\tRED,\n\tGREEN\n}\nfn void local_fn() {}\nmacro local_mac(x) => x;\nint local_global = 2;\nconst int LOCAL_LIMIT = 4;\nfaultdef LOCAL_FAULT;\nfn void take(Color c) {}\nfn Color give() { return RED; }\n";

struct ResolveCase
{
	String body;
	String lines;
}

macro void check(ResolveCase[] cases)
{
	DString wrong;
	wrong.tinit();
	foreach (c : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%sfn void run(int prm)\n{\n\t%s\n}\n", HEAD, c.body));
		if (got != c.lines) wrong.appendf("\n`%s` goes to line `%s`, not `%s`", c.body, got, c.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void names_resolve_where_c3c_resolves_them()
{
	ResolveCase[*] cases = {
		{ "int a = |prm;", "24 " },
		{ "int a = 1; int b = |a;", "26 " },
		{ "|local_fn();", "17 " },
		{ "int v = |local_mac(1);", "18 " },
		{ "int g = |local_global;", "19 " },
		{ "int l = |LOCAL_LIMIT;", "20 " },
		{ "fault f = |LOCAL_FAULT;", "21 " },
		{ "|Shape s;", "6 " },
		{ "|exported();", "7 " },
		{ "other::|helper();", "1 " },
		{ "int q = other::|OTHER_LIMIT;", "4 " },
		{ "Color c = |RED;", "14 " },
		{ "Color c; c = |GREEN;", "15 " },
		{ "Color c; bool b = c == |GREEN;", "15 " },
		{ "Color? oc = RED; Color c = oc ?? |GREEN;", "15 " },
		{ "Color c; switch (c) { case |GREEN: break; default: break; }", "15 " },
		{ "take(|RED);", "14 " },
		{ "Color[2] cs = { |RED, GREEN };", "14 " },
		{ "Color c = (fn Color() { return |GREEN; })();", "15 " },
	};
	check(&cases);
	// A bare enum value takes the enum a `return` expects.
	test::eq(local_scope_test::definition_lines(HEAD.treplace("return RED;", "return |RED;")), "14 ");
}

fn void names_c3c_rejects_resolve_nowhere()
{
	// c3c: a bare name is never a method or a field, an enum value needs an enum where it is used,
	// other modules' functions, macros, globals and faults need their module, a variable is not its own value.
	ResolveCase[*] cases = {
		{ "int y = |count;", "" },
		{ "int y = |x;", "" },
		{ "int r = (int)|GREEN;", "" },
		{ "Color c; bool b = |GREEN == c;", "" },
		{ "|helper();", "" },
		{ "int g = |other_global;", "" },
		{ "int l = |OTHER_LIMIT;", "" },
		{ "fault f = |OTHER_FAULT;", "" },
		{ "int v = |@twice(1);", "" },
		{ "int count = |count + 1;", "" },
		{ "int z = t::|count;", "" },
	};
	check(&cases);
}

fn void explicit_import_comes_before_the_implicit_stdlib()
{
	// c3c: `TypeKind` is the imported `lib::TypeKind`, not the implicitly imported `std::core::types::TypeKind`.
	String src = "module std::core::types;\nenum TypeKind { VOID, BOOL }\nmodule lib;\nenum TypeKind\n{\n\tTYPE_VOID,\n\tTYPE_BOOL\n}\nmodule app;\nimport lib;\nenum Primitive : int (TypeKind kind)\n{\n\tNOTHING { %s },\n\tTRUTH { TYPE_BOOL }\n}\nfn void run()\n{\n\tTypeKind k = %s;\n}\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|TYPE_VOID", "TYPE_BOOL")), "5 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "TYPE_VOID", "|TYPE_BOOL")), "6 ");
}

fn void explicitly_imported_builtin_comes_before_the_implicit_stdlib()
{
	// c3c: `pick` and `@choose` are those of the imported module, not of the implicitly imported `std::core::builtin`.
	String src = "module std::core::builtin;\nfn int pick() @builtin => 1;\nmacro int @choose() @builtin => 1;\nmodule %s;\nfn int pick() @builtin => 2;\nmacro int @choose() @builtin => 2;\nmodule app;\nimport %s;\nfn int main() => %s() + %s();\n";
	foreach (imported : (String[]){ "lib", "first", "alpha", "zeta" })
	{
		test::eq(local_scope_test::definition_lines(string::tformat(src, imported, imported, "|pick", "@choose")), "4 ");
		test::eq(local_scope_test::definition_lines(string::tformat(src, imported, imported, "pick", "|@choose")), "5 ");
	}
}

fn void implicit_stdlib_type_comes_before_an_imported_generic_one()
{
	// c3c: with `import lib::gen`, `TypeKind` is still `std::core::types::TypeKind`, not the generic `lib::gen::TypeKind`.
	String src = "module std::core::types;\nenum TypeKind\n{\n\tVOID,\n\tBOOL\n}\nmodule lib::gen <Type>;\nstruct TypeKind { Type v; }\nmodule app;\nimport lib::gen;\nfn void run()\n{\n\t%s k = %s;\n}\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|TypeKind", "VOID")), "1 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "TypeKind", "|VOID")), "3 ");
}

fn void imported_submodule_type_comes_before_the_implicit_stdlib()
{
	// c3c: with `import lib`, `TypeKind` is `lib::core::TypeKind`, not `std::core::types::TypeKind`.
	String src = "module std::core::types;\nenum TypeKind { VOID, BOOL }\nmodule lib::core;\nenum TypeKind\n{\n\tTYPE_I8,\n\tTYPE_BOOL\n}\nstruct Type { TypeKind kind; }\nmodule app;\nimport lib;\nfn bool is_small(Type* t) => t.kind == %s;\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|TYPE_I8")), "5 ");
}

fn void unwrapping_try_names_the_variable_and_compile_time_branches_the_first()
{
	// c3c: `try x` unwraps the variable `x`; only `try x = value` declares one.
	String src = "module t;\nfn int? maybe() => 1;\nfn void main()\n{\n\tint? x = maybe();\n\tif (try %s) { int y = %s; (void)y; }\n\t$if $defined(int):\n\t\tint val = 1;\n\t$else\n\t\tint val = 2;\n\t$endif\n\tint z = %s;\n}\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|x", "x", "val")), "4 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "x", "|x", "val")), "4 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "x", "x", "|val")), "7 ");
}

fn void enum_values_resolve_in_initializers()
{
	// c3c infers the enum from the field, element or struct position the value initializes.
	String head = "module t;\nenum Kind\n{\n\tVAR_DECL,\n\tFN_DECL\n}\nstruct Item { Kind kind; int x; }\nstruct Outer { Item inner; }\nfn void main(String[] args)\n{\n\tbool b = args.len > 1;\n\t";
	ResolveCase[*] cases = {
		{ "Item a = { .kind = |FN_DECL, .x = 1 };", "4 " },
		{ "Item c = { .kind = b ? |FN_DECL : VAR_DECL };", "4 " },
		{ "Item d = { |FN_DECL, 2 };", "4 " },
		{ "Outer o = { .inner = { .kind = |VAR_DECL } };", "3 " },
		{ "Kind[] ks = (Kind[]){ |FN_DECL, VAR_DECL };", "4 " },
	};
	DString wrong;
	wrong.tinit();
	foreach (c : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%s%s\n}\n", head, c.body));
		if (got != c.lines) wrong.appendf("\n`%s` goes to line `%s`, not `%s`", c.body, got, c.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void plain_type_comes_before_a_generic_modules_type()
{
	// c3c: a bare `Node` is the non-generic `lib::plain::Node`, not `lib::gen::Node`.
	String src = "module lib::gen <Type>;\nstruct Node { Type v; }\nmodule lib::plain;\nenum Kind { VAR_DECL, FN_DECL }\nstruct Node { Kind kind; }\nmodule app;\nimport lib;\nfn bool is_fn(%s* n) => n.kind == %s;\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|Node", "FN_DECL")), "4 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "Node", "|FN_DECL")), "3 ");
	String named = "module lib::gen <Type>;\nstruct Node { Type v; }\nmodule lib::plain;\nenum Kind { VAR_DECL, FN_DECL }\nstruct Node { Kind kind; }\nmodule app;\nimport lib::gen, lib::plain;\nfn bool is_fn(%s* n) => n.kind == FN_DECL;\n";
	test::eq(local_scope_test::definition_lines(string::tformat(named, "|Node")), "4 ");
}

fn void trailing_body_parameters_have_the_type_the_macro_passes()
{
	// c3c types `v` as what the macro passes to `@body`, with the receiver's generic arguments bound.
	String head = "module t::box <Type>;\nstruct Box { Type value; }\nmacro Box.@with(&self; @body(value)) { @body(self.value); }\nmacro Box.@with_typed(&self; @body(Type value)) { @body(self.value); }\nmacro Box.@entry(&self; @body(Type* entry)) { @body(&self.value); }\nmacro Box.@nested(&self; @body(value)) { self.@entry(; Type* e) { @body(*e); }; }\nmodule t;\nimport t::box;\nstruct Point { int x; }\nfn void main()\n{\n\tBox{Point} b;\n\t";
	ResolveCase[*] cases = {
		{ "b.@with(; v) { int a = v.|x; };", "8 " },
		{ "b.@with_typed(; w) { int c = w.|x; };", "8 " },
		{ "b.@entry(; p) { int d = p.|x; };", "8 " },
		{ "b.@nested(; n) { int e = n.|x; };", "8 " },
	};
	DString wrong;
	wrong.tinit();
	foreach (c : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%s%s\n}\n", head, c.body));
		if (got != c.lines) wrong.appendf("\n`%s` goes to line `%s`, not `%s`", c.body, got, c.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void enum_values_resolve_through_type_properties_and_macro_results()
{
	// c3c: `Prim::values` is a `Prim[]`, `from_ordinal` a `Prim`, `lookup_field` a `Prim?`; a macro
	// without a return type returns the type of its returns, with its compile-time type arguments bound.
	String head = "module t;\nenum Kind { AA, BB }\nenum Prim : int (Kind kind) { X { AA }, Y { BB } }\nstruct Node { Kind kind; }\nmacro Node.as(&self, $Type) => ($Type*)self;\nmacro pick(Node* a, Node* b, bool first) { if (first) return a; return b; }\nfn void main()\n{\n\tNode nd;\n\t";
	ResolveCase[*] cases = {
		{ "foreach (pt : Prim::values) { bool c = pt.kind == |BB; (void)c; }", "1 " },
		{ "bool e = Prim::from_ordinal(0).kind == |BB;", "1 " },
		{ "if (try found = Prim::lookup_field(kind, Kind.AA)) { bool f = found.kind == |BB; (void)f; }", "1 " },
		{ "bool d = nd.as(Node).kind == |BB;", "1 " },
		{ "bool g = pick(&nd, &nd, true).kind == |BB;", "1 " },
	};
	DString wrong;
	wrong.tinit();
	foreach (c : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%s%s\n}\n", head, c.body));
		if (got != c.lines) wrong.appendf("\n`%s` goes to line `%s`, not `%s`", c.body, got, c.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void enum_values_resolve_in_compile_time_cases()
{
	// c3c infers the enum of a `$case` value from the `$switch` value.
	String src = "module t;\nenum Env { NORMAL, SMALL }\nconst Env ENV = NORMAL;\nmacro sz size() @const\n{\n\t$switch ENV:\n\t\t$case |SMALL: return 1;\n\t$endswitch\n}\n";
	test::eq(local_scope_test::definition_lines(src), "1 ");
}

fn void lookup_field_names_an_associated_value()
{
	// c3c reads the first argument of `lookup_field` as an associated value of the enum, even beside a local of that name.
	String src = "module t;\nenum Kind { AA, BB }\nalias Alias = Prim;\nenum Prim : int (Kind kind, String name) { X { AA, \"x\" }, Y { BB, \"y\" } }\nfn void main()\n{\n\tString name = \"kind\";\n\tPrim? p = %s::lookup_field(%s, \"y\");\n\tsz q = %s;\n}\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "Prim", "|name", "0")), "3 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "Alias", "|kind", "0")), "3 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "Prim", "|nope", "0")), "");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "Prim", "name", "|name.len")), "6 ");
}

fn void own_declaration_comes_before_a_generic_parameter_of_another_module()
{
	String src = "module lib <Type, LIMIT, OOPS>;\nstruct Buf { Type[LIMIT] v; char[OOPS] w; }\nmodule app;\nimport lib;\nconst int LIMIT = 3;\nfaultdef OOPS;\nfn void main()\n{\n\tint a = %s;\n\tfault b = %s;\n}\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|LIMIT", "OOPS")), "4 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "LIMIT", "|OOPS")), "5 ");
	// c3c: 'Type' could not be found.
	test::eq(local_scope_test::definition_lines("module lib <Type>;\nstruct Buf { Type v; }\nmodule app;\nimport lib;\nfn void main()\n{\n\t|Type a;\n}\n"), "");
}

fn void call_argument_in_an_associated_value_has_its_parameters_type()
{
	// c3c: `BAR` is the constant, as `mk` takes an int.
	String src = "module t;\nenum Kind { BAR, ZED }\nconst int BAR = 4;\nmacro Kind mk(int $value) => ZED;\nenum Entry : (Kind kind) { FIRST { mk(%s) }, SECOND { %s } }\nfn void main() { Entry e = FIRST; }\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|BAR", "BAR")), "2 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "BAR", "|BAR")), "1 ");
}

struct SourceCase
{
	String source;
	String lines;
}

macro void check_sources(SourceCase[] cases)
{
	DString wrong;
	wrong.tinit();
	foreach (entry : cases)
	{
		String got = local_scope_test::definition_lines(entry.source);
		if (got != entry.lines) wrong.appendf("\n`%s` goes to `%s`, not `%s`", entry.source, got, entry.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void bare_names_of_other_modules_resolve_as_in_c3c()
{
	SourceCase[*] cases = {
		// The current module comes first, whatever the declaration.
		{ "module lib;\nfn int pick() @builtin => 1;\nmodule app;\nimport lib;\nint pick = 3;\nfn void main() { int a = |pick; }\n", "4 " },
		{ "module std::core::builtin;\nmacro int pick() @builtin => 1;\nmodule app;\nint pick = 3;\nfn int main() => |pick;\n", "3 " },
		// Anything comes before `std::core`.
		{ "module std::core::builtin;\nfn int pick() @builtin => 1;\nmodule lib::sub;\nfn int pick() @builtin => 2;\nmodule app;\nimport lib;\nfn int main() => |pick();\n", "3 " },
		{ "module std::core::extra;\nstruct Foo { int x; }\nmodule lib;\nstruct Foo { int y; }\nmodule app;\nimport lib;\nfn int main() { |Foo f = { .y = 1 }; return f.y; }\n", "3 " },
		// A `@public` import comes before the others, with its private declarations.
		{ "module a;\nstruct Foo { int x; }\nmodule b;\nstruct Foo { int y; }\nmodule app;\nimport a, b @public;\nfn void main() { |Foo f; f.y = 1; }\n", "3 " },
		{ "module a;\nstruct Foo @private { int x; }\nmodule app;\nimport a @public;\nfn void main() { |Foo f; }\n", "1 " },
		{ "module a;\nstruct Foo { int x; }\nmodule b::c;\nstruct Foo { int y; }\nmodule app;\nimport a, b @norecurse;\nfn void main() { |Foo f; }\n", "1 " },
		// `@weak` aliases of one type are that type.
		{ "module a;\nstruct Foo { int x; }\nmodule b;\nimport a;\nalias Foo @weak = a::Foo;\nmodule app;\nimport a, b;\nfn void main() { |Foo f; }\n", "1 " },
		// Every kind of declaration can be `@builtin`.
		{ "module a;\nfaultdef OOPS @builtin;\nmodule app;\nimport a;\nfn void main() { fault f = |OOPS; }\n", "1 " },
		{ "module a;\nfaultdef OOPS @builtin, NOPE;\nmodule app;\nimport a;\nfn void main() { fault f = |NOPE; }\n", "" },
		{ "module a;\nconst int LIMIT @builtin = 3;\nmodule app;\nimport a;\nfn void main() { int f = |LIMIT; }\n", "1 " },
		{ "module a;\nfn void go() {}\nalias went @builtin = go;\nmodule app;\nimport a;\nfn void main() { |went(); }\n", "2 " },
	};
	check_sources(&cases);
}

fn void ambiguous_name_goes_to_every_declaration()
{
	// c3c: "is defined in both 'a' and 'b'".
	SourceCase[*] cases = {
		{ "module a;\nstruct Foo { int x; }\nmodule b;\nstruct Foo { int y; }\nmodule app;\nimport a, b;\nfn void main() { |Foo f; }\n", "1 3 " },
		{ "module a;\nstruct Foo { int x; }\nmodule b::c;\nstruct Foo { int y; }\nmodule app;\nimport a, b;\nfn void main() { |Foo f; }\n", "1 3 " },
		{ "module a;\nfn int go() @builtin => 1;\nmodule b;\nfn int go() @builtin => 1;\nmodule app;\nimport a, b;\nfn void main() { |go(); }\n", "1 3 " },
		{ "module x::a;\nstruct Foo { int x; }\nmodule y::a;\nstruct Foo { int y; }\nmodule app;\nimport x, y;\nfn void main() { a::|Foo f; }\n", "1 3 " },
		{ "module x::a;\nstruct Foo { int x; }\nmodule y::a;\nstruct Foo { int y; }\nmodule app;\nimport x::a, y::a;\nfn void main() { a::|Foo f; }\n", "1 3 " },
	};
	check_sources(&cases);
}

fn void attribute_with_a_module_path_resolves()
{
	DString wrong;
	wrong.tinit();
	foreach (declaration : (String[]){
		"fn void go() %s {}",
		"fn void go(int x %s) {}",
		"fn void go() @inline %s @private {}",
		"fn void go() { int x %s = 1; }",
		"macro go() %s {}",
		"struct Item %s { int x; }",
		"struct Item { int x %s; }",
		"enum Kind %s { AA }",
		"enum Kind { AA %s }",
		"int global %s;",
		"const int LIMIT %s = 1;",
		"alias Number %s = int;",
		"typedef Number %s = int;",
		"attrdef @Both = %s, @inline;",
	})
	{
		foreach (idx, attribute : (String[]){ "lib::|@Mark", "|lib::@Mark" })
		{
			String source = string::tformat("module lib;\nattrdef @Mark;\nmodule app;\nimport lib;\n%s\nfn void main() {}\n", declaration.treplace("%s", attribute));
			String got = local_scope_test::definition_lines(source);
			if (got != (idx == 0 ? "1 " : "0 ")) wrong.appendf("\n`%s` goes to `%s`", source, got);
		}
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void attribute_with_a_module_path_parses_without_errors()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/attribute.c3", "module lib::deep;\nattrdef @Mark;\nmodule app;\nimport lib;\nfn void go(int x lib::deep::@Mark) @inline deep::@Mark @private {}\nfn void main() { go(1); }\n");
	LspDiagnostic[] diags = proj.workspace.get_diagnostics("/virtual/attribute.c3");
	assert(!diags.len, "%s", diags[0].message);
}

fn void hover_on_an_ambiguous_name_shows_its_modules()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/ambiguous.c3", "module a;\nstruct Foo { int x; }\nmodule b;\nstruct Foo { int y; }\nmodule app;\nimport a, b;\nfn void main() { Foo f; }\n");
	String text = hover::hover(&proj, uri::from_file_path(tmem, "/virtual/ambiguous.c3"), { 6, 18 })!!;
	assert(text.contains("Ambiguous, declared in `a`, `b`"), "%s", text);
}

fn void bare_enum_values_resolve_wherever_c3c_infers_them()
{
	String head = "module t;\nenum Color\n{\n\tRED,\n\tGREEN\n}\nconstdef Flag : int\n{\n\tFOO = 1,\n\tBAR = 2\n}\nstruct Box { int x; }\nfn int Box.get(&self, Color c) @operator([]) => 1;\nfn void Box.set(&self, Color c, int v) @operator([]=) {}\nalias Bits = Flag;\nstruct Table <Key> { Key key; }\nfn int Table.get(&self, Key key) @operator([]) => 1;\nfn Color? get() => RED;\nfn void take(int a, Color... v, Flag last = FOO) {}\nfn void Box.take(&self, Color... v) {}\nstruct Pair { int left, right; Color c; }\nstruct Unnamed { Color c; struct { int one; Color two; } }\nunion Either { Color c; Flag f; }\nfn void main()\n{\n\tColor c; Flag f; Color[3] list; Box b; Table{Color} table; bool ok; int num;\n\t";
	ResolveCase[*] cases = {
		{ "f = |FOO ^ BAR;", "8 " },
		{ "f = FOO ^ |BAR;", "9 " },
		{ "Flag g = (FOO ^ |BAR) & FOO;", "9 " },
		{ "Bits g = FOO ^ |BAR;", "9 " },
		{ "f = f & |BAR;", "9 " },
		{ "f = |FOO << 1;", "8 " },
		{ "f = ~|BAR;", "9 " },
		{ "f = -|BAR;", "9 " },
		{ "f += |BAR;", "9 " },
		{ "f &= ~|BAR;", "9 " },
		{ "num = (int)(f ^ |BAR);", "9 " },
		{ "ok = (f & |BAR) == FOO;", "9 " },
		{ "ok = (f & BAR) == |FOO;", "8 " },
		{ "ok = f == (FOO ^ |BAR);", "9 " },
		{ "switch (f) { case FOO ^ |BAR: break; default: break; }", "9 " },
		{ "c = c ?: |GREEN;", "4 " },
		{ "c = get() ?? |GREEN;", "4 " },
		{ "list[..] = |GREEN;", "4 " },
		{ "list[0..1] = |GREEN;", "4 " },
		{ "Color* p = &&|GREEN;", "4 " },
		{ "take(1, RED, |GREEN);", "4 " },
		{ "take(1, RED, last: |BAR);", "9 " },
		{ "b.take(RED, |GREEN);", "4 " },
		{ "num = b[|GREEN];", "4 " },
		{ "b[|GREEN] = 1;", "4 " },
		{ "num = table[|GREEN];", "4 " },
		{ "foreach (Color x : { RED, |GREEN }) {}", "4 " },
		{ "switch (c) { case RED: nextcase |GREEN; case GREEN: break; }", "4 " },
		{ "switch OUT: (c) { case RED: switch (f) { case FOO: nextcase OUT: |GREEN; default: break; } case GREEN: break; }", "4 " },
		{ "Pair p = { 1, 2, |GREEN };", "4 " },
		{ "Unnamed u = { RED, 1, |GREEN };", "4 " },
		{ "Either e = { |GREEN };", "4 " },
		// c3c: "The enum type cannot be inferred".
		{ "c = c + |GREEN;", "" },
	};
	DString wrong;
	wrong.tinit();
	foreach (entry : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%s%s\n}\n", head, entry.body));
		if (got != entry.lines) wrong.appendf("\n`%s` goes to line `%s`, not `%s`", entry.body, got, entry.lines);
	}
	assert(!wrong.len(), "%s", wrong);
}

fn void constdef_values_infer_the_type_they_are_built_on()
{
	String head = "module t;\nenum Color { RED }\nstruct Cursor { Color color; int num; }\n";
	ResolveCase[*] cases = {
		{ "constdef Spot : Cursor { ONE = { |RED, 1 } }", "1 " },
		{ "constdef Spot : Cursor { ONE = { .|color = RED, .num = 1 } }", "2 " },
		{ "constdef Spot : Cursor { ONE = { .color = |RED, .num = 1 } }", "1 " },
		{ "constdef Pair : Color[1] { ONE = { |RED } }", "1 " },
		// Invalid C3: a bare name is a value of the constdef, not of its backing type.
		{ "constdef Pick : Color { ONE = |RED }", "" },
		{ "constdef Pick : Color { RED = Color.RED, SAME = |RED }", "3 " },
	};
	foreach (entry : cases)
	{
		String got = local_scope_test::definition_lines(string::tformat("%s%s\n", head, entry.body));
		assert(got == entry.lines, "`%s` goes to line `%s`, not `%s`", entry.body, got, entry.lines);
	}
}

fn void variadic_parameter_is_a_slice()
{
	String src = "module t;\nstruct Box { int width; }\nfn void take(Box... boxes)\n{\n\tint a = boxes[0].%s;\n\tforeach (box : boxes) { int b = box.%s; }\n}\nfn void main() { Box b; take(b); }\n";
	test::eq(local_scope_test::definition_lines(string::tformat(src, "|width", "width")), "1 ");
	test::eq(local_scope_test::definition_lines(string::tformat(src, "width", "|width")), "1 ");
}

fn void unwrapped_values_are_not_optional()
{
	String src = "module t;\nfaultdef OOPS;\nfn int? get() => 1;\nmacro m()\n{\n\tvar a = %s;\n\t|\n}\nfn void main() { m(); }\n";
	test::eq(local_scope_test::locals_at(string::tformat(src, "get() ?? 2")), "a:int ");
	test::eq(local_scope_test::locals_at(string::tformat(src.treplace("m();", "m()!!;"), "get()!")), "a:int ");
	test::eq(local_scope_test::locals_at(string::tformat(src, "get()!!")), "a:int ");
	test::eq(local_scope_test::locals_at(string::tformat(src, "get() ?? OOPS~")), "a:int? ");
	test::eq(local_scope_test::locals_at(string::tformat(src, "get() ?? get()")), "a:int? ");
}
