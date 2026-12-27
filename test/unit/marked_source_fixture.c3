module lsp::marked_source_fixture;
import lsp;

struct MarkedSource
{
	String text;
	LspPosition at;
}

<*
 `marked` without its `|`, and the position the `|` was at.
*>
fn MarkedSource parse(String marked)
{
	sz cut = marked.index_of_char('|')!!;
	String before = marked[:cut];
	return {
		.text = string::tformat("%s%s", before, marked[cut + 1..]),
		.at = { before.count("\n"), before.len - (before.rindex_of_char('\n') ?? -1) - 1 }
	};
}
