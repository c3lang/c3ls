module analyzer::lexer;
import analyzer::core, std::io, std::collections::list, std::sort;

fn void Lexer.init(&self, AnalyzerContext* ctx, String buffer, bool emit_comments = false)
{
	*self = { .ctx = ctx, .buffer = buffer, .current = buffer.len > 0 ? buffer[0] : 0, .emit_comments = emit_comments };
	self.tokens.init(ctx.allocator);
	self.comments.init(ctx.allocator);
}

fn void Lexer.free(&self)
{
	self.tokens.free();
	self.comments.free();
}

struct Token
{
	char* text;
	Location start;
	uint len;
	TokenKind kind;
}

fn Token new_token(TokenKind kind, String value, Location start) @inline
{
	return { .text = value.ptr, .start = start, .len = value.len, .kind = kind };
}

fn String Token.value(&self) @inline => (String)self.text[:self.len];
fn Range Token.range(&self) @inline => { self.start, self.end() };

fn Location Token.end(&self)
{
	Location end = self.start;
	foreach (character : self.value())
	{
		if (character == '\n')
		{
			end.line++;
			end.column = 0;
		}
		else
		{
			end.column += core::utf16_units_of_byte(character);
		}
	}
	return end;
}

struct Comment
{
	Range range;
	<* LINE_COMMENT, BLOCK_COMMENT, or DOCS_TEXT for the prose of a doc block. *>
	TokenKind kind;
}

struct Lexer
{
	AnalyzerContext* ctx;
	String buffer;
	List{Token} tokens;
	List{Comment} comments;
	Location location;
	char current;
	int index;
	bool emit_comments;
}

<*
 Whether `loc` is in the comment. The end of a line comment is too, as
 typing there continues the comment.
*>
fn bool Comment.contains(&self, Location loc) => self.range.contains(loc) || (self.kind == LINE_COMMENT && loc == self.range.end);

<*
 Index of the first token starting at or after `loc`.
*>
fn sz Lexer.first_token_at(&self, Location loc)
{
	return sort::binarysearch(self.tokens.array_view(), (Token){}, &token_starts_before, &loc);
}

<*
 Index of the last token starting before `loc`, not counting the end of file token.
*>
fn sz Lexer.last_token_before(&self, Location loc) => min(self.first_token_at(loc), self.tokens.len() - 1) - 1;

<*
 `range` cut at its last token. The range of an unfinished node extends past it.
*>
fn Range Lexer.written_range(&self, Range range) => { range.start, self.tokens[self.last_token_before(range.end)].end() };

<*
 Index of the token containing `loc`, or -1.
*>
fn sz Lexer.token_at(&self, Location loc)
{
	sz tok_idx = self.first_token_at(loc);
	if (tok_idx >= self.tokens.len() || loc.before(self.tokens[tok_idx].start)) tok_idx--;
	return tok_idx >= 0 && self.tokens[tok_idx].range().contains(loc) ? tok_idx : -1;
}

<*
 Never equal, so a binary search ends at the first token starting at or after `loc`.
 @param [&in] loc
*>
fn int token_starts_before(Token token, Token unused, Location* loc) @local => token.start.before(*loc) ? -1 : 1;

<*
 Whether `loc` is inside a comment or the prose of a doc block of the lexed text.
*>
fn bool Lexer.in_comment(&self, Location loc)
{
	sz index = sort::binarysearch(self.comments.array_view(), (Comment){}, &comment_starts_after, &loc) - 1;
	return index >= 0 && self.comments[index].contains(loc);
}

<*
 Never equal, so a binary search ends past every comment starting at or before `loc`.
 @param [&in] loc
*>
fn int comment_starts_after(Comment comment, Comment unused, Location* loc) @local
{
	Location start = comment.range.start;
	return start.line < loc.line || (start.line == loc.line && start.column <= loc.column) ? -1 : 1;
}

fn bool Token.is_eof(&self) @inline => self.kind == EOF;

fn bool is_digit(char character) @inline => character.is_digit();
fn bool is_alpha(char character) @inline => character.is_alpha();
fn bool is_ident(char c) @inline => is_alpha(c) || is_digit(c) || c == '_';
<*
 Whether `c` may be part of a name, its `@`, `#` or `$` sigil included.
*>
fn bool is_name(char c) @inline => is_ident(c) || c == '@' || c == '#' || c == '$';
fn bool Lexer.eof(&self) => self.current == 0;

fn bool is_all_upper(String text)
{
	bool has_alpha = false;
	if (text == "_") return false;

	for (usz idx = 0; idx < text.len; idx++)
	{
		char character = text[idx];
		if (character.is_lower()) return false;
		if (character.is_upper() || character == '_') has_alpha = true;
	}
	return has_alpha;
}

fn char Lexer.peek(&self, sz ahead = 1) @inline
{
	if (self.index + ahead >= self.buffer.len) return 0;
	return self.buffer[self.index + ahead];
}

<*
 Token of `kind` spanning from `start_index`/`start` to the current position.
*>
fn Token Lexer.token_since(&self, TokenKind kind, int start_index, Location start)
{
	return new_token(kind, self.get_string(start_index, self.index - start_index), start);
}

fn String Lexer.get_string(&self, int start, int len)
{
	return self.buffer[start : len];
}

fn void skip_whitespace(Lexer* self)
{
	while (self.current != 0 && self.current.is_space())
	{
		advance(self);
	}
}

fn Token lex_line_comment(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	advance(self, 2);
	while (self.current != 0 && self.current != '\n' && self.current != '\r')
	{
		advance(self);
	}

	return self.token_since(LINE_COMMENT, start_index, start);
}

fn Token lex_block_comment(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	advance(self, 2);
	int depth = 1;
	while (self.current != 0 && depth != 0)
	{
		if (self.current == '/' && self.peek(1) == '*')
		{
			advance(self, 2);
			depth++;
		}
		else if (self.current == '*' && self.peek(1) == '/')
		{
			advance(self, 2);
			depth--;
		}
		else
		{
			advance(self);
		}
	}

	return self.token_since(BLOCK_COMMENT, start_index, start);
}

fn Token lex_char(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	advance(self);

	while (self.current != 0 && self.current != '\n')
	{
		char character = self.buffer[self.index];

		if (character == '\'')
		{
			advance(self);
			return self.token_since(CHAR_LITERAL, start_index, start);
		}

		if (character == '\\' && self.peek() != '\n')
		{
			advance(self, 2);
			continue;
		}

		advance(self);
	}

	if (self.current == '\n')
	{
		diagnostics::error(self.ctx, { start, self.location }, "A line break is not allowed in a character literal.");
	}
	else
	{
		diagnostics::error(self.ctx, { start, self.location }, "The character literal did not terminate.");
	}
	return self.token_since(ERROR, start_index, start);
}

fn Token lex_string(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	advance(self);

	// A string ends on its line, as in c3c; only raw strings span lines.
	while (self.current != 0 && self.current != '\n')
	{
		char character = self.current;

		if (character == '"')
		{
			advance(self);
			return self.token_since(STRING_LITERAL, start_index, start);
		}

		if (character == '\\' && self.peek() != '\n')
		{
			advance(self, 2);
			continue;
		}

		advance(self);
	}

	if (self.current == '\n')
	{
		diagnostics::error(self.ctx, { start, self.location }, "The end of the line was reached while parsing the string. Did you forget (or accidentally add) a '\"' somewhere?");
	}
	else
	{
		diagnostics::error(self.ctx, { start, self.location }, "The end of the file was reached while parsing the string. Did you forget (or accidentally add) a '\"' somewhere?");
	}
	return self.token_since(ERROR, start_index, start);
}

fn Token lex_raw_string(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	advance(self);

	while (self.current != 0)
	{
		if (self.current == '`')
		{
			if (self.peek(1) == '`')
			{
				advance(self, 2);
				continue;
			}
			advance(self);
			return self.token_since(STRING_LITERAL, start_index, start);
		}
		advance(self);
	}

	diagnostics::error(self.ctx, { start, self.location }, "Reached the end of the file looking for the end of the raw string that starts here. Did you forget a '`' somewhere?");
	return self.token_since(ERROR, start_index, start);
}

fn TokenKind lookup_keyword(String text)
{
	if (try kw = Keyword::lookup_field(name, text))
	{
		return kw.token;
	}
	if (try pt = PrimitiveType::lookup_field(name, text))
	{
		return pt.token;
	}
	return IDENT;
}

fn Token lex_identifier(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;

	advance(self);
	while (self.current != 0 && is_ident(self.current))
	{
		advance(self);
	}

	int length = self.index - start_index;
	if (length <= 0)
	{
		diagnostics::error(self.ctx,
		{ start, self.location },
		"Length of identifier was less or eq to 0");
		return new_token(ERROR, "", start);
	}

	String text = self.get_string(start_index, length);
	TokenKind kind = categorize_identifier(self, text);

	return new_token(kind, text, start);
}

fn Token lex_number(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	TokenKind kind = INT_DECIMAL_LITERAL;

	if (self.current == '0' && (ascii::to_lower(self.peek()) == 'x'))
	{
		kind = INT_HEX_LITERAL;
		advance(self, 2);
		while (self.current != 0 && (ascii::is_xdigit(self.current) || self.current == '_'))
		{
			advance(self);
		}

		if (self.current != 0 && self.current == '.' && self.peek() != '.')
		{
			kind = FLOAT_HEX_LITERAL;
			advance(self);
			while (self.current != 0 && (ascii::is_xdigit(self.current) || self.current == '_'))
			{
				advance(self);
			}
		}

		if (self.current != 0 && (self.current == 'p' || self.current == 'P'))
		{
			char next_ch = self.peek();
			if (ascii::is_xdigit(next_ch) || next_ch == '-' || next_ch == '+')
			{
				kind = FLOAT_HEX_LITERAL;
				advance(self);
				if (self.current == '-' || self.current == '+') advance(self);
				while (self.current != 0 && (ascii::is_xdigit(self.current) || self.current == '_'))
				{
					advance(self);
				}
			}
		}
	}
	else if (self.current == '0' && (ascii::to_lower(self.peek()) == 'b'))
	{
		kind = INT_BIN_LITERAL;
		advance(self, 2);
		while (self.current != 0 && (ascii::is_bdigit(self.current) || self.current == '_'))
		{
			advance(self);
		}
	}
	else if (self.current == '0' && (ascii::to_lower(self.peek()) == 'o'))
	{
		kind = INT_OCTAL_LITERAL;
		advance(self, 2);
		while (self.current != 0 && (ascii::is_odigit(self.current) || self.current == '_'))
		{
			advance(self);
		}
	}
	else
	{
		kind = INT_DECIMAL_LITERAL;

		while (self.current != 0 && (ascii::is_digit(self.current) || self.current == '_'))
		{
			advance(self);
		}

		if (self.current != 0 && self.current == '.' && self.peek() != '.')
		{
			kind = FLOAT_DECIMAL_LITERAL;
			advance(self);
			while (self.current != 0 && (ascii::is_digit(self.current) || self.current == '_'))
			{
				advance(self);
			}
		}

		if (self.current != 0 && (self.current == 'e' || self.current == 'E'))
		{
			char next_ch = self.peek();
			if (ascii::is_digit(next_ch) || next_ch == '-' || next_ch == '+')
			{
				kind = FLOAT_DECIMAL_LITERAL;
				advance(self);
				if (next_ch == '-' || next_ch == '+') advance(self);
				while (self.current != 0 && (ascii::is_digit(self.current) || self.current == '_'))
				{
					advance(self);
				}
			}
		}
	}

	// Suffixes accepted by c3c: integers `u`, `ul`, `ull`, `l`, `ll`;
	// decimals `f`, `d` (which also make an integer literal a float).
	switch ((char)ascii::to_lower(self.current))
	{
		case 'u':
			advance(self);
			if (ascii::to_lower(self.current) == 'l')
			{
				advance(self);
				if (ascii::to_lower(self.current) == 'l') advance(self);
			}
		case 'l':
			advance(self);
			if (ascii::to_lower(self.current) == 'l') advance(self);
		case 'f':
		case 'd':
			if (kind == INT_DECIMAL_LITERAL) kind = FLOAT_DECIMAL_LITERAL;
			advance(self);
		default:
			break;
	}
	if (self.current != 0 && is_ident(self.current))
	{
		while (self.current != 0 && is_ident(self.current)) advance(self);
		diagnostics::error(self.ctx, { start, self.location }, "This doesn't seem to be a valid literal.");
	}

	return self.token_since(kind, start_index, start);
}

fn Token lex_hex_array(Lexer* self)
{
	Location start = self.location;
	int start_index = self.index;
	char start_quote = self.peek();
	advance(self, 2);

	// Digits are validated when the parser decodes the literal.
	while (self.current != 0)
	{
		bool closing = self.current == start_quote;
		advance(self);
		if (closing) break;
	}

	return self.token_since(BYTES_LITERAL, start_index, start);
}

fn void lex_contract(Lexer* self)
{
	while (self.current == ' ' || self.current == '\t' || self.current == '\n' || self.current == '\r')
	{
		advance(self);
	}

	Location start_loc = self.location;
	int start_index = self.index;
	bool at_line_start = true;

	while (self.current != 0 && !(self.current == '*' && self.peek() == '>'))
	{
		if (self.current == '\n' || self.current == '\r')
		{
			advance(self);
			while (self.current == ' ' || self.current == '\t')
			{
				advance(self);
			}
			at_line_start = true;
			if (self.current == '@')
			{
				break;
			}
			continue;
		}

		if (at_line_start && self.current == '@')
		{
			break;
		}

		at_line_start = false;
		advance(self);
	}

	if (self.index > start_index)
	{
		Token tok = self.token_since(DOCS_TEXT, start_index, start_loc);
		self.tokens.push(tok);
		// Only the prose is a comment; contract clauses are code.
		self.comments.push({ tok.range(), DOCS_TEXT });
	}

	while (self.current != 0)
	{
		Token tok = next(self);

		if (tok.kind == LINE_COMMENT || tok.kind == BLOCK_COMMENT)
		{
			continue;
		}

		if (tok.kind == DOCS_END)
		{
			self.tokens.push(tok);
			return;
		}

		if (tok.kind == EOF)
		{
			self.tokens.push(tok);
			return;
		}

		if (tok.kind == RETURN)
		{
			tok.kind = IDENT;
		}

		self.tokens.push(tok);
	}
}

fn void advance(Lexer* self, int len = 1)
{
	for (int idx = 0; idx < len; idx++)
	{
		if (self.index < self.buffer.len)
		{
			char character = self.buffer[self.index];
			if (character == '\n')
			{
				self.location.line++;
				self.location.column = 0;
			}
			else
			{
				self.location.column += core::utf16_units_of_byte(character);
			}
			self.index++;
		}
	}
	self.current = (self.index < self.buffer.len) ? self.buffer[self.index] : 0;
}

fn Token Lexer.emit(&self, TokenKind kind, String value)
{
	Location start = self.location;
	value = self.get_string(self.index, value.len);
	advance(self, value.len);

	return new_token(kind, value, start);
}

fn void tokenize(Lexer* lexer)
{
	while (true)
	{
		Token tok = next(lexer);
		if (tok.kind == LINE_COMMENT || tok.kind == BLOCK_COMMENT)
		{
			lexer.comments.push({ tok.range(), tok.kind });
			if (!lexer.emit_comments) continue;
		}
		lexer.tokens.push(tok);
		if (tok.kind == EOF) break;
		if (tok.kind == DOCS_START) lex_contract(lexer);
	}
}

fn Token next(Lexer* lexer)
{
	skip_whitespace(lexer);

	switch (lexer.current)
	{
		case 0: break;
		case '=':
			switch (lexer.peek(1))
			{
			case '=': return lexer.emit(EQEQ, "==");
			case '>': return lexer.emit(IMPLIES, "=>");
			default:
		}
		return lexer.emit(EQ, "=");
		case '|':
			switch (lexer.peek(1))
			{
			case '|':
				if (lexer.peek(2) == '|')
				{
					return lexer.emit(CT_OR_OP, "|||");
				}
				return lexer.emit(OR, "||");
			case '=': return lexer.emit(BIT_OR_ASSIGN, "|=");
		}
		return lexer.emit(BIT_OR, "|");
		case '!':
			switch (lexer.peek())
			{
			case '!': return lexer.emit(BANGBANG, "!!");
			case '=': return lexer.emit(NOT_EQUAL, "!=");
		}
		return lexer.emit(BANG, "!");
		case ':':
			if (lexer.peek() == ':')
			{
				return lexer.emit(SCOPE, "::");
			}
			return lexer.emit(COLON, ":");
		case '[':
			if (lexer.peek() == '<')
			{
				return lexer.emit(LVEC, "[<");
			}
			return lexer.emit(LBRACKET, "[");
		case ']':
			return lexer.emit(RBRACKET, "]");
		case '>':
			switch (lexer.peek(1))
			{
			case '>':
				if (lexer.peek(2) == '=')
				{
					return lexer.emit(RSHIFT_ASSIGN, ">>=");
				}
				return lexer.emit(RSHIFT, ">>");
			case '=': return lexer.emit(GREATER_EQ, ">=");
			case ']': return lexer.emit(RVEC, ">]");
		}
		return lexer.emit(GREATER, ">");
		case '<':
			switch (lexer.peek(1))
			{
			case '<':
				if (lexer.peek(2) == '=')
				{
					return lexer.emit(LSHIFT_ASSIGN, "<<=");
				}
				return lexer.emit(LSHIFT, "<<");
			case '=': return lexer.emit(LESS_EQ, "<=");
			case '*':
				return lexer.emit(DOCS_START, "<*");
		}
		return lexer.emit(LESS, "<");
		case '&':
			switch (lexer.peek())
			{
			case '&':
				{
					if (lexer.peek(2) == '&')
					{
						return lexer.emit(CT_AND_OP, "&&&");
					}

					return lexer.emit(AND, "&&");
				}
			case '=': return lexer.emit(BIT_AND_ASSIGN, "&=");
		}
		return lexer.emit(AMP, "&");
		case '*':
			switch (lexer.peek())
			{
			case '=': return lexer.emit(MULT_ASSIGN, "*=");
			case '>':
				if (lexer.peek(2) == ']') break;
				return lexer.emit(DOCS_END, "*>");
		}
		return lexer.emit(ASTERISK, "*");
		case '?':
			switch (lexer.peek())
			{
			case '?':
				if (lexer.peek(2) == '?')
				{
					return lexer.emit(CT_TERNARY, "???");
				}
				return lexer.emit(QUESTQUEST, "??");
			case ':': return lexer.emit(ELVIS, "?:");
		}
		return lexer.emit(QUESTION, "?");
		case '.':
			if (lexer.peek() == '.')
			{
				if (lexer.peek(2) == '.')
				{
					return lexer.emit(ELLIPSIS, "...");
				}

				return lexer.emit(DOTDOT, "..");
			}
			return lexer.emit(DOT, ".");
		case '%':
			if (lexer.peek() == '=')
			{
				return lexer.emit(MOD_ASSIGN, "%=");
			}
			return lexer.emit(MOD, "%");
		case '^':
			if (lexer.peek() == '=')
			{
				return lexer.emit(BIT_XOR_ASSIGN, "^=");
			}
			return lexer.emit(BIT_XOR, "^");
		case '+':
			switch (lexer.peek())
			{
			case '+':
				{
					if (lexer.peek(2) == '+')
					{
						if (lexer.peek(3) == '=')
						{
							return lexer.emit(CT_CONCAT_ASSIGN, "+++=");
						}
						return lexer.emit(CT_CONCAT_OP, "+++");
					}
					return lexer.emit(PLUSPLUS, "++");
				}
			case '=':
				return lexer.emit(PLUS_ASSIGN, "+=");
		}
		return lexer.emit(PLUS, "+");
		case '-':
			switch (lexer.peek())
			{
			case '-': return lexer.emit(MINUSMINUS, "--");
			case '=': return lexer.emit(MINUS_ASSIGN, "-=");
			case '>': return lexer.emit(ARROW, "->");
		}
		return lexer.emit(MINUS, "-");
		case '~': return lexer.emit(BIT_NOT, "~");
		case '(': return lexer.emit(LPAREN, "(");
		case ')': return lexer.emit(RPAREN, ")");
		case '{': return lexer.emit(LBRACE, "{");
		case '}': return lexer.emit(RBRACE, "}");
		case ';': return lexer.emit(EOS, ";");
		case ',': return lexer.emit(COMMA, ",");
		case '/':
			switch (lexer.peek(1))
			{
			case '/': return lex_line_comment(lexer);
			case '*': return lex_block_comment(lexer);
			case '=': return lexer.emit(DIV_ASSIGN, "/=");
			default: break;
		}
		return lexer.emit(DIV, "/");
		case '\'':
			return lex_char(lexer);
		case '"':
			return lex_string(lexer);
		case '`':
			return lex_raw_string(lexer);
		case '$':
			if (lexer.peek(1) == '$')
			{
				return lexer.emit(BUILTIN, "$$");
			}
			nextcase;
		case 'b':
			if (lexer.peek(1) == '6' && lexer.peek(2) == '4' && (lexer.peek(3) == '`' || lexer.peek(3) == '"' || lexer.peek(3) == '\''))
			{
				Location start = lexer.location;
				int start_index = lexer.index;
				char quote_char = lexer.peek(3);
				advance(lexer, 4);
				while (lexer.current != 0)
				{
					if (lexer.current == quote_char)
					{
						advance(lexer);
						return new_token(BYTES_LITERAL, lexer.get_string(start_index, lexer.index - start_index), start);
					}
					advance(lexer);
				}
				diagnostics::error(lexer.ctx, { start, lexer.location }, "The base64 string seems to be missing a terminating '%c'", quote_char);
				return lexer.token_since(ERROR, start_index, start);
			}
			nextcase;
		case 'x':
			if (lexer.peek(1) == '"' || lexer.peek(1) == '\'' || lexer.peek(1) == '`')
			{
				return lex_hex_array(lexer);
			}
			nextcase;
		case '@':
			return lex_identifier(lexer);
		case '#':
			if (lexer.index == 0 && lexer.peek(1) == '!')
			{
				return lex_line_comment(lexer);
			}
			return lex_identifier(lexer);
		default:
			if (is_digit(lexer.current)) return lex_number(lexer);
			if (is_ident(lexer.current)) return lex_identifier(lexer);

			if (lexer.current != 0)
			{
				int len = 1;
				while ((lexer.peek(len) & 0xC0) == 0x80) len++;
				Token err = lexer.emit(ERROR, lexer.get_string(lexer.index, len));
				diagnostics::error(lexer.ctx, err.range(), "Unexpected character: %s", err.value());
				return err;
			}
			break;
	}

	return new_token(EOF, lexer.get_string(lexer.index, 0), lexer.location);
}

fn TokenKind categorize_identifier(Lexer* self, String text)
{
	if (text.len == 0) return ERROR;

	char prefix     = text[0];
	String base;

	if (prefix == '@' && text.len == 1)
	{
		return AT;
	}

	if (prefix == '@' || prefix == '$' || prefix == '#')
	{
		base = text[1 : text.len - 1];

		if (prefix == '$')
		{
			TokenKind kind = lookup_keyword(text);
			if (kind != IDENT) return kind;
		}
	}
	else
	{
		base = text;
		TokenKind kind = lookup_keyword(base);
		if (kind != IDENT) return kind;
	}

	while (base.len > 0 && base[0] == '_')
	{
		base = base[1..];
	}

	bool is_type  = false;
	bool is_const = false;

	if (base.len > 0)
	{
		char first_char = base[0];
		if (first_char.is_upper())
		{
			if (is_all_upper(base))
			{
				is_const = true;
			}
			else
			{
				is_type = true;
			}
		}
	}

	if (prefix == '@')
	{
		if (is_const) return AT_CONST_IDENT;
		if (is_type) return AT_TYPE_IDENT;
		return AT_IDENT;
	}
	if (prefix == '$')
	{
		if (is_const) return CT_CONST_IDENT;
		if (is_type) return CT_TYPE_IDENT;
		return CT_IDENT;
	}
	if (prefix == '#')
	{
		if (is_const) return HASH_CONST_IDENT;
		if (is_type) return HASH_TYPE_IDENT;
		return HASH_IDENT;
	}

	if (is_const) return CONST_IDENT;
	if (is_type) return TYPE_IDENT;
	return IDENT;
}
