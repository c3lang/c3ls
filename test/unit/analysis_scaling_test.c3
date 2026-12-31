module lsp::analysis_scaling_test;

import lsp, lsp::analysis::completion, lsp::analysis::folding_ranges, uri, std::io, std::math, std::time;

<*
 Valid C3 with `n` declarations per kind: struct and function type
 references, stdlib types reached through an import and through std::core,
 and generic parameters of a module section.
*>
fn String generate_source(int n)
{
	DString out = dstring::temp();
	out.append("module perf;\nimport std::collections::list;\n");
	out.append("struct Item0 { int x; }\n");
	for (int i = 1; i < n; i++)
	{
		out.appendf("struct Item%d { Item%d inner; String name; }\n", i, i - 1);
	}
	for (int i = 0; i < n; i++)
	{
		out.appendf("fn void f%d(Item%d s, String str, List{int}* l, Allocator a) {}\n", i, i);
	}
	out.append("module perf::gen <Type>;\n");
	for (int i = 0; i < n; i++)
	{
		out.appendf("fn Type g%d(Type t, String s) => t;\n", i);
	}
	return out.str_view();
}

<* Best of `runs` timings of processing `src`; asserts it produces no diagnostics. *>
fn NanoDuration time_processing(LspProject* proj, String src, int runs = 3)
{
	String path = "/virtual/perf.c3";
	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < runs; r++)
	{
		Clock start = clock::now();
		proj.workspace.process_file(path, src);
		NanoDuration elapsed = start.mark();
		if (elapsed < best) best = elapsed;
	}
	LspDiagnostic[] diags = proj.workspace.get_diagnostics(path);
	assert(diags.len == 0, "%d diagnostics, first: %s", diags.len, diags.len ? diags[0].message : "");
	return best;
}

fn void analysis_time_grows_linearly() @test
{
	stdlib_fixture::@with_stdlib_project(; LspProject* proj)
	{
		NanoDuration small = time_processing(proj, generate_source(150));
		NanoDuration large = time_processing(proj, generate_source(600));

		// 4x the input: linear work gives a ratio near 4, quadratic near 16.
		double ratio = (double)large / (double)small;
		assert(ratio < 8.0, "4x input took %.1fx time (%s -> %s)", ratio, small, large);
	};
}

<* Valid C3 declaring `Item` and using it as a type `n` times. *>
fn String generate_item_uses(int n)
{
	DString out = dstring::temp();
	out.append("module refs;\nstruct Item { int x; }\n");
	for (int i = 0; i < n; i++)
	{
		out.appendf("fn Item f%d(Item a) { Item b = a; return b; }\n", i);
	}
	return out.str_view();
}

<* Best of 3 timings of find_references on `Item`; asserts every use is found. *>
fn NanoDuration time_references(int n)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String path = "/virtual/refs.c3";
	proj.workspace.process_file(path, generate_item_uses(n));
	Uri u = uri::from_file_path(tmem, path);

	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < 3; r++)
	{
		Clock start = clock::now();
		LspLocation[] locs = references::find_references(&proj, u, { .line = 1, .character = 8 }, { .includeDeclaration = true })!!;
		NanoDuration elapsed = start.mark();
		assert(locs.len == (sz)3 * n + 1, "%d references for n=%d", locs.len, n);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void references_time_grows_linearly() @test
{
	NanoDuration small = time_references(150);
	NanoDuration large = time_references(600);
	double ratio = (double)large / (double)small;
	assert(ratio < 8.0, "4x uses took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 3 timings of find_references on a global used in `count` functions; asserts every use is found. *>
fn NanoDuration time_global_references(int count)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	DString src = dstring::temp();
	src.append("module refs;\nint total;\n");
	for (int idx = 0; idx < count; idx++) src.appendf("fn void f%d() { total = total + %d; }\n", idx, idx);
	String path = "/virtual/globals.c3";
	proj.workspace.process_file(path, src.str_view());
	Uri file_uri = uri::from_file_path(tmem, path);
	NanoDuration best = (NanoDuration)long::max;
	for (int run = 0; run < 3; run++)
	{
		Clock start = clock::now();
		LspLocation[] locs = references::find_references(&proj, file_uri, { .line = 1, .character = 5 }, { .includeDeclaration = true })!!;
		NanoDuration elapsed = start.mark();
		assert(locs.len == (sz)2 * count + 1, "%d references for count=%d", locs.len, count);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void global_references_time_grows_linearly() @test
{
	NanoDuration small = time_global_references(250);
	NanoDuration large = time_global_references(1000);
	double ratio = (double)large / (double)small;
	assert(ratio < 8.0, "4x uses took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 3 timings of find_references on `Item` with `others` files that never mention it. *>
fn NanoDuration time_references_with_unrelated_files(int others)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String path = "/virtual/refs.c3";
	proj.workspace.process_file(path, generate_item_uses(150));
	for (int i = 0; i < others; i++)
	{
		DString src = dstring::temp();
		src.appendf("module other%d;\n", i);
		for (int j = 0; j < 40; j++) src.appendf("struct Thing%d { int x; }\nfn Thing%d g%d(Thing%d t) { return t; }\n", j, j, j, j);
		proj.workspace.process_file(string::tformat("/virtual/other%d.c3", i), src.str_view());
	}
	Uri u = uri::from_file_path(tmem, path);

	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < 3; r++)
	{
		Clock start = clock::now();
		LspLocation[] locs = references::find_references(&proj, u, { .line = 1, .character = 8 }, { .includeDeclaration = true })!!;
		NanoDuration elapsed = start.mark();
		assert(locs.len == 451, "%d references", locs.len);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void references_time_ignores_unrelated_files() @test
{
	NanoDuration small = time_references_with_unrelated_files(50);
	NanoDuration large = time_references_with_unrelated_files(200);
	double ratio = (double)large / (double)small;
	assert(ratio < 2.5, "4x unrelated files took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 3 timings of a completion listing one function from each of `files` files of module `perf`. *>
fn NanoDuration time_completion_across_files(int files)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	for (int i = 0; i < files; i++)
	{
		DString src = dstring::temp();
		src.append("module perf;\n");
		src.appendf("fn int fn_%d(int a, String b) => a;\n", i);
		proj.workspace.process_file(string::tformat("/virtual/perf%d.c3", i), src.str_view());
	}
	String path = "/virtual/main.c3";
	proj.workspace.process_file(path, "module perf;\nfn void main()\n{\n\tfn_\n}\n");
	Uri u = uri::from_file_path(tmem, path);

	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < 3; r++)
	{
		Clock start = clock::now();
		CompletionItem[] items = completion::resolve(&proj, u, { .line = 3, .character = 4 })!!;
		NanoDuration elapsed = start.mark();
		assert(items.len >= math::min(files, completion::MAX_ITEMS), "%d items", items.len);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void completion_time_grows_linearly_with_files() @test
{
	NanoDuration small = time_completion_across_files(400);
	NanoDuration large = time_completion_across_files(1600);
	double ratio = (double)large / (double)small;
	assert(ratio < 8.0, "4x files took %.1fx time (%s -> %s)", ratio, small, large);
}

<*
 Valid C3 whose `n` methods are macOS code on a type declared per platform:
 every type reference there picks the platform's variant.
*>
fn String generate_platform_code(int n)
{
	DString out = dstring::temp();
	out.append("module plat;\nstruct Src @feat(MACOS) { int view; }\nstruct Src @feat(LINUX) { int xwin; }\n");
	for (int i = 0; i < n; i++)
	{
		out.appendf("fn void Src.f%d(&self) @feat(MACOS) { Src copy = *self; self.view = copy.view; }\n", i);
	}
	return out.str_view();
}

fn void platform_code_analysis_time_grows_linearly() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	NanoDuration small = time_processing(&proj, generate_platform_code(1000));
	NanoDuration large = time_processing(&proj, generate_platform_code(4000));
	double ratio = (double)large / (double)small;
	assert(ratio < 8.0, "4x input took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 3 timings of the folding ranges of a file with `n` functions, each holding a block. *>
fn NanoDuration time_folding(int n)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	DString src = dstring::temp();
	src.append("module folds;\n");
	for (int i = 0; i < n; i++) src.appendf("fn void f%d(int x)\n{\n\tif (x)\n\t{\n\t\tx++;\n\t}\n}\n", i);
	String path = "/virtual/folds.c3";
	proj.workspace.process_file(path, src.str_view());
	Uri u = uri::from_file_path(tmem, path);
	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < 3; r++)
	{
		Clock start = clock::now();
		FoldingRange[] ranges = folding_ranges::get_folding_ranges(&proj, u)!!;
		NanoDuration elapsed = start.mark();
		assert(ranges.len == (sz)4 * n, "%d ranges for n=%d", ranges.len, n);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void folding_time_grows_linearly() @test
{
	NanoDuration small = time_folding(1000);
	NanoDuration large = time_folding(4000);
	double ratio = (double)large / (double)small;
	assert(ratio < 8.0, "4x input took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 5 timings of re-registering a small file next to `others` files declaring other names. *>
fn NanoDuration time_reregistering_with_unrelated_files(int others)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	for (int i = 0; i < others; i++)
	{
		DString src = dstring::temp();
		src.appendf("module other%d;\n", i);
		for (int j = 0; j < 40; j++) src.appendf("struct Thing%d { int x; }\nfn Thing%d g%d(Thing%d t) { return t; }\nfn void Thing%d.m(&self) {}\n", j, j, j, j, j);
		proj.workspace.parse_and_register_file(string::tformat("/virtual/other%d.c3", i), src.str_view());
	}
	String path = "/virtual/small.c3";
	String src = "module small;\nstruct Item { int x; }\nfn void Item.m(&self) {}\nfn void f() {}\n";
	proj.workspace.parse_and_register_file(path, src);

	NanoDuration best = (NanoDuration)long::max;
	for (int r = 0; r < 5; r++)
	{
		Clock start = clock::now();
		proj.workspace.parse_and_register_file(path, src);
		NanoDuration elapsed = start.mark();
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void reregistering_time_ignores_unrelated_files() @test
{
	NanoDuration small = time_reregistering_with_unrelated_files(50);
	NanoDuration large = time_reregistering_with_unrelated_files(200);
	double ratio = (double)large / (double)small;
	assert(ratio < 2.0, "4x unrelated files took %.1fx time (%s -> %s)", ratio, small, large);
}

<* Best of 3 timings of a hover on the member after `count` times `call`. *>
fn NanoDuration time_chain(String call, int count)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	DString out = dstring::temp("module app;\nalias Held = fn Node*(int);\nstruct Node { int size; Held held; Node* inner; }\nfn Node* Node.add(&self, int item) => self;\nmacro Node.same(&self) => self;\nfn void main()\n{\n\tNode node;\n\tnode");
	for (int idx = 0; idx < count; idx++) out.append(call);
	out.append(".size;\n}\n");
	proj.workspace.process_file("/virtual/chain.c3", out.str_view());
	Uri u = uri::from_file_path(tmem, "/virtual/chain.c3");
	NanoDuration best = (NanoDuration)long::max;
	for (int run = 0; run < 3; run++)
	{
		Clock start = clock::now();
		String text = hover::hover(&proj, u, { .line = 8, .character = "\tnode.s".len + call.len * count })!!;
		NanoDuration elapsed = start.mark();
		assert(text.contains("int size"), "%d times %s: %s", count, call, text);
		if (elapsed < best) best = elapsed;
	}
	return best;
}

fn void typing_a_call_chain_grows_linearly() @test
{
	foreach (call : (String[]){ ".add(1)", ".same()", ".held(1)", ".same().inner" })
	{
		// 3.5x the calls: evaluating a receiver twice per call gives a ratio of 32 or more.
		double ratio = (double)time_chain(call, 7) / (double)time_chain(call, 2);
		assert(ratio < 12.0, "7 calls of %s took %.1fx the time of 2", call, ratio);
	}
}
