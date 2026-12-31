module lsp::analysis::selection_ranges;
import analyzer, lsp, uri;

<*
 For each of `positions`, the ranges of the nodes enclosing it, innermost first, each
 linked to the next larger one. A position outside every node gets its own empty range.
*>
fn SelectionRange[]? get_selection_ranges(LspProject* project, Uri uri, LspPosition[] positions)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	SelectionRange[] found = alloc::new_array(tmem, SelectionRange, positions.len);
	foreach (idx, pos : positions)
	{
		found[idx].range = { pos, pos };
		Location loc = analysis::to_location(pos);
		Node*? node = query::node_at(sf, loc);
		if (catch node) continue;
		SelectionRange* outer;
		Range outer_range;
		foreach (enclosing : query::ancestors_of(sf, node))
		{
			Range range = sf.lexer.written_range(enclosing.range);
			if (!range.touches(loc)) range = enclosing.range;
			if (outer && (range == outer_range || !outer_range.contains_range(range))) continue;
			outer = alloc::new(tmem, SelectionRange, { analysis::to_lsp_range(range), outer });
			outer_range = range;
		}
		// A literal run keeps no node per element: the element is its token.
		if (node.kind == INITIALIZER_LIST_EXPR && node.as(InitializerListExpr).is_literal_run())
		{
			sz tok_idx = sf.lexer.token_at(loc);
			if (tok_idx >= 0)
			{
				Token tok = sf.lexer.tokens[tok_idx];
				if (tok.kind != COMMA && tok.kind != LBRACE && tok.kind != RBRACE)
				{
					outer = alloc::new(tmem, SelectionRange, { analysis::to_lsp_range(tok.range()), outer });
				}
			}
		}
		if (outer) found[idx] = *outer;
	}
	return found;
}
