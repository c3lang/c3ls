module lsp::translator;
import std::encoding::json, std::collections::object, std::time, lsp;

excuse { INVALID_MESSAGE, INCOMPLETE_JSON }

struct LspMessage
{
	String rpc;
	MessageKind method;
	<* The request's id as sent, a number or a string; null for a notification or an answer from the client. *>
	Object* id;
	MessageParams params;
	Allocator allocator;
	<* When its handling began. *>
	Clock started;
}

fn void LspMessage.free(&self)
{
	if (self.allocator == tmem) return;
	self.rpc.free(self.allocator);
	if (self.id) self.id.free();
	$foreach $m : MessageParams::members:
		if (self.method.params == $m.type) object::recursively_free{$m.type}(self.allocator, &self.params.$m);
	$endforeach
}

<*
 The uri of the document the message is about, or "" when it names none.
*>
fn String LspMessage.document_uri(&self)
{
	$foreach $m : MessageParams::members:
		if (self.method.params == $m.type)
		{
			$if $defined(self.params.$m.document):
				return self.params.$m.document.uri;
			$endif
			$if $defined(self.params.$m.text_document):
				return self.params.$m.text_document.uri;
			$endif
		}
	$endforeach
	return "";
}

<*
 Turn data into JSONRPC string
 @param [in] expr
 @return "JSONRPC string allocated with `allocator`"
*>
macro String encode(expr, Allocator allocator)
{
	String expr_json = json::marshal(allocator, expr, NONE);
	// Appended, not formatted with `%s`: the formatter copies a string one character at a time.
	DString out;
	out.init(allocator, expr_json.len + 32);
	out.appendf("Content-Length: %d\r\n\r\n", expr_json.len);
	out.append(expr_json);
	return out.str_view();
}

struct Envelope @local
{
	String jsonrpc;
	Object* id;
	String method;
}

struct Request <Params> @local
{
	Params params;
}

fn ParamsType? params(Allocator allocator, String message) <ParamsType> @local
{
	return json::unmarshal(allocator, message, Request{ParamsType}).params ?? INVALID_MESSAGE~!;
}

<*
	Decode JSONRPC message
	@param [in] message : `json message without the header`
	@return "LSP message allocated with `allocator`"
	@return? INVALID_MESSAGE
*>
fn LspMessage? decode(Allocator allocator, String message) => @pool()
{
	if (!message) return INVALID_MESSAGE~;
	Envelope envelope = json::unmarshal(tmem, message, Envelope) ?? INVALID_MESSAGE~!;

	LspMessage msg = {
		.allocator = allocator,
		.rpc = (envelope.jsonrpc ?: "2.0").copy(allocator),
		.method = lsp::message_kind_from_string(envelope.method),
	};
	if (envelope.id && envelope.method)
	{
		if (envelope.id.is_int()) msg.id = object::new_int(allocator, envelope.id.i);
		if (envelope.id.is_string()) msg.id = object::new_string(allocator, envelope.id.s);
	}

	$foreach $k : MessageKind::values:
		int $n = 0;
		$foreach $m : MessageParams::members:
			$if $m.type == $k.params: $n++;
			$endif
		$endforeach
		$assert $n == (int)($k.params != void) : "MessageParams must hold exactly one member per params type";
	$endforeach
	$foreach $m : MessageParams::members:
		if (msg.method.params == $m.type) msg.params.$m = params{$m.type}(allocator, message)!;
	$endforeach

	return msg;
}
