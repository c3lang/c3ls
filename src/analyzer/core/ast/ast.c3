module analyzer::core::ast;
import analyzer::core, std::collections::list, std::collections::ref;

alias NodeArray = Node*[];
alias NullableNode = Nullable{Node};
alias NullableIdent = Nullable{Ident};
alias NullableGenerics = Nullable{GenericDecl};

<*
 Text of the name, or "" when there is none.
*>
fn String NullableIdent.text(self) => self.get().text ?? "";
fn bool NullableIdent.is(self, String text) => self.text() == text;

<*
 Whether the field holds `node`.
*>
fn bool NullableNode.is(self, Node* node) => (self.get() == node) ?? false;

<*
 Whether the field holds a node whose range contains `loc`.
*>
fn bool NullableNode.contains(self, Location loc) => self.get().range.contains(loc) ?? false;

<*
 The result of a pointer lookup as a Nullable reference, for storing it: null when the lookup found nothing.
 `$Typeof(#lookup!!)` only names the pointer type; it is never evaluated, so it cannot panic.
*>
macro @nullable(#lookup) => ref::nullable(#lookup ?? ($Typeof(#lookup!!))null);

bitstruct NodeFlags : ushort
{
	bool is_inline;
	bool is_static;
	bool is_extern;
	bool has_attributes;
	bool has_error;
	<* Made by the parser, with no source text of its own. *>
	bool is_synthetic;
	<* Its type is being inferred; reaching it again is a cycle. *>
	bool is_resolving;
	<* The type an alias stands for is being chosen; its condition can name the alias itself. *>
	bool is_choosing;
}

struct Node
{
	NodeKind kind;
	Visibility visibility;
	NodeFlags flags;
	Range range;
	<* `id` of the file it was parsed from, 0 when parsed on its own. *>
	uint file_id;
}

<*
 @require self.kind == NodeKind.$eval(@typename_to_constname($Type::name)) : "Invalid kind to cast"
*>
macro Node.as(&self, $Type) => ($Type*)self;

<*
 @require self.kind.has_decl_header() : "Node has no DeclHeader"
*>
macro DeclHeader* Node.header(&self) => (DeclHeader*)self;

<*
 Body of a function or macro declaration; empty for other nodes.
*>
fn NullableNode Node.fn_body(&self)
{
	switch (self.kind)
	{
		case FN_DECL: return self.as(FnDecl).body;
		case MACRO_DECL: return self.as(MacroDecl).body;
		default: return {};
	}
}

<*
 The type a method is declared on; null when `node` is not a method.
*>
fn NullableNode Node.receiver_type(&self)
{
	switch (self.kind)
	{
		case FN_DECL: return self.as(FnDecl).associated_type;
		case MACRO_DECL: return self.as(MacroDecl).associated_type;
		default: return {};
	}
}

struct Ast
{
	uint file_id;
	FixedBlockPool idents;
	Allocator allocator;
	<* Every allocated node; filled only in test builds. *>
	List{Node*} nodes;
	List{Node*} statements;
	List{sz} module_decls;
	List{sz} import_decls;
}

macro Node* Ast.error(&self, Range range)
{
	Node* node = self.alloc_node(Error, range);
	node.flags.has_error = true;
	return node;
}

<*
 Allocates and initializes a strongly typed AST node inside the AST arena.
 Returns a typed pointer to the node.
*>
macro Ast.alloc_node(&self, $Type, Range range)
{
	$Type* node;
	$if $Type::alignment > mem::DEFAULT_MEM_ALIGNMENT:
		node = alloc::new_aligned(self.allocator, $Type)!!;
	$else
		node = alloc::new(self.allocator, $Type);
	$endif

	node.kind = NodeKind.$eval(@typename_to_constname($Type::name));
	node.range = range;
	node.file_id = self.file_id;
	$if env::TESTING:
		self.nodes.push(node);
	$endif

	return node;
}

macro String @typename_to_constname(String $typename) @const
{
	var $name = "";
	$foreach $i, $c : $typename:
		$if $i != 0 &&& $c >= 'A' &&& $c <= 'Z':
			$name +++= "_";
		$endif
		$name +++= @str_upper("" +++ $c);
	$endforeach

	return $name;
}
