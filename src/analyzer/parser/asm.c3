module analyzer::parser;

import analyzer::core;
import analyzer::lexer;

<*
 @require scope.ctx.current.kind == ASM
*>
fn Node* parse_asm_block_stmt(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	ParseFlags flags = scope.flags;
	Range start = ctx.current.range();
	advance(ctx);
	diagnostics::log_debug("parse_macro");
	AsmBlockStmt* node = ctx.ast.alloc_node(AsmBlockStmt, start);
	parse_asm_attributes(ctx, true);

	if (consume(ctx, LPAREN))
	{
		node.is_string = true;
		parse_expr(scope);
		(void)expect(ctx, node, RPAREN);
		parse_asm_attributes(ctx, false);
		(void)expect(ctx, node, EOS);
	}
	else if (ctx.current.kind == LBRACE)
	{
		skip_until(ctx, { RBRACE, EOF });
		consume(ctx, RBRACE);
	}
	else
	{
		skip_until(ctx, { RBRACE, EOS, EOF });
		if (ctx.current.kind == RBRACE || ctx.current.kind == EOS)
		{
			advance(ctx);
		}
	}

	return node;
}

<*
 asm_attributes ::= ('@pure' | '@align' | '@clobber' '(' register (',' register)* ')')*
 `@pure` and `@align` appear at most once; before a block, '{' must follow them.
 @param [&inout] ctx
*>
fn void parse_asm_attributes(ParseContext* ctx, bool before_block) @local
{
	bool pure;
	bool aligned;
	while (ctx.is(AT_IDENT))
	{
		Token tok = ctx.current;
		advance(ctx);
		switch (tok.value())
		{
			case "@pure":
				if (pure) diagnostics::error(ctx.context, tok.range(), "'@pure' should only appear once.");
				pure = true;
			case "@align":
				if (aligned) diagnostics::error(ctx.context, tok.range(), "'@align' should only appear once.");
				aligned = true;
			case "@clobber":
				if (!consume(ctx, LPAREN))
				{
					diagnostics::error(ctx.context, ctx.current.range(), "Expected a list of registers, like '($foo, $bar)'.");
					break;
				}
				do
				{
					if (consume(ctx, CT_IDENT) || consume(ctx, CT_CONST_IDENT)) continue;
					diagnostics::error(ctx.context, ctx.current.range(), "Expected a valid register name.");
					skip_until(ctx, { COMMA, RPAREN, EOS });
				}
				while (consume(ctx, COMMA));
				if (!consume(ctx, RPAREN)) diagnostics::error(ctx.context, ctx.current.range(), "Expected ')' after the registers.");
			default:
				diagnostics::error(ctx.context, tok.range(), "Only '@pure', '@align' and '@clobber' attributes are allowed.");
		}
		if (before_block && !ctx.is(AT_IDENT) && !ctx.is(LBRACE))
		{
			diagnostics::error(ctx.context, ctx.current.range(), "Expected '{' after the attribute.");
		}
	}
}
