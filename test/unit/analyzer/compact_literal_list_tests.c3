module compact_literal_list_tests;
import analyzer::core, analyzer::parser;

fn String byte_table(int count, String last = "0x00")
{
	DString s;
	s.tinit();
	s.append("module t;\nconst char[*] TABLE = {");
	for (int i = 0; i < count - 1; i++) s.appendf("0x%02x,", i & 0xff);
	s.appendf("%s};\nfn void f() {}\n", last);
	return s.str_view();
}

fn InitializerListExpr* table_init(AnalyzerContext* ctx, String source)
{
	context::parse_and_register(ctx, source, "t.c3");
	SourceFile* sf = ctx.files.get("t.c3")!!;
	foreach (stmt : sf.ast.statements)
	{
		if (stmt.kind != VAR_DECL) continue;
		return stmt.as(VarDecl).init_expr.get()!!.as(InitializerListExpr);
	}
	unreachable("no var decl");
}

fn void long_literal_list_keeps_no_element_nodes() @test => @pool()
{
	AnalyzerContext* ctx = context::create(mem);
	defer context::free(ctx);
	ctx.compact_literal_lists = true;
	InitializerListExpr* list = table_init(ctx, byte_table(600));
	assert(list.exprs.len == 0);
	SourceFile* sf = ctx.files.get("t.c3")!!;
	assert(sf.lexer.tokens.len() < 30, "tokens kept: %d", sf.lexer.tokens.len());
	assert(sf.lexer.tokens[sf.lexer.token_at({ .line = 2, .column = 0 })].value == "fn");
	assert(ctx.registry.functions.has_key("t::f"));
}

fn void short_or_mixed_lists_keep_their_elements() @test => @pool()
{
	AnalyzerContext* ctx = context::create(mem);
	defer context::free(ctx);
	ctx.compact_literal_lists = true;
	assert(table_init(ctx, byte_table(10)).exprs.len == 10);
	assert(table_init(ctx, byte_table(511)).exprs.len == 511);
	assert(table_init(ctx, byte_table(512)).exprs.len == 0);
	assert(table_init(ctx, byte_table(513)).exprs.len == 0);
	assert(table_init(ctx, byte_table(600, "X")).exprs.len == 600);
	assert(table_init(ctx, byte_table(600, "{ 1 }")).exprs.len == 600);
}

fn void lists_keep_elements_without_the_flag() @test => @pool()
{
	AnalyzerContext* ctx = context::create(mem);
	defer context::free(ctx);
	assert(table_init(ctx, byte_table(600)).exprs.len == 600);
}
