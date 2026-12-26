module lsp::analysis::call_hierarchy;
import analyzer, lsp, uri, std::collections::list;

struct CallGroup @local
{
	Node* decl;
	List{LspRange} ranges;
}

<*
 Walk collecting calls made inside functions and macros. With `target` set, only calls
 to it are kept, grouped by caller; otherwise every call, grouped by callee.
*>
struct CallWalk @local
{
	AnalyzerContext* context;
	SourceFile* sf;
	Node* target;
	Node* caller;
	List{CallGroup} groups;
}

fn bool is_callable(Node* decl) @local => decl.kind == FN_DECL || decl.kind == MACRO_DECL;

<*
 The function or macro `item` names.
*>
fn Node*? decl_of(LspProject* project, HierarchyItem item) @local
{
	Node* decl = analysis::hierarchy_decl(project, item)!;
	return is_callable(decl) ? decl : NOT_FOUND~;
}

fn ChildVisitResult enter(Node* node, Node* parent, void* data) @local
{
	CallWalk* walk = data;
	if (is_callable(node)) walk.caller = node;
	if (node.kind != CALL_EXPR || !walk.caller) return RECURSE;

	CallExpr* call = node.as(CallExpr);
	CallTarget target = query::call_target(walk.context, walk.sf, call);
	if (!target.decl || !is_callable(target.decl)) return RECURSE;
	List{Node*} callees;
	callees.tinit();
	callees.push(target.decl);
	// The receiver can be several types.
	if (call.callee.kind == ACCESS_EXPR) callees = query::declarations_at(walk.context, walk.sf, target.name.range.start) ?? callees;
	LspRange range = analysis::to_lsp_range(target.name.range);
	if (!walk.target)
	{
		foreach (callee : callees) walk.add(callee, range);
	}
	else if (callees.contains(walk.target))
	{
		walk.add(walk.caller, range);
	}
	return RECURSE;
}

fn void CallWalk.add(&self, Node* decl, LspRange range)
{
	foreach (&group : self.groups)
	{
		if (group.decl != decl) continue;
		group.ranges.push(range);
		return;
	}
	CallGroup group = { .decl = decl };
	group.ranges.tinit();
	group.ranges.push(range);
	self.groups.push(group);
}

fn ChildVisitResult exit(Node* node, Node* parent, void* data) @local
{
	if (is_callable(node)) ((CallWalk*)data).caller = null;
	return CONTINUE;
}

fn HierarchyItem[]? prepare(LspProject* project, Uri uri, LspPosition pos)
{
	SourceFile* sf = project.workspace.get_source_file_by_path(uri.path)!;
	List{HierarchyItem} items;
	items.tinit();
	foreach (decl : query::declarations_at(project.workspace.ctx, sf, analysis::to_location(pos))!)
	{
		if (is_callable(decl)) items.push(analysis::hierarchy_item(project.workspace.ctx, decl)!);
	}
	return items.array_view();
}

fn CallHierarchyIncomingCall[]? incoming(LspProject* project, HierarchyItem item)
{
	Node* target = decl_of(project, item)!;
	AnalyzerContext* context = project.workspace.ctx;
	// A call may name the target through aliases, of it or of each other, declared in
	// files that never spell its name.
	List{String} names;
	names.tinit();
	names.push(item.name);
	for (sz i = 0; i < names.len(); i++)
	{
		String name = names[i];
		context.files.@each(; path, sf)
		{
			if (sf.mentions(name))
			{
				foreach (stmt : sf.ast.statements)
				{
					if (stmt.kind != ALIAS_DECL || query::aliased_declaration(context, stmt) != target) continue;
					if (try alias_name = cursor::decl_name(stmt) && !names.contains(alias_name.text)) names.push(alias_name.text);
				}
			}
		};
	}

	CallWalk walk = { .context = context, .target = target };
	walk.groups.tinit();
	context.files.@each(; path, sf)
	{
		bool mentioned;
		foreach (name : names) mentioned = mentioned || sf.mentions(name);
		if (mentioned)
		{
			walk.sf = sf;
			foreach (stmt : sf.ast.statements) cursor::visit(stmt, null, { &enter, &exit }, &walk);
		}
	};

	List{CallHierarchyIncomingCall} calls;
	calls.tinit();
	foreach (group : walk.groups)
	{
		if (try from = analysis::hierarchy_item(context, group.decl)) calls.push({ from, group.ranges.array_view() });
	}
	return calls.array_view();
}

fn CallHierarchyOutgoingCall[]? outgoing(LspProject* project, HierarchyItem item)
{
	Node* caller = decl_of(project, item)!;
	AnalyzerContext* context = project.workspace.ctx;
	CallWalk walk = { .context = context, .sf = source_file::file_of(context, caller)! };
	walk.groups.tinit();
	cursor::visit(caller, null, { &enter, &exit }, &walk);

	List{CallHierarchyOutgoingCall} calls;
	calls.tinit();
	foreach (group : walk.groups)
	{
		if (try to = analysis::hierarchy_item(context, group.decl)) calls.push({ to, group.ranges.array_view() });
	}
	return calls.array_view();
}
