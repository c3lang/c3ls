module analyzer::core;

import std::collections, std::io;
import std::core::mem::allocators;

import analyzer::lexer;
import analyzer::sema::query;

struct SourceFile
{
	DynamicArenaAllocator arena;
	Lexer lexer;
	String path;
	String content;
	Ast ast;
	uint id;
	HashSet{String} identifiers; // Every identifier spelled in `content`.
}

<*
 What one context holds for a file, which several contexts may share.
*>
struct FileState
{
	<* What `registry::register` added the file's declarations to, so unregistering touches only those. *>
	List{Registration} registrations;
	List{Module*} modules;
	<* Features enabled for the file in addition to the context's, such as TESTING in a test file. *>
	String[] features;
	<* Another context parsed the file and owns it. *>
	bool borrowed;
}

<*
 False when `name` is never spelled as an identifier in this file.
*>
fn bool SourceFile.mentions(&self, String name) @inline => self.identifiers.contains(name);

fn bool SourceFile.contains_node(&self, Node* node) @inline
{
	return node && node.file_id == self.id;
}

<*
 -`nodes`: all nodes in this module with order preserved
 -`module_decls`: a index table for fast lookup of all modules/sections in this module
*>
struct Module
{
	String name;
	List{Node*} nodes;
	List{ModuleDecl*} module_decls;
}

<*
 The interned types of a context: builtins by name, named types by qualified name, generic parameters by
 owner and name, constant generic arguments by value. Derived types hang off what they are made of.
*>
struct Lookup
{
	DynamicArenaAllocator arena;
	HashMap{String, Type*} types;
	HashMap{String, Type*} named_types;
	HashMap{String, Type*} param_types;
	HashMap{String, Type*} constant_types;
	<* The builtin `typedef String = inline char[]`. *>
	Type* string;
	Target target;
}

struct AnalyzerContext
{
	HashMap{String, SourceFile*} files;
	List{SourceFile*} files_by_id;
	HashMap{String, Module*} modules;
	<* Keyed by file path, like `files`. *>
	HashMap{String, FileState} file_states;
	Lookup lookup;
	Registry registry;
	Allocator allocator;
	SourceFile* current_source_file;
	Target target;
	<* Features enabled for `target`, which `@feat` conditions are evaluated against. *>
	String[] features;
	<* The macro call or generic instance names are currently resolved in; null outside of any. *>
	Expansion* expansion;
	<* Current nesting of expansions, and how many ran since the outermost one started. *>
	int follow_depth;
	int followed;
	<* Expressions already typed by the running `type_of`; null when none runs. An `expansion` has its own. *>
	List{TypedNode}* typed;
	int error_count;
}

struct ParseContext
{
	AnalyzerContext* context;
	SourceFile* sf;
	Ast* ast;
	Lexer* lexer;
	Allocator allocator;
	Node* contract;
	Token current;
	int pos;
	<* Token position where something was last missing. A node ending there is unfinished. *>
	int open_pos;
	Visibility current_section_visibility;
	<* Generic parameters of the current module section, or its `<.name>`; null when it has neither. *>
	Node* section_generics;
}

struct DeclInfo
{
	DeclInfo* next;
	String mod;
	Node* node;
}

alias DeclMap = HashMap{String, DeclInfo*};

struct ImportInfo
{
	String path;
	Node* node;
}

fn bool ImportInfo.eq(self, ImportInfo other) @operator(==)
{
	return self.path == other.path && self.node == other.node;
}

struct VariableInfo
{
	String name;
	Node* node;
}

struct Registration
{
	DeclMap* map;
	String key;
}

struct Registry
{
	DeclMap types;
	DeclMap functions;
	DeclMap macros;
	DeclMap attrmacros;
	DeclMap methods_by_type;
	<* Methods declared on a vector type, by method name: in generic code a vector's element can be a
	   parameter, which names no type to find them by. *>
	DeclMap vector_methods;
	<* Type aliases by the name of their target; under the empty name, those only evaluation can tell. *>
	DeclMap type_aliases;
	DeclMap features;
	<* Declarations other modules name without their module, by name: types, attributes and `@builtin` ones. *>
	DeclMap unqualified;
}

struct Scope
{
	Scope* parent;
	Range range;
	List{Scope*} children;
	HashMap{String, VariableInfo*} variables;
}

<*
 A resolved type, interned by `Lookup`: two types are equal when their pointers are. A named type is
 identified by its qualified name; its declaration is looked up when needed.
*>
struct Type (Printable)
{
	TypeKind kind;
	<* Builtins and named types: the name written for it, without module. Generic parameters: the
	   parameter. Constant generic arguments: the value as written. *>
	String name;
	<* Named types: `module::Name`, nested ones `module::Outer.inner`. Generic parameters: who declares
	   them, a module or a declaration. *>
	String qname;
	<* Pointer, slice, array, vector, optional: what it is made of. Function: the return type. Instance of
	   a generic type: the generic type itself. Nested struct or union: the type holding it. *>
	Type* inner;
	<* Array and vector length as written; `*` when inferred. *>
	String len;
	<* Instance of a generic type: its arguments. Function: its parameter types. *>
	Type*[] args;
	bool variadic;
	<* A vector with the layout of C's: `int[<4:simd>]`. *>
	bool simd;

	Type* pointer_to;
	Type* slice_of;
	Type* optional_of;
	<* Arrays, vectors, instances and function types built from this one, linked by `next_derived`. *>
	Type* derived;
	Type* next_derived;

	union data
	{
		bitstruct builtin : uint
		{
			char bitsize: 0..7;
			char bytesize: 8..15;
			char abi_alignment: 16..23;
			char pref_alignment: 24..31;
		}
	}
}

fn bool Type.is_float(&self) @inline => self.kind >= TYPE_F16 && self.kind <= TYPE_F64;

struct Target
{
	OsType os;
	ArchType arch;
	TargetLayout layout;
}

struct AlignData
{
	uint align;
	uint pref_align;
}

struct TargetLayout
{
	AlignData[BitSizes::len] integers;
	AlignData[BitSizes::len] floats;
}
