module lsp::analysis::folding_ranges;

import analyzer::core;
import analyzer::cursor;
import analyzer::lexer;

import std::collections::list, std::collections::set;
import std::io;

import lsp::core;
import lsp;
import uri;

<*
 Folding ranges collected so far, each start and end line pair once.
*>
struct Folds
{
	Lexer* lexer;
	List{FoldingRange} ranges;
	HashSet{ulong} seen;
}

fn void Folds.add(&self, int start_line, int end_line, String kind)
{
	if (end_line <= start_line || !self.seen.add((ulong)start_line << 32 | (uint)end_line)) return;
	self.ranges.push({ .startLine = (uint)start_line, .endLine = (uint)end_line, .kind = kind });
}

<*
 First line of `node`, skipping its docs: those fold on their own.
*>
fn int Folds.header_line(&self, Node* node) => self.lexer.tokens[self.lexer.first_token_at(cursor::header_start(node))].start.line;

fn ChildVisitResult collect_folding_callback(Node* child, Node* parent, void* user_data)
{
	if (!child || child.kind == ERROR) return CONTINUE;
	Folds* folds = user_data;

	if (child.range.start.line < child.range.end.line)
	{
		switch (child.kind)
		{
			case COMPOUND_STMT:
			case STRUCT_DECL:
			case ENUM_DECL:
			case SWITCH_STMT:
			case INTERFACE_DECL:
			case FAULTDEF_DECL:
			case FN_DECL:
			case MACRO_DECL:
			case FOR_STMT:
			case WHILE_STMT:
			case DO_WHILE_STMT:
			case FOREACH_STMT:
			case IF_STMT:
				folds.add(folds.header_line(child), folds.lexer.written_range(child.range).end.line, "region");
			default:
				break;
		}
	}

	return RECURSE;
}

fn void collect_comment_folds(Lexer* lexer, Folds* folds)
{
	foreach (comment : lexer.comments)
	{
		if (comment.kind == BLOCK_COMMENT && comment.range.end.line > comment.range.start.line)
		{
			folds.add(comment.range.start.line, comment.range.end.line, "comment");
		}
	}
	int docs_start = -1;
	foreach (tok : lexer.tokens)
	{
		switch (tok.kind)
		{
			case DOCS_START:
				docs_start = tok.start.line;
			case DOCS_END:
				if (docs_start >= 0 && tok.end().line > docs_start) folds.add(docs_start, tok.end().line, "comment");
				docs_start = -1;
			default:
				break;
		}
	}
}

fn FoldingRange[]? get_folding_ranges(LspProject* project, Uri uri)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;

	Folds folds = { .lexer = &sf.lexer };
	folds.ranges.tinit();
	folds.seen.tinit();

	int import_start = -1;
	int import_end = -1;

	foreach (stmt : sf.ast.statements)
	{
		if (stmt && stmt.kind == IMPORT_DECL)
		{
			if (import_start == -1)
			{
				import_start = stmt.range.start.line;
			}
			import_end = sf.lexer.written_range(stmt.range).end.line;
		}
		else
		{
			if (import_start != -1 && import_end > import_start)
			{
				folds.add(import_start, import_end, "imports");
			}
			import_start = -1;
			import_end = -1;
		}
	}
	if (import_start != -1 && import_end > import_start)
	{
		folds.add(import_start, import_end, "imports");
	}

	// With several modules in a file, each folds from its `module` line to its last statement.
	sz modules;
	foreach (stmt : sf.ast.statements) if (stmt.kind == MODULE_DECL) modules++;
	if (modules > 1)
	{
		int start = -1;
		int end;
		foreach (stmt : sf.ast.statements)
		{
			if (stmt.kind == MODULE_DECL)
			{
				if (start >= 0) folds.add(start, end, "region");
				start = folds.header_line(stmt);
			}
			end = sf.lexer.written_range(stmt.range).end.line;
		}
		folds.add(start, end, "region");
	}

	foreach (stmt : sf.ast.statements)
	{
		if (!stmt || stmt.kind == ERROR) continue;
		cursor::visit(stmt, null, {.on_enter = &collect_folding_callback }, &folds);
	}

	collect_comment_folds(&sf.lexer, &folds);

	return folds.ranges.array_view();
}
