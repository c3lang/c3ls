module lsp::analysis::macro_expand;
import analyzer, lsp, std::collections::list, std::collections::map, std::io;

<*
 Extracts the exact source text of a node from the SourceFile buffer.
*>
fn String get_node_source_text(SourceFile* sf, Node* node)
{
	if (!sf || !node) return "";
	if (node.range.start.line < 0 || node.range.end.line < 0) return cursor::spelling(node, tmem);
	return source_text(sf, node.range).trim();
}

<*
 Body of the macro `mac` as `call` invokes it: its source with each
 parameter replaced by the argument bound to it and the body parameter's
 calls by the trailing block, formatted. Empty when there is no body.
*>
fn String? expand_macro(AnalyzerContext* ctx, SourceFile* sf, CallExpr* call, MacroDecl* mac)
{
	SourceFile* mf = source_file::file_of(ctx, mac)!;
	Node* body = mac.body.get()!;
	if (!call) return NOT_FOUND~;

	HashMap{String, String} args;
	args.tinit();
	bind_arguments(ctx, sf, mf, call, mac, &args);

	String body_name = mac.body_params.get().as(BodyParamDecl).name.get().text ?? "";
	String block = source_text(sf, call.macro_body_expr.get().as(MacroBodyExpr).body.get().range) ?? "";

	Token[] tokens = mf.lexer.tokens.array_view();
	OffsetCursor offsets = { .text = mf.content };
	DString out;
	out.tinit();
	sz previous_end = offsets.at(body.range.start);
	for (sz idx = mf.lexer.first_token_at(body.range.start); idx < tokens.len && tokens[idx].start.before(body.range.end); idx++)
	{
		Token token = tokens[idx];
		sz start = offsets.at(token.start);
		out.append(mf.content[previous_end:start - previous_end]);
		previous_end = offsets.at(token.end());
		String text = mf.content[start:previous_end - start];
		if (body_name.len && text == body_name && idx + 1 < tokens.len && tokens[idx + 1].kind == LPAREN)
		{
			idx = min(formatting::matching_close(tokens, idx + 1), tokens.len - 1);
			if (idx + 1 < tokens.len && tokens[idx + 1].kind == EOS) idx++;
			previous_end = offsets.at(tokens[idx].end());
			out.append(block);
			continue;
		}
		out.append(args.get(text) ?? text);
	}

	String expanded = out.str_view().trim();
	if (!expanded.len || expanded == "{}") return NOT_FOUND~;
	return formatting::format_block(tmem, expanded) ?? expanded;
}

<*
 Fills `args` with the text each parameter of `mac` takes in `call`: the
 receiver of a method call, positional and named arguments, then defaults.
 Arguments that are not a single operand are parenthesized, as macro
 arguments are evaluated as a whole.
 @param [&in] call
 @param [&in] mac
*>
fn void bind_arguments(AnalyzerContext* ctx, SourceFile* sf, SourceFile* mf, CallExpr* call, MacroDecl* mac, HashMap{String, String}* args) @local
{
	CallTarget target = query::call_target(ctx, sf, call);
	NodeArray params = mac.params;
	if (target.first_param && params.len)
	{
		args.set(param_name(params[0]), operand_text(sf, call.callee.as(AccessExpr).left));
	}
	foreach (idx, arg : call.args)
	{
		if (!arg) continue;
		if (arg.kind == NAMED_ARG_EXPR)
		{
			NamedArgExpr* named = arg.as(NamedArgExpr);
			args.set(named.name.text, operand_text(sf, named.value));
			continue;
		}
		sz index = idx + target.first_param;
		if (index < params.len) args.set(param_name(params[index]), operand_text(sf, arg));
	}
	foreach (param : params)
	{
		String name = param_name(param);
		if (!name.len || args.has_key(name)) continue;
		if (try init_expr = param.as(VarDecl).init_expr.get()) args.set(name, operand_text(mf, init_expr));
	}
}

fn String param_name(Node* param) @local
{
	return param && param.kind == VAR_DECL ? param.as(VarDecl).name.text() : "";
}

<*
 Source of `expr` in `sf`, in parentheses unless it is a single operand.
 @param [&in] expr
*>
fn String operand_text(SourceFile* sf, Node* expr) @local
{
	String text = source_text(sf, expr.range);
	switch (expr.kind)
	{
		case IDENT_EXPR:
		case LITERAL_EXPR:
		case CALL_EXPR:
		case ACCESS_EXPR:
		case DESIGNATOR_EXPR:
		case MAYBE_DEREF_EXPR:
		case GROUP_EXPR:
		case TYPE_EXPR:
		case INITIALIZER_LIST_EXPR:
		case COMPOUND_LITERAL_EXPR:
		case BUILTIN_EXPR:
		case COMPILER_CONST_EXPR:
			return text;
		default:
			return string::tformat("(%s)", text);
	}
}

fn String source_text(SourceFile* sf, Range range) @local
{
	OffsetCursor offsets = { .text = sf.content };
	sz start = offsets.at(range.start);
	return sf.content[start:offsets.at(sf.lexer.written_range(range).end) - start];
}

<*
 Byte offsets of locations in `text`, for locations given in order.
*>
struct OffsetCursor
{
	String text;
	int line;
	sz line_start;
}

fn sz OffsetCursor.at(&self, Location loc)
{
	while (self.line < loc.line)
	{
		sz rest = self.text.len - self.line_start;
		self.line_start += (self.text[self.line_start..].index_of_char('\n') ?? (rest - 1)) + 1;
		self.line++;
	}
	sz offset = self.line_start;
	for (int units = 0; offset < self.text.len && units < loc.column && self.text[offset] != '\n'; offset++)
	{
		units += core::utf16_units_of_byte(self.text[offset]);
	}
	while (offset < self.text.len && core::utf16_units_of_byte(self.text[offset]) == 0) offset++;
	return offset;
}
