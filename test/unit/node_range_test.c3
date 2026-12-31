module lsp::node_range_test;

import lsp, analyzer;

const String SOURCE = `
module app;
struct Box <Type>
{
	Type v;
}
struct Pt
{
	int a;
	int b;
}
fn void main()
{
	int x;
	int[] list;
	if (x > 0) { x = 1; }
	for (int i = 0; i < 3; i++) { x++; }
	do { x--; } while (x > 0);
	foreach (v : list) { x += v; }
	switch (x)
	{
		case 1:
			nextcase 2;
		case 2:
			break;
		default:
			x = 0;
	}
	$if true:
		x = 2;
	$endif
	$for var $i = 0; $i < 2; $i++:
		x += $i;
	$endfor
	$switch 1:
		$case 1:
			x = 3;
	$endswitch
	int? r = x;
	Box{int} bx;
	Pt pt = { .a = 1, .b = 2 };
	if (catch r) x = 4;
}
`;

fn ChildVisitResult first_of_kind(Node* c, Node* p, void* data)
{
	Node*[]* first = data;
	if (!(*first)[c.kind.ordinal]) (*first)[c.kind.ordinal] = c;
	return RECURSE;
}

<*
 Whether `node`'s range ends right after `suffix`, its last token.
*>
fn bool ends_with(Node* node, String suffix)
{
	sz end = SOURCE.len;
	String[] lines = SOURCE.tsplit("\n");
	sz offset = 0;
	foreach (i, line : lines)
	{
		if (i == node.range.end.line)
		{
			end = offset + node.range.end.column;
			break;
		}
		offset += line.len + 1;
	}
	return end >= suffix.len && SOURCE[end - suffix.len:suffix.len] == suffix;
}

fn void statement_ranges_end_at_their_last_token() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/ranges.c3", SOURCE);
	SourceFile* sf = proj.workspace.ctx.files.get("/virtual/ranges.c3")!!;
	Node*[] first = mem::temp_array(Node*, NodeKind::values.len);
	foreach (stmt : sf.ast.statements) cursor::visit(stmt, null, { .on_enter = &first_of_kind }, &first);
	Node* generic_type;
	foreach (stmt : first[NodeKind.FN_DECL.ordinal].as(FnDecl).body.get()!!.as(CompoundStmt).statements)
	{
		if (stmt.kind == VAR_DECL && stmt.as(VarDecl).name.is("bx")) generic_type = stmt.as(VarDecl).type.get()!!;
	}

	assert(ends_with(first[NodeKind.COMPOUND_STMT.ordinal], "x = 4;\n}"));
	assert(ends_with(first[NodeKind.IF_STMT.ordinal], "{ x = 1; }"));
	assert(ends_with(first[NodeKind.FOR_STMT.ordinal], "{ x++; }"));
	assert(ends_with(first[NodeKind.DO_WHILE_STMT.ordinal], "while (x > 0);"));
	assert(ends_with(first[NodeKind.FOREACH_STMT.ordinal].as(ForeachStmt).variable, "v"));
	// A case has no closing token, so it extends to the line of the next one.
	assert(ends_with(first[NodeKind.CASE_STMT.ordinal], "nextcase 2;\n"));
	assert(ends_with(first[NodeKind.NEXTCASE_STMT.ordinal], "nextcase 2;"));
	assert(ends_with(first[NodeKind.CONTINUE_BREAK_STMT.ordinal], "break;"));
	assert(ends_with(first[NodeKind.CT_IF_STMT.ordinal], "$endif"));
	assert(ends_with(first[NodeKind.CT_FOR_STMT.ordinal], "$endfor"));
	assert(ends_with(first[NodeKind.CT_SWITCH_STMT.ordinal], "$endswitch"));
	assert(ends_with(first[NodeKind.CATCH_EXPR.ordinal], "catch r"));
	assert(ends_with(first[NodeKind.DESIGNATED_INITIALIZER_EXPR.ordinal], ".a = 1"));
	assert(ends_with(generic_type, "Box{int}"));
}

fn void unfinished_initializer_keeps_the_statement_after_it() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/unfinished_init.c3", "module t;\nfn void f(int c)\n{\n\tint chosen = \n\tif (c == 1) {}\n\tint z = 1;\n}\n");
	SourceFile* sf = proj.workspace.get_source_file_by_path("/virtual/unfinished_init.c3")!!;
	DString kinds;
	kinds.tinit();
	foreach (stmt : sf.ast.statements[1].as(FnDecl).body.get()!!.as(CompoundStmt).statements) kinds.appendf("%s ", stmt.kind);
	test::eq(kinds.str_view(), "VAR_DECL IF_STMT VAR_DECL ");
}

fn void missing_operand_keeps_the_body_of_its_if() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/missing_operand.c3", "module t;\nfn void f(int c)\n{\n\tif (c == ) {}\n\tint z = 1;\n}\n");
	SourceFile* sf = proj.workspace.get_source_file_by_path("/virtual/missing_operand.c3")!!;
	DString kinds;
	kinds.tinit();
	foreach (stmt : sf.ast.statements[1].as(FnDecl).body.get()!!.as(CompoundStmt).statements) kinds.appendf("%s ", stmt.kind);
	test::eq(kinds.str_view(), "IF_STMT VAR_DECL ");
}

fn void missing_initializer_value_keeps_the_statement_after_it() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/missing_value.c3", "module t;\nfn void f()\n{\n\tint[2] c = { , 1 };\n\tif (c[0]) {}\n\tint z = 1;\n}\n");
	SourceFile* sf = proj.workspace.get_source_file_by_path("/virtual/missing_value.c3")!!;
	DString kinds;
	kinds.tinit();
	foreach (stmt : sf.ast.statements[1].as(FnDecl).body.get()!!.as(CompoundStmt).statements) kinds.appendf("%s ", stmt.kind);
	test::eq(kinds.str_view(), "VAR_DECL IF_STMT VAR_DECL ");
}

const String UNFINISHED = `
module app;
struct Bag { int[] list; int count; }
alias Callback = fn int ( int first );
macro @twice ( int first ; @body ( int each ) ) => $$abs ( first ) ;
fn int Bag.at ( &self , int nth ) @operator ( [ ] ) => self.list [ nth ] ;
fn int* Bag.ref ( &self , int nth ) @operator ( & [ ] ) { return &self.list [ nth ] ; }
fn void main ( )
{
	int one = - 1 ;
	int[4] list ;
	one = one + 2 ;
	assert ( one == ( 1 + 2 ) ) ;
	if ( one ) one ++ ;
	if ( one ) { one ++ ; } else { return ; }
	for ( int nth = 0 ; nth < 3 ; nth ++ ) one += nth ;
	foreach ( value : list [ 1 .. 2 ] ) one = value ;
	while ( one > 0 ) one -- ;
	defer one -- ;
	switch ( one )
	{
		case 1 .. 2 : nextcase 3 ;
		case 3 : one = 4 ;
		default : break ;
	}
	Callback call = fn int ( int first ) => first ;
	call = fn int ( int first ) { return first ; } ;
	Bag bag = { .list = { 1 , 2 } , .count = one ? 1 : 2 } ;
}
`;

fn ChildVisitResult check_inside_parent(Node* child, Node* parent, void* source)
{
	if (!child) return CONTINUE;
	assert(!parent || parent.range.contains_range(child.range), "%s outside its %s in:%s", child.kind, parent.kind, *(String*)source);
	return RECURSE;
}

fn void nodes_of_unfinished_code_lie_inside_their_parents() @test
{
	foreach (at, letter : UNFINISHED)
	{
		if (letter != ' ' && letter != '\n') continue;
		@pool()
		{
			String source = UNFINISHED[..at];
			AnalyzerContext* context = context::create(tmem);
			defer context::free(context);
			context::process(context, source, "unfinished.c3");
			foreach (stmt : context.files.get("unfinished.c3")!!.ast.statements)
			{
				if (stmt) cursor::visit(stmt, null, { .on_enter = &check_inside_parent }, &source);
			}
		};
	}
}
