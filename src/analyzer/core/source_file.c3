module analyzer::core::source_file;

import analyzer::core::ast;
import analyzer::core::mod;
import analyzer::lexer;
import analyzer::sema;

import std::collections::list;
import std::sort;
import std::io;

uint next_file_id @local = 1;

fn SourceFile* create(AnalyzerContext* context, String buffer, String path, Allocator alloc = null)
{
	SourceFile* source_file = alloc::new(context.allocator, SourceFile);

	source_file.arena.init(context.allocator, 4096);

	source_file.content = buffer.copy(&source_file.arena);
	source_file.path = path.copy(&source_file.arena);

	context.files.set(path, source_file);
	context.current_source_file = source_file;

	source_file.lexer.init(context, source_file.content);
	lexer::tokenize(&source_file.lexer);

	source_file.identifiers.init(&source_file.arena);
	foreach (tok : source_file.lexer.tokens)
	{
		if (tok.kind.is_identifier()) source_file.identifiers.add(tok.value());
	}

	source_file.ast.allocator = &source_file.arena;
	source_file.ast.idents.init_for_type(context.allocator, Ident);
	source_file.ast.nodes.init(&source_file.arena);
	source_file.ast.statements.init(&source_file.arena);
	source_file.ast.module_decls.init(&source_file.arena);
	source_file.ast.import_decls.init(&source_file.arena);
	source_file.id = source_file.ast.file_id = next_file_id++;
	context.files_by_id.push(source_file);

	return source_file;
}

<*
 File whose AST owns `node`, or null.
*>
fn SourceFile*? file_of(AnalyzerContext* context, Node* node)
{
	if (!node) return NOT_FOUND~;
	SourceFile*[] files = context.files_by_id.array_view();
	sz index = sort::binarysearch(files, null, &compare_id, &node.file_id);
	return index < files.len && files[index].contains_node(node) ? files[index] : NOT_FOUND~;
}

fn int compare_id(SourceFile* file, SourceFile* unused, uint* id) @local => file.id < *id ? -1 : file.id > *id ? 1 : 0;

fn bool node_in_file(Node** node, any sf) @local => anycast(sf, SourceFile)!!.contains_node(*node);
fn bool decl_in_file(ModuleDecl** decl, any sf) @local => anycast(sf, SourceFile)!!.contains_node((Node*)*decl);

<*
 Frees the entries of the `name` list of `map` declared in `sf`, and `name` once it has none left.
 @param [&inout] map
 @param [&in] sf
*>
fn void drop_entries_of(Allocator allocator, DeclMap* map, String name, SourceFile* sf) @local
{
	DeclInfo* curr = map.get(name) ?? null;
	DeclInfo* prev;
	while (curr)
	{
		DeclInfo* next = curr.next;
		if (!sf.contains_node(curr.node))
		{
			prev = curr;
		}
		else
		{
			if (prev)
			{
				prev.next = next;
			}
			else
			{
				*map.get_ref(name)!! = next;
			}
			alloc::free(allocator, curr);
		}
		curr = next;
	}
	if (!(map.get(name) ?? null)) (void)map.remove(name);
}

<*
 @param [&in] context
 @param [&in] sf
*>
fn void unregister_source_file(AnalyzerContext* context, SourceFile* sf)
{
	FileState*? state = context.file_states.get_ref(sf.path);
	if (catch state) return;
	foreach (registration : state.registrations) drop_entries_of(context.allocator, registration.map, registration.key, sf);
	foreach (mod : state.modules)
	{
		mod.nodes.remove_using_test(&node_in_file, sf);
		mod.module_decls.remove_using_test(&decl_in_file, sf);
		if (mod.nodes.len() == 0 && mod.module_decls.len() == 0)
		{
			(void)context.modules.remove(mod.name);
			mod::free(context, mod);
		}
	}
	foreach (registration : state.registrations) alloc::free(context.allocator, registration.key.ptr);
	state.registrations.free();
	state.modules.free();
	alloc::free(context.allocator, state.features.ptr);
	(void)context.file_states.remove(sf.path);
}

<*
 Removes `sf` from `context`, and frees it unless another context owns it.
 @param [&inout] context
 @param [&inout] sf
*>
fn void free(AnalyzerContext* context, SourceFile* sf)
{
	bool borrowed;
	if (try state = context.file_states.get_ref(sf.path)) borrowed = state.borrowed;
	unregister_source_file(context, sf);
	(void)context.files.remove(sf.path);
	context.files_by_id.remove_first_item(sf);
	if (borrowed) return;
	sf.lexer.free();
	sf.ast.idents.free();
	sf.arena.free();
	alloc::free(context.allocator, sf);
}