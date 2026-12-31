<*
 Pratt parsing using Binding power

	Resources for Binding power pratt parsing:
	- https://matklad.github.io/2020/04/13/simple-but-powerful-pratt-parsing.html
*>
module analyzer::parser;

import std::core::ascii;

import std::io;
import std::collections::list;
import std::encoding;
import analyzer::core;
import analyzer::lexer;
<*
 Parse an alias-only C3 function pointer type.

 Function pointer syntax is formed from a function declaration with the name
 omitted, and C3 exposes it through alias declarations.
 @require scope.ctx.current.kind == FN
*>
fn Node* parse_fn_type_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	// A named `fn` starts a declaration: the type before it is missing.
	if (starts_fn_declaration(ctx))
	{
		diagnostics::error(ctx.context, ctx.current.range(), "Expected a type here.");
		return ctx.ast.error(ctx.missing_token_range());
	}
	Range start = ctx.current.range();
	advance(ctx);
	TypeExpr* node = ctx.ast.alloc_node(TypeExpr, start);
	defer node.range.end = ctx.node_end();
	node.type_kind = TYPE_FUNCTION;
	node.func.ret_type = parse_type_expr(scope);
	node.func.params = parse_parameter_list(scope);
	node.func.attributes = parse_attributes(scope, node);
	return node;
}

<*
 Parse a type target for a TYPE_IDENT alias.

 C3 function pointer types are alias-only, so this helper accepts `fn` syntax
 for aliases without making `fn` a general type-expression start.
 @require(scope.ctx != null) : "Parser context positioned at the alias target."
*>
fn Node* parse_alias_type_target(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	switch (ctx.current.kind)
	{
		case FN:
			return parse_fn_type_expr(scope);
		default:
			return parse_expr(scope);
	}
}

<*
 Parse a C3 type expression.

 Handles primitive and named type identifiers plus postfix pointer, array,
 slice, vector, and generic type forms.
 @require(scope.ctx != null) : "Parser context positioned at the first type token."
*>
fn Node* parse_type_expr(ContextScope scope, Node* path_expr = null)
{
	ParseContext* ctx = scope.ctx;
	ParseFlags flags = scope.flags;
	Range start = ctx.current.range();

	diagnostics::log_debug("parse_type_expr");

	switch (ctx.current.kind)
	{
		case FN:
			return parse_fn_type_expr(scope);
		default:
			// A declaration keyword: the type before it is missing.
			if (at_start_of_decl(ctx))
			{
				diagnostics::error(ctx.context, ctx.current.range(), "Expected a type here.");
				return ctx.ast.error(ctx.missing_token_range());
			}
	}

	TypeExpr* current_type = ctx.ast.alloc_node(TypeExpr, start);
	defer current_type.range.end = ctx.node_end();

	switch (true)
	{
		case consume(ctx, CT_TYPEFROM):
			{
				current_type.type_kind = TYPE_TYPEFROM;
				expect(ctx, current_type, LPAREN);
				current_type.expr = parse_expr(scope);
				expect(ctx, current_type, RPAREN);
				break;
			}
		case consume(ctx, CT_TYPEOF):
			{
				current_type.type_kind = TYPE_TYPEOF;
				expect(ctx, current_type, LPAREN);
				current_type.expr = parse_expr(scope);
				expect(ctx, current_type, RPAREN);
				break;
			}
		case is_type_primitive(ctx.current.kind):
			{
				Token tok = ctx.current;
				advance(ctx);

				current_type.type_kind = TYPE_IDENTIFIER;
				current_type.unresolved.name.set(ctx.ident(tok));
				current_type.unresolved.path.set(null);
				break;
			}
		default:
			{
				Node* path = path_expr ? path_expr : parse_path_expr(scope, {.as_prefix = true });

				switch (ctx.current.kind)
				{
				case TYPE_IDENT:
					current_type.type_kind = TYPE_IDENTIFIER;
					current_type.unresolved.name.set(ctx.ident(ctx.current));
					current_type.unresolved.path.set(path);
					advance(ctx);
				default:
					diagnostics::error(ctx.context, ctx.current.range(), "Expected type identifier");
					// No type is written: it is missing here.
					if (!path) return ctx.ast.error(ctx.missing_token_range());
					current_type.flags.has_error = true;
					skip_until(ctx, { EOS, ASTERISK, LBRACE, QUESTION, LVEC, LBRACKET });
					break;
			}
			break;
		}
	}
	// The base type ends at its name: suffixes such as `{int}` wrap it in new nodes.
	current_type.range.end = ctx.node_end();

	while (true)
	{
		Token tok = ctx.current;

		switch (tok.kind)
		{
			case QUESTION:
				if (flags.type_as_expression) return current_type;
				advance(ctx);
				current_type.optional = true;
				continue;

			case ASTERISK:
				advance(ctx);

				TypeExpr* ptr_node = ctx.ast.alloc_node(TypeExpr, { start.start, tok.end() });
				ptr_node.type_kind = TYPE_POINTER;
				ptr_node.modify.base = current_type;

				current_type = ptr_node;
				continue;

			case LVEC:
				advance(ctx);

				TypeExpr* vec_node = ctx.ast.alloc_node(TypeExpr, { start.start, ctx.current.end() });
				vec_node.type_kind = TYPE_VECTOR;
				vec_node.array.base = current_type;

				bool inferred = consume(ctx, ASTERISK);
				if (!inferred)
				{
					vec_node.array.len_expr.set(parse_expr(scope, ADDITIVE));
				}

				expect(ctx, vec_node, RVEC);
				// An `@` without a name is the `@simd` attribute missing it.
				if (ctx.is(AT))
				{
					AttributeDecl* simd = ctx.ast.alloc_node(AttributeDecl, ctx.current.range());
					simd.flags.has_error = true;
					diagnostics::error(ctx.context, ctx.current.range(), "Expected an attribute name after '@'.");
					vec_node.array.simd.set(simd);
					advance(ctx);
				}
				else if (ctx.is(AT_IDENT))
				{
					AttributeDecl* simd = ctx.ast.alloc_node(AttributeDecl, ctx.current.range());
					simd.name.set(ctx.ident(ctx.current));
					simd.attribute_kind = AttributeKind::lookup_field(str, ctx.current.value()) ?? AttributeKind.NONE;
					if (simd.attribute_kind != SIMD)
					{
						diagnostics::error(ctx.context, ctx.current.range(), "Only '@simd' is a valid attribute, found '%s'.", ctx.current.value());
					}
					else if (inferred)
					{
						diagnostics::error(ctx.context, ctx.current.range(), "The '@simd' attribute cannot be used on an inferred vector type.");
					}
					vec_node.array.simd.set(simd);
					advance(ctx);
				}
				vec_node.range.end = ctx.node_end();

				current_type = vec_node;
				continue;

			case LBRACKET:
				advance(ctx);

				TypeExpr* arr_node = ctx.ast.alloc_node(TypeExpr, { start.start, ctx.current.end() });

				switch (ctx.current.kind)
				{
				case RBRACKET:
					advance(ctx);
					arr_node.type_kind = TYPE_SLICE;
					arr_node.modify.base = current_type;
				case ASTERISK:
					if (ctx.peek(1).kind == RBRACKET)
					{
						advance(ctx, 2);
						arr_node.type_kind = TYPE_ARRAY;
						arr_node.array.base = current_type;
						arr_node.array.len_expr.set(null);
						break;
					}
					nextcase
				default;
				default:
					arr_node.type_kind = TYPE_ARRAY;
					arr_node.array.base = current_type;
					arr_node.array.len_expr.set(parse_expr(scope));
					expect(ctx, arr_node, RBRACKET);
					break;
			}

			arr_node.range.end = ctx.node_end();
			current_type = arr_node;
			continue;

			case LBRACE:
				if (flags.no_generics) return current_type;

				TypeExpr* gen_node = ctx.ast.alloc_node(TypeExpr, { start.start, ctx.current.end() });
				gen_node.type_kind = TYPE_GENERIC;
				gen_node.generic.base = current_type;
				gen_node.generic.params = parse_generics_list(scope);
				gen_node.range.end = ctx.node_end();

				current_type = gen_node;
				continue;

			default:
				break;
		}

		break;
	}

	return current_type;
}

fn Node* parse_ident_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	Node* path_prefix;

	diagnostics::log_debug("parse_ident: %s", ctx.current.value());

	if (ctx.peek(1).kind == SCOPE)
	{
		path_prefix = parse_path_expr(scope, {.as_prefix = true });
	}
	Token tok = ctx.current;
	switch (tok.kind)
	{
		case TYPE_IDENT:
			return parse_type_expr(scope, path_prefix);
		case IDENT:
		case CONST_IDENT:
		case AT_IDENT:
		case CT_IDENT:
		case HASH_IDENT:
			{
				Range full_range = path_prefix ? (Range){ path_prefix.range.start, tok.end() } : (Range){ start.start, tok.end() };
				IdentExpr* ident = ctx.ast.alloc_node(IdentExpr, full_range);
				ident.ident = ctx.ident(tok);
				ident.path_expr.set(path_prefix);

				advance(ctx);
				ident.range.end = ctx.node_end();
				return ident;
			}
		default:
			// A path with no name after it is the expression; what follows is not consumed.
			diagnostics::error(ctx.context, tok.range(), "Expected a type, function or constant.");
			return path_prefix ?: ctx.ast.error(ctx.missing_token_range());
	}
}

<*
 Joins adjacent string literals and returns the text between the quotes. Raw strings are escaped, so that all parts
 read the same way.
*>
fn String parse_join_strings(ContextScope scope) @local
{
	ParseContext* ctx = scope.ctx;
	DString joined;
	joined.tinit();
	while (!ctx.eof() && ctx.is(STRING_LITERAL))
	{
		String literal = ctx.current.value();
		String text = literal[1:^2];
		if (literal[0] == '`') text = text.treplace("``", "`").treplace(`\`, `\\`).treplace(`"`, `\"`).treplace("\n", `\n`);
		joined.append(text);
		advance(ctx);
	}
	return joined.copy_str(ctx.allocator);
}

<*
 Decode one `x"..."` or `b64"..."` token, appending its bytes to `out`.
*>
fn bool decode_bytes_token(ParseContext* ctx, Token tok, DString* out) @local
{
	bool is_b64 = tok.value().starts_with("b64");
	sz prefix_len = is_b64 ? (sz)4 : (sz)2;
	if (tok.value().len < prefix_len + 1) return true;

	DString digits;
	digits.tinit();
	foreach (character : tok.value()[prefix_len : tok.value().len - (prefix_len + 1)])
	{
		if (!character.is_space()) digits.append_char(character);
	}

	if (is_b64)
	{
		char padding = digits.len() % 4 == 0 ? base64::DEFAULT_PAD : base64::NO_PAD;
		// c3c ignores the unused low bits of the last char; the stdlib rejects them.
		String data = digits.str_view().trim_right("=");
		char unused_bits = data.len % 4 == 2 ? 0xF : data.len % 4 == 3 ? 0x3 : 0;
		char last_value = data.len ? base64::STANDARD.reverse[data[^1]] : 0xFF;
		if (unused_bits && last_value != 0xFF) digits[data.len - 1] = base64::STD_ALPHABET[last_value & ~unused_bits];
		char[]? decoded = base64::decode(tmem, digits.str_view(), padding);
		if (catch err = decoded)
		{
			diagnostics::error(ctx.context, tok.range(), "Failed to decode Base64(%s)", err);
			return false;
		}
		out.append((String)decoded);
		return true;
	}

	if (digits.len() % 2 != 0)
	{
		diagnostics::error(ctx.context, tok.range(),
			"Hex literal payload must have an even number of digits (got %s chars in '%s')",
			digits.len(),
			digits.str_view());
		return false;
	}

	char[]? decoded = hex::decode(tmem, digits.str_view());
	if (catch err = decoded)
	{
		diagnostics::error(ctx.context, tok.range(), "Failed to decode hex(%s): %s", digits.str_view(), err);
		return false;
	}
	out.append((String)decoded);
	return true;
}

<*
 Adjacent byte literals concatenate; each token is decoded by its own kind.
*>
fn bool parse_join_bytes(ContextScope scope, LiteralExpr* literal) @local
{
	ParseContext* ctx = scope.ctx;
	if (ctx.eof() || !ctx.is(BYTES_LITERAL)) return false;

	DString joined;
	joined.tinit();
	bool ok = true;
	while (!ctx.eof() && ctx.is(BYTES_LITERAL))
	{
		Token tok = ctx.current;
		advance(ctx);
		if (!decode_bytes_token(ctx, tok, &joined)) ok = false;
	}
	if (!ok) return false;

	literal.bytes = (char[])joined.str_view().copy(ctx.allocator);
	return true;
}

fn Node* parse_literal_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	LiteralExpr* literal = ctx.ast.alloc_node(LiteralExpr, start);
	if (!read_literal(scope, literal)) return ctx.ast.error(start);
	literal.range.end = ctx.node_end();
	return literal;
}

<*
 Reads the literal at the current token into `literal` and moves past it,
 reporting a malformed one. Returns whether it was well formed.
 @param [&out] literal
*>
fn bool read_literal(ContextScope scope, LiteralExpr* literal) @local
{
	ParseContext* ctx = scope.ctx;
	Token token = ctx.current;
	String token_text = token.value();

	diagnostics::log_debug("literal_expr: %s", token.kind.description);

	switch (token.kind)
	{
		case NULL:
			literal.literal_kind = NULL_LITERAL;
			advance(ctx);
			break;
		case TRUE:
			literal.literal_kind = BOOL_LITERAL;
			literal.boolean = true;
			advance(ctx);
			break;
		case FALSE:
			literal.literal_kind = BOOL_LITERAL;
			literal.boolean = false;
			advance(ctx);
			break;
		case INT_DECIMAL_LITERAL:
		case INT_HEX_LITERAL:
		case INT_OCTAL_LITERAL:
		case INT_BIN_LITERAL:
			literal.literal_kind = INT_LITERAL;
			String clean_string = token_text.treplace("_", "");
			int base = 10;
			usz start_idx = 0;
			switch (token.kind)
			{
			case INT_HEX_LITERAL:
				base = 16;
				start_idx = 2;
			case INT_BIN_LITERAL:
				base = 2;
				start_idx = 2;
			case INT_OCTAL_LITERAL:
				base = 8;
				start_idx = 2;
			default:
				base = 10;
				start_idx = 0;
		}

		String body = clean_string[start_idx..];
		sz end_idx = body.len;
		while DIGIT_LOOP: (end_idx > 0)
		{
			char last_char = body[end_idx - 1];
			if (ascii::is_alpha(last_char))
			{
				switch (base)
				{
					case 16:
						if (ascii::is_xdigit(last_char)) break DIGIT_LOOP;
					case 10:
						if (ascii::is_digit(last_char)) break DIGIT_LOOP;
					case 8:
						if (ascii::is_odigit(last_char)) break DIGIT_LOOP;
					case 2:
						if (ascii::is_bdigit(last_char)) break DIGIT_LOOP;
					default:
						break;
				}

				end_idx--;
			}
			else
			{
				break DIGIT_LOOP;
			}
		}

		String pure_digits = body[0 : end_idx];
		String suffix = body[end_idx..];
		uint128? value = pure_digits.to_uint128(base);
		if (catch err = value)
		{
			diagnostics::error(ctx.context, token.range(), "Failed to parse int literal (%s)", err);
			advance(ctx);
			return false;
		}
		literal.integer = value;
		literal.number = integer_type(value, suffix, base == 10);
		advance(ctx);
		break;
		case FLOAT_DECIMAL_LITERAL:
		case FLOAT_HEX_LITERAL:
			{
				literal.literal_kind = REAL_LITERAL;
				literal.number = (token_text[^1] | 32) == 'f' ? FLOAT : DOUBLE;
				String clean_string = token_text.treplace("_", "");
				sz len              = clean_string.len;
				if (len > 0)
				{
					if (clean_string.ends_with("f32") || clean_string.ends_with("f64"))
					{
						clean_string = clean_string[:^ 3];
					}
					if (clean_string.ends_with("f") || clean_string.ends_with("F") || clean_string.ends_with("d") || clean_string.ends_with("D"))
					{
						switch (token.kind)
						{
						case FLOAT_HEX_LITERAL:
							if (clean_string.contains("p") || clean_string.contains("P"))
							{
								clean_string = clean_string[:^ 1];
							}
						default:
							clean_string = clean_string[:^ 1];
					}
				}
			}
			double? real = clean_string.to_double();
			if (catch err = real)
			{
				diagnostics::error(ctx.context, token.range(), "Failed to decode float literal (%s)", err);
				advance(ctx);
				return false;
			}
			literal.real = real;
			advance(ctx);
			break;
		}
		case STRING_LITERAL:
			literal.literal_kind = STRING_LITERAL;
			literal.string = parse_join_strings(scope);
			break;
		case BYTES_LITERAL:
			literal.literal_kind = BYTES_LITERAL;
			if (!parse_join_bytes(scope, literal))
			{
				return false;
			}
			
		case CHAR_LITERAL:
			literal.literal_kind = INT_LITERAL;
			bool is_valid = read_characters(ctx, token, literal);
			advance(ctx);
			return is_valid;
		default:
			unreachable("Not implemented! (%s)", token.kind.description);
	}
	return true;
}

<*
 The smallest type that holds an integer literal, starting at the one `suffix` asks for. Only literals with a `u`
 suffix, or not written in decimal, can be unsigned.
*>
fn PrimitiveType integer_type(uint128 value, String suffix, bool is_decimal) @local
{
	bool is_unsigned = suffix.len && (suffix[0] | 32) == 'u';
	sz longs = min(is_unsigned ? suffix.len - 1 : suffix.len, 2);
	foreach (type : (PrimitiveType[*]){ INT, UINT, LONG, ULONG, INT128, UINT128 }[longs * 2..])
	{
		if (type.is_signed ? is_unsigned : !is_unsigned && is_decimal) continue;
		sz bits = type.is_signed ? type.size * 8 - 1 : type.size * 8;
		if (bits == 128 || value >> bits == 0) return type;
	}
	return INT128;
}

<*
 Reads a character literal into `literal`: up to sixteen bytes, highest first, or a single unicode character.
 Reports an error and returns false when it is malformed.
 @param [&out] literal
*>
fn bool read_characters(ParseContext* ctx, Token token, LiteralExpr* literal) @local
{
	String text = token.value()[1:^2];
	if (!text.len)
	{
		diagnostics::error(ctx.context, token.range(), "Empty character literal encountered");
		return false;
	}

	uint128 value;
	sz width;
	for (sz pos = 0, sz size = 1; pos < text.len; pos += size)
	{
		uint code = text[pos];
		sz unicode_width;
		size = 1;
		if (code >= 0x80)
		{
			size = text.len - pos;
			Char32? character = conv::utf8_to_char32(&text[pos], &size);
			if (catch character)
			{
				diagnostics::error(ctx.context, token.range(), "Invalid UTF-8 in a character literal");
				return false;
			}
			code = character;
			unicode_width = code > 0xFFFF ? 4 : 2;
		}
		else if (code == '\\')
		{
			if (pos + 1 == text.len)
			{
				diagnostics::error(ctx.context, token.range(), "Malformed escape sequence in character literal");
				return false;
			}
			char escape = text[pos + 1];
			size = 2;
			switch (escape)
			{
				case 'n': code = '\n';
				case 'r': code = '\r';
				case 't': code = '\t';
				case '0': code = '\0';
				case 'a': code = 0x07;
				case 'b': code = 0x08;
				case 'e': code = 0x1B;
				case 'f': code = 0x0C;
				case 'v': code = 0x0B;
				case '\\':
				case '\'':
				case '"': code = escape;
				case 'x':
				case 'u':
				case 'U':
					sz digits = escape == 'x' ? 2 : escape == 'u' ? 4 : 8;
					code = 0;
					for (; size < 2 + digits; size++)
					{
						if (pos + size == text.len || !text[pos + size].is_xdigit())
						{
							diagnostics::error(ctx.context, token.range(), "Malformed %s escape sequence", escape == 'x' ? "hex" : "unicode");
							return false;
						}
						code = code << 4 | char.from_hex(text[pos + size]);
					}
					if (escape != 'x') unicode_width = digits / 2;
				default:
					diagnostics::error(ctx.context, token.range(), "Unsupported escape sequence '\\%c'", escape);
					return false;
			}
		}
		if (unicode_width && size < text.len)
		{
			diagnostics::error(ctx.context, token.range(), "A unicode character must be the only one in a character literal");
			return false;
		}
		value = value << 8 | code;
		width += unicode_width ?: 1;
	}
	if (width > 16)
	{
		diagnostics::error(ctx.context, token.range(), "The character literal exceeds 16 characters");
		return false;
	}
	literal.integer = value;
	literal.number = width == 1 ? CHAR : width == 2 ? USHORT : width <= 4 ? UINT : width <= 8 ? ULONG : UINT128;
	return true;
}

<*
 Parse a full path e.g. foo::bar::baz;
*>
fn Node* parse_path_expr(ContextScope scope, PathExprOptions options = {}) => @pool()
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	diagnostics::log_debug("parse_path_expr");

	if (!ctx.is(IDENT))
	{
		if (options.as_prefix) return null;
		diagnostics::error(ctx.context, ctx.current.range(), "Expected a path identifier");
		return ctx.ast.error(start);
	}

	PathExpr* node = ctx.ast.alloc_node(PathExpr, start);
	defer node.range.end = ctx.node_end();
	DString sb; sb.tinit();

	while LOOP: (ctx.is(IDENT))
	{
		switch (options.as_prefix)
		{
			case true:
				if (ctx.peek(1).kind == SCOPE)
				{
					sb.append(ctx.current.value());
					sb.append("::");
					advance(ctx, 2);
				}
				else
				{
					break LOOP;
				}
			case false:
				sb.append(ctx.current.value());
				advance(ctx);

				if (consume(ctx, SCOPE))
				{
					sb.append("::");
					switch (ctx.current.kind)
					{
					case IDENT:
						continue;
					default:
						diagnostics::error(ctx.context, ctx.current.range(), "Expected an identifier after '::'");
						node.flags.has_error = true;
						break LOOP;
				}
			}
			break LOOP;
		}
	}

	node.path = ctx.ident_string(sb.str_view());
	return node;
}

fn Node* parse_binary_expr(ContextScope scope, Node* left, Precedence prec)
{
	ParseContext* ctx = scope.ctx;
	Range start  = ctx.current.range();
	TokenKind kind = ctx.current.kind;
	advance(ctx);
	Node* right = parse_expr(scope.with_flags(
	{
		.type_as_expression
	}
	), prec);

	BinaryExpr* node = ctx.ast.alloc_node(BinaryExpr, { left.range.start, right.range.end });
	node.left = left;
	node.right = right;
	node.op = core::binaryop_from_token(kind);
	return node;
}

fn Node* parse_unary_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	diagnostics::log_debug("parse_unary_expr");
	Range start = ctx.current.range();
	bool is_bang_bang = ctx.is(BANGBANG);
	UnaryExpr* node = ctx.ast.alloc_node(UnaryExpr, start);
	defer node.range.end = ctx.node_end();
	UnaryOpKind? op  = core::unaryop_from_token(ctx.current.kind);
	if (catch op)
	{
		diagnostics::error(ctx.context, ctx.current.range(), "'%s' is not a unary operator.", ctx.current.value());
		error_node(ctx, node);
	}
	else
	{
		node.operator = op;
	}
	advance(ctx);
	node.expr = parse_expr(scope, UNARY);
	if (is_bang_bang)
	{
		UnaryExpr* outer = ctx.ast.alloc_node(UnaryExpr, { start.start, ctx.node_end() });
		outer.expr = node;
		outer.operator = UNARYOP_NOT;
		return outer;
	}
	return node;
}

fn Node* parse_post_unary_expr(ContextScope scope, Node* left, Precedence bp)
{
	ParseContext* ctx = scope.ctx;
	Range start = { left.range.start, ctx.current.end() };
	PostUnaryExpr* node = ctx.ast.alloc_node(PostUnaryExpr, start);
	defer node.range.end = ctx.node_end();
	switch (ctx.current.kind)
	{
		case BANG: node.operator = UNARYOP_RETHROW;
		case BANGBANG: node.operator = UNARYOP_FORCE_UNWRAP;
		case PLUSPLUS: node.operator = UNARYOP_INC;
		case MINUSMINUS: node.operator = UNARYOP_DEC;
		default:
			diagnostics::error(ctx.context, ctx.current.range(), "'%s' is not a unary operator.", ctx.current.value());
			error_node(ctx, node);
	}
	node.expr = left;
	advance(ctx);
	return node;
}

fn Node* parse_expr_list(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	ExprList* node = ctx.ast.alloc_node(ExprList, ctx.current.range());
	defer node.range.end = ctx.node_end();
	List{Node*} exprs;
	exprs.tinit();
	while (!ctx.eof())
	{
		exprs.push(parse_decl_or_expr(scope));
		if (ctx.eof() || !consume(ctx, COMMA)) break;
	}

	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());
	return node;
}

fn Node* parse_contract_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	ContractExpr* node = ctx.ast.alloc_node(ContractExpr, start);
	defer node.range.end = ctx.node_end();

	if (ctx.is(LBRACKET))
	{
		advance(ctx);
		if (ctx.is(IDENT) || ctx.is(CT_IDENT) || ctx.is(HASH_IDENT) || ctx.is(TYPE_IDENT))
		{
			IdentExpr* pinpoint = ctx.ast.alloc_node(IdentExpr, ctx.current.range());
			pinpoint.ident = ctx.ident(ctx.current);
			node.pinpoint.set(pinpoint);
			advance(ctx);
		}
		(void)consume(ctx, RBRACKET);
	}

	node.exprs = parse_expr_list(scope.with_only_flags(
	{
		.is_contract
	}
	));

	if (!ctx.eof() && consume(ctx, COLON))
	{
		if (!ctx.is(STRING_LITERAL))
		{
			diagnostics::error(ctx.context, ctx.current.range(), "Expected a string after ':'");
			error_node(ctx, node);
		}

		node.expr_string.set(parse_expr(scope));
	}

	return node;
}

fn Node* parse_call_expr(ContextScope scope, Node* callee)
{
	ParseContext* ctx = scope.ctx;
	Range start = callee.range;
	CallExpr* node = ctx.ast.alloc_node(CallExpr, callee.range);
	defer node.range.end = ctx.node_end();
	expect(ctx, node, LPAREN);
	node.callee = callee;

	diagnostics::log_debug("call_expr: %s", ctx.current.value());

	if (!ctx.is(RPAREN) && !ctx.is(EOS) && !ctx.eof())
	{
		diagnostics::log_debug("call_expr - args");
		node.args = parse_arg_list(scope);
	}

	NodeArray body_args;
	if (consume(ctx, EOS))
	{
		body_args = parse_parameter_list(scope.with_only_flags(
		{
			.is_call
		}
		));
	}

	// A `]` or `}` right before the call's `)`, as in `g(a])`, closes nothing in the call.
	if ((ctx.is(RBRACKET) || ctx.is(RBRACE)) && ctx.peek(1).kind == RPAREN)
	{
		diagnostics::error(ctx.context, ctx.current.range(), "Unexpected '%s' in the argument list.", ctx.current.value());
		advance(ctx);
	}
	expect(ctx, node, RPAREN);

	if (starts_attribute(ctx) && !scope.flags.is_contract)
	{
		Token tok = ctx.current;
		node.attributes = parse_attributes(scope, node);

		foreach (attr : node.attributes)
		{
			AttributeDecl* attr_decl = attr.as(AttributeDecl);
			switch (attr_decl.attribute_kind)
			{
				case AttributeKind.INLINE:
				case AttributeKind.PURE:
				case AttributeKind.NOINLINE:
					break;
				default:
					diagnostics::error(ctx.context, tok.range(), "Only '@pure', '@inline' and '@noinline' are valid attributes for calls");
					error_node(ctx, attr);
			}
		}
	}
	Node* body = null;
	if (ctx.is(LBRACE))
	{
		body = parse_compound_stmt(scope);
	}

	if (body || body_args)
	{
		Range range = {
			.start = body_args.len ? body_args[0].range.start : body.range.start,
			.end = body ? body.range.end : body_args[^1].range.end
		};
		MacroBodyExpr* body_node = ctx.ast.alloc_node(MacroBodyExpr, range);
		body_node.args = body_args;
		body_node.body.set(body);
		node.macro_body_expr.set(body_node);
	}

	return node;
}

fn Node* parse_catch_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	CatchExpr* node = ctx.ast.alloc_node(CatchExpr, ctx.current.range());
	advance(ctx);
	defer node.range.end = ctx.node_end();

	Node* sub_expr = starts_declaration(ctx) ? parse_type_expr(scope) : parse_try_chain_expr(scope);

	List{Node*} exprs;
	exprs.tinit();

	if (consume(ctx, COMMA))
	{
		exprs.push(sub_expr);
		do
		{
			int pos_start = ctx.pos;
			sub_expr = parse_try_chain_expr(scope);

			if (ctx.pos == pos_start)
			{
				diagnostics::error(ctx.context, ctx.current.range(), "Parser failed to advance");
				skip_until(ctx, { COMMA });
			}

			exprs.push(sub_expr);
		}
		while (consume(ctx, COMMA));

		node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());
		return node;
	}

	Node* variable = sub_expr;
	if (sub_expr.kind == TYPE_EXPR)
	{
		node.type.set(sub_expr);
		variable = parse_try_chain_expr(scope);

		if (variable.kind != IDENT_EXPR)
		{
			diagnostics::error(ctx.context, variable.range, "Expected variable name");
			node.flags.has_error = true;
		}
	}

	if (!consume(ctx, EQ))
	{
		if (@ok(node.type.get()))
		{
			diagnostics::error(ctx.context, ctx.missing_token_range(), "Expected '=' in catch-unwrap");
			node.flags.has_error = true;
		}

		node.exprs = alloc::clone_slice(ctx.allocator, (Node*[]){ variable });
		return node;
	}
	node.variable.set(variable);

	while (!ctx.eof())
	{
		exprs.push(parse_try_chain_expr(scope));
		if (!consume(ctx, COMMA)) break;
	}

	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());

	return node;
}

fn Node* parse_cond_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	CondExpr* node = ctx.ast.alloc_node(CondExpr, ctx.current.range());
	defer node.range.end = ctx.node_end();

	List{Node*} exprs;
	exprs.tinit();

	while (!ctx.eof())
	{
		switch (ctx.current.kind)
		{
			case TRY:
				exprs.push(parse_try_unwrap_chain_expr(scope));
				if (ctx.is(COMMA))
				{
					diagnostics::error(ctx.context, ctx.current.range(), "'catch' must be placed last");
					error_node(ctx, node);
				}
				break;
			case CATCH:
				exprs.push(parse_catch_expr(scope));
				if (ctx.is(COMMA))
				{
					diagnostics::error(ctx.context, ctx.current.range(), "'catch' must be placed last");
					error_node(ctx, node);
				}
				break;
			default:
				exprs.push(parse_decl_or_expr(scope));
				if (!consume(ctx, COMMA)) break;
				continue;
		}
		break;
	}

	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());
	return node;
}

fn Node* parse_try_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	TryExpr* node = ctx.ast.alloc_node(TryExpr, ctx.current.range());
	advance(ctx);
	defer node.range.end = ctx.node_end();

	Node* lhs = starts_declaration(ctx) ? parse_type_expr(scope) : parse_try_chain_expr(scope);

	switch (lhs.kind)
	{
		case TYPE_EXPR:
			node.type.set(lhs);
			node.variable = parse_try_chain_expr(scope);

			if (node.variable.kind != IDENT_EXPR)
			{
				diagnostics::error(ctx.context, node.variable.range, "Expected identifier after type in try-expression");
				node.flags.has_error = true;
			}
		default:
			node.variable = lhs;
	}

	if (consume(ctx, EQ))
	{
		node.init.set(parse_try_chain_expr(scope));
	}

	return node;
}

fn Node* parse_try_unwrap_chain_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	TryUnwrapChainExpr* node = ctx.ast.alloc_node(TryUnwrapChainExpr, ctx.current.range());
	defer node.range.end = ctx.node_end();
	List{Node*} exprs;
	exprs.tinit();
	exprs.push(parse_try_expr(scope));
	while (consume(ctx, AND)) exprs.push(ctx.is(TRY) ? parse_try_expr(scope) : parse_try_chain_expr(scope));
	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());
	return node;
}

fn Node* parse_ternary_expr(ContextScope scope, Node* left)
{
	ParseContext* ctx = scope.ctx;
	Range start = left ? (Range){ left.range.start, ctx.current.end() } : ctx.current.range();
	TernaryExpr* node = ctx.ast.alloc_node(TernaryExpr, start);
	defer node.range.end = ctx.node_end();

	node.is_const = ctx.is(CT_TERNARY);
	advance(ctx);
	node.cond = left;

	node.then_expr = parse_expr(scope);

	expect(ctx, node, COLON);

	node.else_expr = parse_expr(scope, TERNARY);

	return node;
}

fn Node* parse_builtin_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	advance(ctx);

	diagnostics::log_debug("builtin");

	Token tok = ctx.current;
	switch (tok.kind)
	{
		case CONST_IDENT:
			advance(ctx);
			CompilerConstExpr* node = ctx.ast.alloc_node(CompilerConstExpr, { start.start, tok.end() });
			node.name = ctx.ident(tok);
			return node;
		case IDENT:
		case TYPE_IDENT:
			advance(ctx);
			BuiltinExpr* node = ctx.ast.alloc_node(BuiltinExpr, { start.start, tok.end() });
			node.name = ctx.ident(tok);
			return node;
		default:
			diagnostics::error(ctx.context, tok.range(), "Expected identifier after '$$'");
			return ctx.ast.error(start);
	}
}

fn Node* parse_splat_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	SplatExpr* node = ctx.ast.alloc_node(SplatExpr, ctx.current.range());
	defer node.range.end = ctx.node_end();

	expect(ctx, node, ELLIPSIS);

	node.inner = parse_expr(scope);

	return node;
}

fn Node* parse_vasplat_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	VasplatExpr* node = ctx.ast.alloc_node(VasplatExpr, start);
	defer node.range.end = ctx.node_end();

	expect(ctx, node, ELLIPSIS);
	expect(ctx, node, CT_VAARG);

	if (consume(ctx, LBRACKET))
	{
		node.range_expr.set(parse_range_expr(scope, null, start));
	}

	return node;
}

<*
 `keyword(expr)`: a node of `$Type` holding `expr` in `inner_expr`.
*>
macro Node* @parse_keyword_call(ContextScope scope, $Type)
{
	ParseContext* ctx = scope.ctx;
	$Type* node = ctx.ast.alloc_node($Type, ctx.current.range());
	defer node.range.end = ctx.node_end();
	advance(ctx);
	expect(ctx, node, LPAREN);
	node.inner_expr = parse_expr(scope);
	expect(ctx, node, RPAREN);
	return node;
}

fn Node* parse_ct_eval_expr(ContextScope scope) => @parse_keyword_call(scope, CtEvalExpr);

fn Node* parse_lambda_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	LambdaExpr* node = ctx.ast.alloc_node(LambdaExpr, start);
	defer node.range.end = ctx.node_end();

	node.visibility = LOCAL;
	advance(ctx);
	if (!ctx.is(LPAREN))
	{
		node.return_type.set(parse_type_expr(scope.with_only_flags({}), null));
	}
	node.params = parse_parameter_list(scope.with_only_flags({ .is_function }));
	if (starts_attribute(ctx))
	{
		node.attributes = parse_attributes(scope, node);
	}

	ContextScope body_scope = scope.with_only_flags({
		.is_local,
		.is_comptime = scope.flags.is_comptime
	});

	switch (true)
	{
		case consume(ctx, IMPLIES):
			node.body = parse_expr(body_scope);
		case ctx.is(LBRACE):
			node.body = parse_compound_stmt(body_scope);
		default:
			diagnostics::error(ctx.context, ctx.current.range(), "Expected the beginning of a block or a shortbody");
			error_node(ctx, node);
			node.body = ctx.ast.error(ctx.missing_token_range());
	}

	return node;
}

fn Node* parse_generic_expr(ContextScope scope, Node* left) => @pool()
{
	ParseContext* ctx = scope.ctx;
	GenericIdentExpr* node = ctx.ast.alloc_node(GenericIdentExpr, left.range);
	defer node.range.end = ctx.node_end();
	node.left = left;
	expect(ctx, node, LBRACE);
	List{Node*} exprs;
	exprs.tinit();
	do
	{
		exprs.push(parse_expr(scope));
		if (!consume(ctx, COMMA))
		{
			expect(ctx, node, RBRACE);
			break;
		}
	}
	while (!ctx.eof() && !consume(ctx, RBRACE));

	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());
	return node;
}

fn Node* parse_group_expr(ContextScope scope)
{
	diagnostics::log_debug("parse_group_expr");
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();

	bool had_error;
	if (!consume(ctx, LPAREN))
	{
		diagnostics::error(ctx.context, ctx.missing_token_range(), "Expected '('");
		had_error = true;
	}
	Node* inner = parse_expr(scope);
	if (!consume(ctx, RPAREN))
	{
		diagnostics::error(ctx.context, ctx.missing_token_range(), "Expected ')'");
		had_error = true;
	}

	if ((inner.kind == TYPE_EXPR || inner.kind == COMPOUND_LITERAL_EXPR) && can_start_expression(ctx.current.kind))
	{
		diagnostics::log_debug("parse_cast_expr");
		Node* operand = ctx.is(LBRACE) ? parse_initializer_list_expr(scope) : parse_expr(scope, UNARY);

		CastExpr* cast = ctx.ast.alloc_node(CastExpr, { start.start, ctx.node_end() });
		cast.inner = inner;
		cast.operand = operand;
		if (had_error) error_node(ctx, cast);
		return cast;
	}

	GroupExpr* group = ctx.ast.alloc_node(GroupExpr, { start.start, ctx.node_end() });
	if (had_error) error_node(ctx, group);
	group.inner = inner;
	return group;
}

fn Node* parse_designator_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Node* path;

	while (true)
	{
		switch (ctx.current.kind)
		{
			case DOT:
				{
					Range start = path ? path.range : ctx.current.range();
					advance(ctx);

					Node* field = null;
					if (can_start_expression(ctx.current.kind) &&
					    ctx.current.kind != RBRACE &&
					    ctx.current.kind != COMMA &&
					    ctx.current.kind != EQ &&
					    ctx.current.kind != EOS)
					{
						field = parse_expr(scope, HIGHEST);
					}

					DesignatorExpr* node = ctx.ast.alloc_node(DesignatorExpr, start);
					node.range.end = ctx.node_end();

					node.designator_kind = DesignatorKind.PERIOD;
					node.path.set(path);
					node.data.field.set(field);

					path = node;
					continue;
				}
			case LBRACKET:
				{
					Range start = ctx.current.range();
					advance(ctx);
					Node* designator_node = parse_range_expr(scope, path, path ? path.range : start);
					path = designator_node;
					continue;
				}
			default:
				break;
		}

		break;
	}

	return path;
}

fn Node* parse_initializer_list_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	InitializerListExpr* node = ctx.ast.alloc_node(InitializerListExpr, start);
	defer node.range.end = ctx.node_end();

	expect(ctx, node, LBRACE);

	if (consume(ctx, RBRACE))
	{
		return node;
	}

	// Number and character literals only, each followed by `,` or the `}`.
	Token[] tokens = ctx.lexer.tokens.array_view();
	sz scan = ctx.pos;
	sz literals;
	bool literal_run;
	while (scan + 1 < tokens.len)
	{
		TokenTraits traits = tokens[scan].kind.traits;
		if (!traits.is_int_literal && !traits.is_float_literal && tokens[scan].kind != CHAR_LITERAL) break;
		literals++;
		scan++;
		bool comma = tokens[scan].kind == COMMA;
		if (comma) scan++;
		if (scan < tokens.len && tokens[scan].kind == RBRACE)
		{
			literal_run = true;
			break;
		}
		if (!comma) break;
	}
	if (literal_run)
	{
		node.literal_count = literals;
		LiteralExpr scratch;
		for (sz idx = 0; idx < literals; idx++)
		{
			@pool()
			{
				if (!read_literal(scope, &scratch)) node.flags.has_error = true;
			};
			consume(ctx, COMMA);
		}
		expect(ctx, node, RBRACE);
		return node;
	}

	List{Node*} exprs;
	exprs.tinit();

	while (!ctx.eof())
	{
		int pos_before = ctx.pos;
		Node* expr;

		switch (true)
		{
			case ctx.is(ELLIPSIS):
				switch (ctx.peek(1).kind)
				{
				case CT_VAARG:
					expr = parse_vasplat_expr(scope);
				default:
					expr = parse_prefix_expr_only(scope);
			}
			case ctx.is(DOT) || ctx.is(LBRACKET):
				Token path_token = ctx.current;
				Node* des_expr   = parse_designator_expr(scope);

				switch (consume(ctx, EQ))
				{
				case true:
					Node* val;
					if (ctx.is(RBRACE) || ctx.is(COMMA) || ctx.is(EOS) || ctx.is(RPAREN))
					{
						diagnostics::error(ctx.context, ctx.current.range(), "Expected expression after '='");
						val = ctx.ast.error(ctx.missing_token_range());
					}
					else
					{
						val = parse_expr(scope);
					}
					DesignatedInitializerExpr* des_init_node = ctx.ast.alloc_node(DesignatedInitializerExpr, path_token.range());
					des_init_node.range.end = ctx.node_end();

					des_init_node.path = des_expr;
					des_init_node.value = val;

					expr = des_init_node;
				case false:
					expr = des_expr;
			}
			case ctx.is(LBRACE):
				expr = parse_initializer_list_expr(scope);
			default:
				expr = parse_expr(scope);
		}

		exprs.push(expr);
		if (ctx.pos == pos_before && !ctx.is(COMMA)) break;

		if (consume(ctx, RBRACE)) break;
		if (ctx.is(EOS) || ctx.is(RPAREN) || at_start_of_decl(ctx) || starts_declaration(ctx)) break;
		expect(ctx, node, COMMA);
		if (ctx.is(RBRACE))
		{
			advance(ctx);
			break;
		}
	}

	node.exprs = alloc::clone_slice(ctx.allocator, exprs.array_view());

	return node;
}

fn Node* parse_access_expr(ContextScope scope, Node* left)
{
	ParseContext* ctx = scope.ctx;
	Range start = { left.range.start, ctx.current.end() };
	TokenKind op_kind      = ctx.current.kind;
	AccessKind access_kind = (op_kind == TokenKind.SCOPE) ? AccessKind.STATIC : AccessKind.INSTANCE;
	advance(ctx);
	Token member_token = ctx.current;

	diagnostics::log_debug("parse_access_expr");

	if (member_token.kind == LBRACKET)
	{
		advance(ctx);
		MaybeDerefExpr* deref_node = ctx.ast.alloc_node(MaybeDerefExpr, { start.start, ctx.current.end() });
		deref_node.left = left;
		return parse_range_expr(scope, deref_node, deref_node.range);
	}

	AccessExpr* node = ctx.ast.alloc_node(AccessExpr, start);
	defer node.range.end = ctx.node_end();

	node.access_kind = access_kind;
	node.left = left;

	switch (member_token.kind)
	{
		case CT_EVAL:
			node.member.set(parse_ct_eval_expr(scope.with_only_flags({ .type_as_expression })));
			break;
		case IDENT:
		case CONST_IDENT:
		case TYPE_IDENT:
		case CT_IDENT:
		case AT_IDENT:
		case TYPEID_TYPE:
		case FAULT_TYPE:
		case LENGTHOF:
		case VOID_TYPE:
		case ANY_TYPE:
		case BOOL_TYPE:
		case CHAR_TYPE:
		case INT_TYPE:
		case UINT_TYPE:
		case LONG_TYPE:
		case ULONG_TYPE:
		case FLOAT_TYPE:
		case DOUBLE_TYPE:
		case SZ_TYPE:
		case USZ_TYPE:
		case IPTR_TYPE:
		case UPTR_TYPE:
			{
				IdentExpr* ident = ctx.ast.alloc_node(IdentExpr, member_token.range());
				ident.ident = ctx.ident(member_token);
				advance(ctx);
				node.member.set(ident);
				break;
			}
		default:
			if (!can_start_expression(member_token.kind))
			{
				node.flags.has_error = true;
				node.member.set(null);
				return node;
			}
			diagnostics::error(ctx.context, member_token.range(), "Expected member identifier after '.'");
			node.member.set(ctx.ast.error(ctx.missing_token_range()));
			break;
	}

	return node;
}

fn Node* parse_range_expr(ContextScope scope, Node* left, Range start)
{
	ParseContext* ctx = scope.ctx;

	DesignatorExpr* designator_node = ctx.ast.alloc_node(DesignatorExpr, start);
	defer designator_node.range.end = ctx.node_end();

	Location bracket_end = ctx.peek(-1).end();
	RangeExpr* range_node = ctx.ast.alloc_node(RangeExpr, { bracket_end, bracket_end });

	designator_node.path.set(left);
	designator_node.data.range = range_node;

	bool is_slice = false;
	TokenKind op_kind = TokenKind.EOS;

	if (ctx.is(COLON) || ctx.is(DOTDOT))
	{
		is_slice = true;
		op_kind = ctx.current.kind;
		advance(ctx);
	}
	else
	{
		if (consume(ctx, BIT_XOR))
		{
			range_node.start_from_end = true;
		}

		range_node.start.set(parse_expr(scope, LOWEST));

		if (ctx.is(COLON) || ctx.is(DOTDOT))
		{
			is_slice = true;
			op_kind = ctx.current.kind;
			advance(ctx);
		}
	}

	if (is_slice && !ctx.is(RBRACKET))
	{
		if (consume(ctx, BIT_XOR))
		{
			range_node.end_from_end = true;
		}

		range_node.end.set(parse_expr(scope, LOWEST));
	}

	expect(ctx, designator_node, RBRACKET);
	range_node.range.end = ctx.node_end();

	switch (is_slice)
	{
		case true:
			designator_node.designator_kind = DesignatorKind.RANGE;

			switch (op_kind)
			{
			case COLON:
				range_node.range_kind = RangeKind.CONST_LEN;
			default:
				switch (true)
				{
				case @ok(range_node.start.get()) && @ok(range_node.end.get()):
					range_node.range_kind = RangeKind.CONST_RANGE;
				case @ok(range_node.end.get()):
					range_node.range_kind = RangeKind.CONST_END;
				default:
					range_node.range_kind = RangeKind.DYNAMIC;
			}
		}
		case false:
			designator_node.designator_kind = DesignatorKind.INDEX;
			range_node.range_kind = RangeKind.SINGLE_ELEMENT;
	}

	return designator_node;
}

fn Node* parse_raise_suffix_expr(ContextScope scope, Node* left, Token left_token)
{
	ParseContext* ctx = scope.ctx;
	switch (left.kind)
	{
		case TYPE_EXPR:
			advance(ctx);
			diagnostics::error(ctx.context, left_token.range(), "Expected a fault before '~'");
			return ctx.ast.error(ctx.current.range());
		default:
			break;
	}
	Range start = { left.range.start, ctx.current.end() };
	OptionalExpr* node = ctx.ast.alloc_node(OptionalExpr, start);
	defer node.range.end = ctx.node_end();
	expect(ctx, node, BIT_NOT);
	node.inner_expr = left;
	return node;
}

fn Node* parse_ct_defined_expr(ContextScope scope) => @pool()
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	advance(ctx);
	CtDefinedExpr* node = ctx.ast.alloc_node(CtDefinedExpr, start);
	defer node.range.end = ctx.node_end();

	expect(ctx, node, LPAREN);

	List{Node*} exprs;
	exprs.tinit();
	while (!ctx.eof() && !consume(ctx, RPAREN))
	{
		exprs.push(parse_decl_or_expr(scope));
		if (!consume(ctx, COMMA))
		{
			expect(ctx, node, RPAREN);
			break;
		}
	}

	node.expr_list = alloc::clone_slice(ctx.allocator, exprs.array_view());

	return node;
}

fn Node* parse_ct_feature(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	advance(ctx);
	CtFeatureExpr* node = ctx.ast.alloc_node(CtFeatureExpr, start);
	defer node.range.end = ctx.node_end();

	expect(ctx, node, LPAREN);
	List{Node*} exprs;
	exprs.init(tmem, 2);
	while (!ctx.is(RPAREN) && !ctx.eof())
	{
		exprs.push(parse_expr(scope));
		if (!consume(ctx, COMMA)) break;
	}
	expect(ctx, node, RPAREN);
	node.expr_list = alloc::clone_slice(ctx.allocator, exprs.array_view());

	return node;
}

fn Node* parse_lengthof_expr(ContextScope scope) => @parse_keyword_call(scope, LengthofExpr);

fn Node* parse_ct_stringify_expr(ContextScope scope) => @parse_keyword_call(scope, CtStringifyExpr);

fn Node* parse_ct_embed_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	CtEmbedExpr* node = ctx.ast.alloc_node(CtEmbedExpr, ctx.current.range());
	defer node.range.end = ctx.node_end();
	advance(ctx);
	expect(ctx, node, LPAREN);
	node.path = parse_expr(scope);
	if (consume(ctx, COMMA)) node.limit.set(parse_expr(scope));
	expect(ctx, node, RPAREN);
	return node;
}

fn Node* parse_vaarg_expr(ContextScope scope)
{
	ParseContext* ctx = scope.ctx;
	Range start = ctx.current.range();
	advance(ctx);
	VaargExpr* node = ctx.ast.alloc_node(VaargExpr, start);
	defer node.range.end = ctx.node_end();

	if (consume(ctx, DOT))
	{
		if (!ctx.is(IDENT) || ctx.current.value() != "len")
		{
			diagnostics::error(ctx.context, ctx.current.range(), "Expected '.len' after '$vaarg'");
			error_node(ctx, node);
		}
		advance(ctx);
		return node;
	}

	expect(ctx, node, LBRACKET);
	node.start_from_end = consume(ctx, BIT_XOR);
	node.expr.set(parse_expr(scope));
	expect(ctx, node, RBRACKET);
	return node;
}

fn Node* parse_ct_reflect_expr(ContextScope scope) => @parse_keyword_call(scope, CtReflectExpr);
