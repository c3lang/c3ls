module lsp::excuse_keyword_test @test;
import lsp, analyzer, uri;

const String NAMED_EXCUSE = `module t;
struct Report { int excuse; }
fn int? attempt(int excuse) => excuse ?: LATE~;
fn void main()
{
	if (catch excuse = attempt(1)) return;
	int excuse = 2;
	excuse++;
	Report report = { .excuse = excuse };
	report.excuse = attempt(excuse: 3) ?? 4;
}
excuse LATE;
excuse { LOST, FORGOTTEN }
`;

macro sz fault_declarations(LspProject* proj, String source)
{
	proj.workspace.process_file("/virtual/excuse.c3", source);
	sz count;
	foreach (stmt : proj.workspace.get_source_file_by_path("/virtual/excuse.c3")!!.ast.statements) if (stmt.kind == FAULTDEF_DECL) count++;
	return count;
}

fn void excuse_is_a_name_outside_declarations()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	test::eq(fault_declarations(&proj, NAMED_EXCUSE), 2);
	foreach (diag : proj.workspace.get_diagnostics("/virtual/excuse.c3")) unreachable(diag.message);
}

fn void only_the_keyword_is_colored_as_one()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	(void)fault_declarations(&proj, NAMED_EXCUSE);
	uint[] data = semantic_tokens::compute_semantic_tokens(&proj, uri::from_file_path(tmem, "/virtual/excuse.c3"))!!.data;
	uint line;
	DString keyword_lines;
	keyword_lines.tinit();
	String[] lines = NAMED_EXCUSE.tsplit("\n");
	uint column;
	for (sz i = 0; i < data.len; i += 5)
	{
		column = data[i] ? data[i + 1] : column + data[i + 1];
		line += data[i];
		bool is_excuse = lines[line][column..].starts_with("excuse");
		if (is_excuse && data[i + 3] == SemanticTokenType.KEYWORD.ordinal) keyword_lines.appendf("%d ", line);
	}
	test::eq(keyword_lines.str_view(), "11 12 ");
}

fn void an_unclosed_function_ends_at_an_excuse()
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	test::eq(fault_declarations(&proj, "module t;\nfn void main()\n{\n\tint total;\nexcuse LATE;\n"), 1);
}
