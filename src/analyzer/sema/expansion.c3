module analyzer::sema::query;
import analyzer, std::collections::list;

<*
 One use of a macro or generic declaration. c3c compiles these again for each set of arguments, so names and types inside
 depend on the use.
*>
struct Expansion
{
	<* The expansion this one is written in, or null. *>
	Expansion* outer;
	Node* decl;
	<* File of `decl`; only set for a macro. *>
	SourceFile* sf;
	GenericBinding binding;
	NodeArray params;
	<* One entry for each of `params`; null when the call gives none. *>
	Argument*[] arguments;
	<* Arguments taken by the `...` of the macro. *>
	List{Argument*} varargs;
	<* The call splats a list of unknown length, so some arguments may be missing here. *>
	bool is_partial;
	<* Expressions already typed under the current `choices`. *>
	List{TypedNode} typed;
	List{Choice} choices;
	<* `$if` and `$switch` statements whose condition is being evaluated. *>
	List{Node*} deciding;
	<* The current `choices` do not compile, or do not contain what is searched for. *>
	bool is_ruled_out;
	<* If not null, set to true when a value depends on the compilation target. *>
	bool* varies;
}

<*
 The branch taken by a `$if` or `$switch`. `count` is the number of branches to try, 1 when the condition is known.
*>
struct Choice
{
	Node* stmt;
	sz branch;
	sz count;
}

<*
 An argument of a macro call. Its names are resolved where the call is written, not inside the macro. Its type and value
 are computed on first use, and count as unknown while that is running.
*>
struct Argument
{
	Node* expr;
	SourceFile* sf;
	Location loc;
	Expansion* written_in;
	<* Never an optional type, see `may_fail`; null when unknown. *>
	Type* type;
	CtValue value;
	bool may_fail;
	bool has_value;
	bool is_typed;
	bool is_evaluated;
}

const sz MAX_WAYS @local = 32;

<* Limits for macros and constants that refer to themselves. Past them the result is unknown. *>
const int MAX_FOLLOW_DEPTH @local = 32;
const int MAX_FOLLOWED @local = 1000;

fn Expansion new_expansion(Node* decl, GenericBinding binding, Expansion* outer = null)
{
	Expansion out = { .outer = outer, .decl = decl, .binding = binding };
	out.varargs.tinit(0);
	out.typed.tinit(0);
	out.choices.tinit(0);
	out.deciding.tinit(0);
	return out;
}

fn Argument* new_argument(SourceFile* sf, Node* expr, Location loc, Expansion* written_in) @local
{
	return alloc::new_aligned(tmem, Argument, { .expr = expr, .sf = sf, .loc = loc, .written_in = written_in })!!;
}

<*
 Matches the arguments of the macro call `call` to the parameters of `target`: by position, by name, or from the defaults.
 @param [&inout] context
 @param [&in] call
 @param [&in] target
*>
fn Expansion expansion_of(AnalyzerContext* context, SourceFile* sf, CallExpr* call, CallTarget* target, Location loc)
{
	Expansion* here = context.expansion;
	Expansion out = new_expansion(target.decl, target.binding, here);
	out.sf = source_file::file_of(context, target.decl) ?? sf;
	out.params = target.params;
	out.arguments = alloc::new_array(tmem, Argument*, target.params.len);

	List{Argument*} given;
	given.tinit(call.args.len + 1);
	if (target.first_param)
	{
		// The receiver was already typed to find the method.
		Argument* receiver = new_argument(sf, call.callee.as(AccessExpr).left, loc, here);
		receiver.type = value_type(target.receiver);
		receiver.may_fail = target.receiver && target.receiver.kind == TYPE_OPTIONAL;
		receiver.is_typed = true;
		given.push(receiver);
	}
	out.is_partial = !@ok(add_arguments(context, sf, call.args, loc, &given));
	foreach (arg : call.args)
	{
		if (!arg || arg.kind != NAMED_ARG_EXPR || !arg.as(NamedArgExpr).name) continue;
		if (try idx = param_named(target.params, arg.as(NamedArgExpr).name.text)) out.arguments[idx] = new_argument(sf, arg.as(NamedArgExpr).value, loc, here);
	}

	sz fixed = target.params.len;
	foreach_r (idx, param : target.params)
	{
		if (param && param.kind == VAR_DECL && param.as(VarDecl).var_flags.is_variadic) fixed = idx;
	}
	foreach (idx, argument : given)
	{
		if (idx < fixed)
		{
			out.arguments[idx] = argument;
		}
		else
		{
			out.varargs.push(argument);
		}
	}
	foreach (idx, param : target.params)
	{
		if (out.is_partial || out.arguments[idx] || !param || param.kind != VAR_DECL) continue;
		if (try value = param.as(VarDecl).init_expr.get()) out.arguments[idx] = new_argument(out.sf, value, value.range.start, null);
	}
	return out;
}

<*
 Adds the positional arguments in `args` to `out`, with splats expanded.
 @param [&inout] context
 @param [&inout] out
 @return? NOT_FOUND : "A splat has an unknown length; only the arguments before it are added"
*>
fn void? add_arguments(AnalyzerContext* context, SourceFile* sf, NodeArray args, Location loc, List{Argument*}* out) @local
{
	Expansion* here = context.expansion;
	foreach (arg : args)
	{
		switch (arg ? arg.kind : NodeKind.ERROR)
		{
			case NAMED_ARG_EXPR:
				break;
			case EVAL_NAMED_ARG_EXPR:
				return NOT_FOUND~;
			case VASPLAT_EXPR:
				if (!here) return NOT_FOUND~;
				out.push_all(here.splatted(context, sf, arg.as(VasplatExpr))!);
			case SPLAT_EXPR:
				Type* splat = flatten(context, value_type(type_of(context, sf, arg.as(SplatExpr).inner, loc)));
				if (!splat || (splat.kind != TYPE_ARRAY && splat.kind != TYPE_VECTOR)) return NOT_FOUND~;
				int count = splat.len.to_int()!;
				for (int idx = 0; idx < count; idx++)
				{
					Argument* element = new_argument(sf, arg, loc, here);
					element.type = splat.inner;
					element.is_typed = element.is_evaluated = true;
					out.push(element);
				}
			default:
				out.push(new_argument(sf, arg, loc, here));
		}
	}
}

<*
 Whether `param` is an unnamed `...`, which takes its arguments unevaluated.
*>
fn bool takes_code_list(Node* param) => param && param.kind == VAR_DECL && param.as(VarDecl).var_flags.is_variadic && !param.as(VarDecl).name.text().len;

<*
 Position of the parameter `name` in `params`.
 @return? NOT_FOUND
*>
fn sz? param_named(NodeArray params, String name)
{
	foreach (idx, param : params)
	{
		if (param && param.kind == VAR_DECL && param.as(VarDecl).name.is(name)) return idx;
	}
	return NOT_FOUND~;
}

<*
 Whether `loc` of `sf` is inside the expanded declaration.
*>
fn bool Expansion.covers(&self, SourceFile* sf, Location loc) => sf && sf.contains_node(self.decl) && self.decl.range.contains(loc);

<*
 The argument for `param`, or null when the call gives none.
 @return? NOT_FOUND : "`param` is not a parameter of this macro"
*>
fn Argument*? Expansion.argument_of(&self, Node* param)
{
	foreach (idx, each : self.params)
	{
		if (each == param) return self.arguments[idx];
	}
	return NOT_FOUND~;
}

<*
 The argument for the parameter `name`, or null when the call gives none.
 @return? NOT_FOUND : "The macro has no such parameter"
*>
fn Argument*? Expansion.argument_named(&self, String name) => self.arguments[param_named(self.params, name)!];

<*
 Types all arguments before the macro body is entered. Sets `may_fail` when an argument passed by value is optional; `#`
 parameters and an unnamed `...` take theirs unevaluated.
 @param [&inout] may_fail
*>
fn void Expansion.type_arguments(&self, AnalyzerContext* context, bool* may_fail)
{
	foreach (idx, argument : self.arguments)
	{
		if (!argument) continue;
		argument.typed(context);
		VarDeclKind kind = self.params[idx].as(VarDecl).var_kind;
		if (kind == VAR_PARAM_CT || kind == VAR_PARAM_CT_TYPE) (void)argument.known(context);
		if (argument.may_fail && kind != VAR_PARAM_EXPR) *may_fail = true;
	}
	bool as_code;
	foreach (param : self.params) as_code |= takes_code_list(param);
	foreach (argument : self.varargs)
	{
		argument.typed(context);
		if (argument.may_fail && !as_code) *may_fail = true;
	}
}

fn Type* Argument.typed(&self, AnalyzerContext* context)
{
	if (self.is_typed || !self.expr) return self.type;
	self.is_typed = true;
	@scope(context.expansion)
	{
		context.expansion = self.written_in;
		@resolving(self.expr) { self.type = operand_type(context, self.sf, self.expr, self.loc, &self.may_fail); };
		// A type used as a value is a `typeid`.
		if (self.expr.kind == TYPE_EXPR) self.type = context.lookup.builtin(TYPEID);
	};
	return self.type;
}

<*
 `type`, the declared type of the parameter. For an open length like `int[*]`, the argument gives the length.
 @param [&inout] context
*>
fn Type* Argument.typed_as(&self, AnalyzerContext* context, Type* type)
{
	Type* given = self.typed(context);
	@scope(context.expansion)
	{
		context.expansion = self.written_in;
		return with_length_of(context, self.sf, type, self.expr, given);
	};
}

<*
 The compile-time value of the argument.
 @return? NOT_FOUND
*>
fn CtValue? Argument.known(&self, AnalyzerContext* context)
{
	if (!self.is_evaluated)
	{
		self.is_evaluated = true;
		@scope(context.expansion)
		{
			context.expansion = self.written_in;
			@resolving(self.expr)
			{
				if (try value = ct_value(context, self.sf, self.expr))
				{
					self.value = value;
					self.has_value = true;
				}
			};
		};
	}
	return self.has_value ? self.value : NOT_FOUND~;
}

<*
 The compile-time value of the index `expr`. With `from_end`, it counts back from `count`.
 @return? NOT_FOUND
*>
fn sz? known_index(AnalyzerContext* context, SourceFile* sf, Node* expr, bool from_end, sz count) @local
{
	sz index = ct_value(context, sf, expr).as_index()!;
	return from_end ? count - index : index;
}

<*
 The arguments `$vaarg[...]` can refer to: a single one when the index is known, otherwise all of them.
*>
fn Argument*[] Expansion.vaargs(&self, AnalyzerContext* context, SourceFile* sf, VaargExpr* vaarg)
{
	if (self.is_partial) return {};
	Argument*[] all = self.varargs.array_view();
	sz? idx = known_index(context, sf, vaarg.expr.get() ?? null, vaarg.start_from_end, all.len);
	if (catch idx) return all;
	return idx >= 0 && idx < all.len ? all[idx:1] : {};
}

<*
 Type of `$vaarg[...]`; null when the index is unknown and the arguments have different types.
 @param [&inout] may_fail
*>
fn Type* Expansion.vaarg_type(&self, AnalyzerContext* context, SourceFile* sf, VaargExpr* vaarg, bool* may_fail)
{
	Argument*[] possible = self.vaargs(context, sf, vaarg);
	if (!possible.len) return null;
	Type* type = possible[0].typed(context);
	foreach (argument : possible)
	{
		if (argument.typed(context) != type || argument.may_fail != possible[0].may_fail) return null;
	}
	*may_fail |= possible[0].may_fail;
	return type;
}

<*
 The arguments passed on by `...$vaarg`, or by a slice of it.
 @return? NOT_FOUND
*>
fn Argument*[]? Expansion.splatted(&self, AnalyzerContext* context, SourceFile* sf, VasplatExpr* splat)
{
	if (self.is_partial) return NOT_FOUND~;
	Argument*[] all = self.varargs.array_view();
	Node*? slice = splat.range_expr.get();
	if (catch slice) return all;
	RangeExpr* range = slice.as(DesignatorExpr).data.range.as(RangeExpr);
	sz start;
	sz end = all.len;
	if (try first = range.start.get()) start = known_index(context, sf, first, range.start_from_end, all.len)!;
	if (try last = range.end.get())
	{
		sz bound = known_index(context, sf, last, range.end_from_end, all.len)!;
		end = range.range_kind == CONST_LEN ? start + bound : bound + 1;
	}
	return start >= 0 && start <= end && end <= all.len ? all[start:end - start] : NOT_FOUND~;
}

<*
 The statements of each branch of a `$if` or `$switch`. An empty case has those of the next one.
 @param [&in] stmt
*>
fn List{NodeArray} branches_of(Node* stmt)
{
	List{NodeArray} out;
	out.tinit();
	if (stmt.kind == CT_IF_STMT)
	{
		out.push(stmt.as(CtIfStmt).then_stmts);
		out.push(stmt.as(CtIfStmt).else_stmts);
		return out;
	}
	NodeArray cases = stmt.as(CtSwitchStmt).cases;
	for (sz idx = 0; idx < cases.len; idx++)
	{
		NodeArray stmts;
		foreach (each : cases[idx..])
		{
			if (stmts.len || !each) continue;
			Node* body = each.kind == CASE_STMT ? each.as(CaseStmt).body : each.kind == DEFAULT_STMT ? each.as(DefaultStmt).body : null;
			if (body && body.kind == COMPOUND_STMT) stmts = body.as(CompoundStmt).statements;
		}
		out.push(stmts);
	}
	if (!cases.len || !cases[^1] || cases[^1].kind != DEFAULT_STMT) out.push({});
	return out;
}

<*
 The statements of the branch taken by a `$if` or `$switch`. When its condition is unknown, `next_way` moves on to the
 next branch.
 @param [&in] stmt
 @return? NOT_FOUND : "The condition is being evaluated"
*>
fn NodeArray? Expansion.taken(&self, AnalyzerContext* context, SourceFile* sf, Node* stmt)
{
	List{NodeArray} branches = branches_of(stmt);
	foreach (choice : self.choices)
	{
		if (choice.stmt == stmt) return branches[choice.branch];
	}
	if (self.deciding.contains(stmt)) return NOT_FOUND~;
	self.deciding.push(stmt);
	CtEvaluator evaluator = { .context = context, .sf = sf };
	sz? known = evaluator.branch(stmt);
	(void)self.deciding.pop();
	// Added last: `next_way` changes the latest choice first, and this one can depend on the others.
	self.choices.push({ stmt, known ?? 0, @ok(known) ? 1 : branches.len() });
	return branches[known ?? 0];
}

<*
 Moves on to the next combination of branches with an unknown condition. Returns false after the last one.
*>
fn bool Expansion.next_way(&self)
{
	while (self.choices.len())
	{
		Choice* last = &self.choices[^1];
		if (last.branch + 1 < last.count)
		{
			last.branch++;
			return true;
		}
		(void)self.choices.pop();
	}
	return false;
}

<*
 Runs `@body` with names resolved inside this expansion. Skips it when expansions are nested too deep, or too many ran.
*>
macro void Expansion.@follow(&self, AnalyzerContext* context; @body)
{
	if (!context.follow_depth) context.followed = 0;
	if (context.follow_depth == MAX_FOLLOW_DEPTH || context.followed == MAX_FOLLOWED) return;
	context.followed++;
	@scope(context.follow_depth)
	{
		context.follow_depth++;
		@scope(context.expansion)
		{
			context.expansion = self;
			@body();
		};
	};
}

<*
 Evaluates `#type` inside this expansion, for every branch an unknown condition could take. Null when the results differ.
*>
macro Type* Expansion.@type_within(&self, AnalyzerContext* context, #type)
{
	Type* agreed;
	self.@follow(context)
	{
		sz ways;
		do
		{
			if (ways++ == MAX_WAYS) return null;
			self.is_ruled_out = false;
			self.typed.clear();
			Type* type = #type;
			if (self.is_ruled_out) continue;
			if (!type || (agreed && type != agreed)) return null;
			agreed = type;
		}
		while (self.next_way());
	};
	return agreed;
}

<*
 `type` with the generic parameters of the current expansion replaced by their arguments.
 @param [&in] context
*>
fn Type* in_use(AnalyzerContext* context, Type* type) => context.expansion ? substitute(context, type, context.expansion.binding) : type;

<*
 Visits the code of a macro body that can run: only the taken branch of a `$if` or `$switch`, and nothing after a jump.
*>
struct ReachedWalk @local
{
	AnalyzerContext* context;
	SourceFile* sf;
	CursorVisitor on_enter;
	void* data;
	<* The code after the current statement never runs. *>
	bool has_jumped;
	<* A `break` was seen, so the code after the enclosing `switch` can run. *>
	bool has_broken;
}

fn void visit_reached(AnalyzerContext* context, SourceFile* sf, Node* body, CursorVisitor on_enter, void* data) @local
{
	ReachedWalk walk = { .context = context, .sf = sf, .on_enter = on_enter, .data = data };
	cursor::visit(body, null, { .on_enter = &enter_reached }, &walk);
}

fn ChildVisitResult enter_reached(Node* child, Node* parent, void* user_data) @local
{
	ReachedWalk* walk = user_data;
	if (walk.has_jumped) return CONTINUE;
	ChildVisitResult result = walk.on_enter(child, parent, walk.data);
	if (result != RECURSE) return result;
	VisitorHooks hooks = { .on_enter = &enter_reached };
	switch (child.kind)
	{
		case CT_IF_STMT:
		case CT_SWITCH_STMT:
			foreach (stmt : walk.context.expansion.taken(walk.context, walk.sf, child) ?? {})
			{
				if (stmt) cursor::visit(stmt, child, hooks, walk);
			}
			return CONTINUE;
		case CT_ERROR_STMT:
			walk.context.expansion.is_ruled_out = true;
			return BREAK;
		case RETURN_STMT:
		case CONTINUE_BREAK_STMT:
		case NEXTCASE_STMT:
			cursor::visit_children(child, hooks, walk);
			walk.has_jumped = true;
			walk.has_broken |= child.kind == CONTINUE_BREAK_STMT;
			return CONTINUE;
		case IF_STMT:
			IfStmt* branch = child.as(IfStmt);
			cursor::visit(branch.condition, child, hooks, walk);
			bool then_jumps = walk.jumps_in(branch.then_body, child);
			bool else_jumps = walk.jumps_in(branch.else_body.get() ?? null, child);
			walk.has_jumped = then_jumps && else_jumps;
			return CONTINUE;
		case SWITCH_STMT:
			SwitchStmt* choice = child.as(SwitchStmt);
			if (try value = choice.cond.get()) cursor::visit(value, child, hooks, walk);
			bool has_default;
			bool all_jump = true;
			foreach (each : choice.cases)
			{
				if (!each) continue;
				bool jumps = walk.jumps_in(each, child);
				// An empty case falls through to the next one.
				bool is_empty = each.kind == CASE_STMT && each.as(CaseStmt).body.kind == COMPOUND_STMT && !each.as(CaseStmt).body.as(CompoundStmt).statements.len;
				all_jump &= jumps || is_empty;
				has_default |= each.kind == DEFAULT_STMT;
			}
			walk.has_jumped = has_default && all_jump && !walk.has_broken;
			return CONTINUE;
		case FOR_STMT:
		case WHILE_STMT:
		case DO_WHILE_STMT:
		case FOREACH_STMT:
		case CT_FOR_STMT:
		case CT_FOREACH_STMT:
		case MACRO_BODY_EXPR:
			cursor::visit_children(child, hooks, walk);
			walk.has_jumped = false;
			return CONTINUE;
		default:
			return RECURSE;
	}
}

<*
 Visits `stmt`, if not null, and returns whether it always ends with a jump.
*>
fn bool ReachedWalk.jumps_in(&self, Node* stmt, Node* parent)
{
	if (stmt) cursor::visit(stmt, parent, { .on_enter = &enter_reached }, self);
	defer self.has_jumped = false;
	return self.has_jumped;
}

<*
 The values returned by a macro, null for a plain `return;`, and whether it uses `!`.
*>
struct ReturnSearch @local
{
	List{Node*} values;
	bool rethrows;
}

fn ChildVisitResult find_return(Node* child, Node* parent, void* user_data) @local
{
	ReturnSearch* search = user_data;
	switch (child.kind)
	{
		case LAMBDA_EXPR:
			return CONTINUE;
		case RETURN_STMT:
			search.values.push(child.as(ReturnStmt).expr.get() ?? null);
		case POST_UNARY_EXPR:
			if (child.as(PostUnaryExpr).operator == UNARYOP_RETHROW) search.rethrows = true;
		default:
			break;
	}
	return RECURSE;
}

<*
 Return type of a macro, inferred from all `return` statements in `body`; null when unknown. It is optional when one of them
 can return a fault.
*>
fn Type* returned_type(AnalyzerContext* context, SourceFile* sf, Node* body) @local
{
	ReturnSearch search;
	search.values.tinit();
	visit_reached(context, sf, body, &find_return, &search);
	Type* returned;
	bool may_fail = search.rethrows;
	foreach (value : search.values)
	{
		Type* type = context.lookup.builtin(VOID);
		if (value)
		{
			type = operand_type(context, sf, value, value.range.start, &may_fail);
			if (value.kind == OPTIONAL_EXPR) continue;
			if (value.kind == TYPE_EXPR) type = context.lookup.builtin(TYPEID);
		}
		returned = returned ? common_type(context, sf, returned, type) : type;
		if (!returned) return null;
	}
	if (!returned) returned = context.lookup.builtin(VOID);
	return may_fail ? context.lookup.optional_of(returned) : returned;
}

<*
 Type of a macro call. Sets `may_fail` when an argument makes it optional.
 @param [&inout] context
 @param [&in] call
 @param [&in] target
 @param [&inout] may_fail
*>
fn Type* macro_type(AnalyzerContext* context, SourceFile* sf, CallExpr* call, CallTarget* target, Location loc, bool* may_fail)
{
	Expansion expansion = expansion_of(context, sf, call, target, loc);
	expansion.type_arguments(context, may_fail);
	Type* declared;
	if (try written = return_type(target.decl)) declared = expansion.@type_within(context, resolve(context, expansion.sf, written));
	bool is_open = declared && value_type(declared).len == "*";
	if (declared && !is_open) return declared;
	Node*? body = target.decl.as(MacroDecl).body.get();
	if (catch body) return declared;
	Type* returned = expansion.@type_within(context, returned_type(context, expansion.sf, body));
	// `int[*]` gets its length from the returned value.
	return is_open && (!returned || value_type(returned).kind != value_type(declared).kind) ? declared : returned;
}

<*
 Finds the first use of an untyped macro parameter that gives it a type: `T x = #init` or `x = #init`.
*>
struct UseSearch @local
{
	String name;
	Node* declared_type;
	Node* assigned_to;
}

fn ChildVisitResult find_use(Node* child, Node* parent, void* user_data) @local
{
	UseSearch* search = user_data;
	if (search.declared_type || search.assigned_to) return BREAK;
	switch (child.kind)
	{
		case VAR_DECL:
			VarDecl* variable = child.as(VarDecl);
			if (names_param(variable.init_expr.get() ?? null, search.name)) search.declared_type = variable.type.get() ?? null;
		case BINARY_EXPR:
			BinaryExpr* assignment = child.as(BinaryExpr);
			if (assignment.op == OP_ASSIGN && names_param(assignment.right, search.name)) search.assigned_to = assignment.left;
		default:
			break;
	}
	return RECURSE;
}

<*
 Type of an untyped macro parameter, taken from its first use in `body`: `$Type` for `*val = #init`, when `val` is a `$Type*`.
*>
fn Type* type_where_used(AnalyzerContext* context, SourceFile* sf, Node* body, String name) @local
{
	UseSearch search = { .name = name };
	visit_reached(context, sf, body, &find_use, &search);
	if (search.declared_type) return resolve(context, sf, search.declared_type);
	if (search.assigned_to) return type_of(context, sf, search.assigned_to, search.assigned_to.range.start);
	context.expansion.is_ruled_out = true;
	return null;
}

<*
 Type of the parameter `param` of `target` in the call `call`. For an untyped `#` parameter, like `#init` of
 `mem::new($Type, #init)`, its use in the macro decides. Null when it takes any type.
 @param [&in] param
*>
fn Type* param_type(AnalyzerContext* context, SourceFile* sf, CallTarget target, CallExpr* call, VarDecl* param)
{
	Node*? written = param.type.get();
	if (!target.decl || target.decl.kind != MACRO_DECL)
	{
		if (catch written) return null;
		return substitute(context, resolve_in_place(context, written), target.binding);
	}
	Expansion expansion = expansion_of(context, sf, call, &target, call.range.start);
	if (try written) return expansion.@type_within(context, resolve(context, expansion.sf, written));
	// Only `#` arguments depend on how the macro uses them.
	if (param.var_kind != VAR_PARAM_EXPR) return null;
	Node*? body = target.decl.as(MacroDecl).body.get();
	if (catch body) return null;
	return expansion.@type_within(context, type_where_used(context, expansion.sf, body, param.name.text()));
}

<*
 Finds the first call to the body parameter `name` in a macro.
*>
struct BodyCallSearch @local
{
	String name;
	CallExpr* call;
}

fn ChildVisitResult find_body_call(Node* child, Node* parent, void* user_data) @local
{
	BodyCallSearch* search = user_data;
	if (search.call) return BREAK;
	if (child.kind == CALL_EXPR && names_param(child.as(CallExpr).callee, search.name)) search.call = child.as(CallExpr);
	return RECURSE;
}

<*
 Type of the argument at `position` that `body` passes to its body parameter `name`.
*>
fn Type* type_passed(AnalyzerContext* context, SourceFile* sf, Node* body, String name, sz position) @local
{
	BodyCallSearch search = { .name = name };
	visit_reached(context, sf, body, &find_body_call, &search);
	if (!search.call) context.expansion.is_ruled_out = true;
	if (!search.call || position >= search.call.args.len || !search.call.args[position]) return null;
	Node* arg = search.call.args[position];
	return type_of(context, sf, arg, arg.range.start);
}

<*
 Type of the parameter `binding` of a trailing body, as declared by the macro, or else taken from the value it passes to
 `@body(...)`.
 @param [&in] body
*>
fn Type* body_binding_type(AnalyzerContext* context, SourceFile* sf, MacroBodyExpr* body, Node* binding)
{
	sz position = array::index_of(body.args, binding) ?? -1;
	if (position < 0) return null;
	List{Node*} chain = ancestors_of(sf, body);
	if (chain.len() < 2 || chain[^2].kind != CALL_EXPR) return null;
	CallExpr* call = chain[^2].as(CallExpr);
	CallTarget target = call_target(context, sf, call);
	if (!target.decl || target.decl.kind != MACRO_DECL) return null;
	MacroDecl* mac = target.decl.as(MacroDecl);
	Node*? params = mac.body_params.get();
	if (catch params) return null;
	BodyParamDecl* bp = params.as(BodyParamDecl);
	if (position >= bp.params.len || !bp.params[position] || bp.params[position].kind != VAR_DECL) return null;

	Expansion expansion = expansion_of(context, sf, call, &target, call.range.start);
	if (try written = bp.params[position].as(VarDecl).type.get()) return expansion.@type_within(context, resolve(context, expansion.sf, written));
	Node*? macro_body = mac.body.get();
	if (catch macro_body) return null;
	return expansion.@type_within(context, type_passed(context, expansion.sf, macro_body, bp.name.text(), position));
}

<*
 The type for `result`; null when it depends on the arguments or the enclosing function.
 @param [&inout] lookup
*>
fn Type* fixed_type(Lookup* lookup, BuiltinResult result)
{
	switch (result)
	{
		case VOID:         return lookup.builtin(VOID);
		case BOOL:         return lookup.builtin(BOOL);
		case ANY:          return lookup.builtin(ANY);
		case INT:          return lookup.builtin(INT);
		case UINT:         return lookup.builtin(UINT);
		case ULONG:        return lookup.builtin(ULONG);
		case DOUBLE:       return lookup.builtin(DOUBLE);
		case SZ:           return lookup.builtin(SZ);
		case UPTR:         return lookup.builtin(UPTR);
		case IPTR:         return lookup.builtin(IPTR);
		case UNTYPED_LIST: return lookup.builtin(UNTYPEDLIST);
		case STRING:       return lookup.string;
		case STRINGS:      return lookup.slice_of(lookup.string);
		case ADDRESS:      return lookup.pointer_to(lookup.builtin(VOID));
		case ADDRESSES:    return lookup.slice_of(lookup.pointer_to(lookup.builtin(VOID)));
		default:           return null;
	}
}

<*
 Type of a call to a `$$` builtin. Sets `may_fail` when an argument is optional.
 @param [&inout] context
 @param [&in] call
 @param [&inout] may_fail
*>
fn Type* builtin_type(AnalyzerContext* context, SourceFile* sf, CallExpr* call, Location loc, bool* may_fail)
{
	Lookup* lookup = &context.lookup;
	List{Argument*} args;
	args.tinit(call.args.len);
	bool is_partial = !@ok(add_arguments(context, sf, call.args, loc, &args));
	foreach (argument : args)
	{
		argument.typed(context);
		*may_fail |= argument.may_fail;
	}
	Builtin? builtin = Builtin::lookup_field(name, call.callee.as(BuiltinExpr).name.text);
	if (catch builtin) return null;
	Type* type = args.len() ? args[0].type : null;
	Type* first = flatten(context, type);
	bool is_vector = first && first.kind == TYPE_VECTOR;
	Type* element = builtin_element(context, first);
	switch (builtin.result)
	{
		case FIRST:  return type;
		case SECOND: return args.len() > 1 ? args[1].type : null;
		case HELD:   return element;
		case STORED:
			if (element && element.kind != TYPE_VOID) return element;
			return element && args.len() > 1 ? args[1].type : null;
		case TRUTH:
			return is_vector ? lookup.vector_of(lookup.builtin(BOOL), first.len) : lookup.builtin(BOOL);
		case PICKED:
		case PICKED_OF_TWO:
			sz lanes = args.len() - (builtin.result == PICKED ? 1 : 2);
			return is_vector && lanes > 0 && !is_partial ? lookup.vector_of(element, len_text(lanes)) : null;
		case GATHERED:
			Type* target = is_vector ? builtin_element(context, element) : null;
			return target ? lookup.vector_of(target, first.len) : null;
		case MASK:
			return lookup.vector_of(lookup.builtin(BOOL), len_text(known_argument(context, &args, 1).as_index())) ?? null;
		case MASK_BITS:
			int? bits = is_vector ? first.len.to_int() : NOT_FOUND~;
			if (catch bits) return null;
			return lookup.builtin(bits <= 8 ? CHAR : bits <= 16 ? USHORT : bits <= 32 ? UINT : bits <= 64 ? ULONG : UINT128);
		case PRODUCT:
			sz? rows = known_argument(context, &args, 2).as_index();
			sz? cols = known_argument(context, &args, 4).as_index();
			return is_vector ? lookup.vector_of(element, len_text(rows * cols)) ?? null : null;
		case UTF16:
		case UTF32:
			String? text = known_argument(context, &args, 0).as_string();
			bool? terminates = args.len() > 1 ? known_argument(context, &args, 1).as_bool() : true;
			Type* unit = lookup.builtin(builtin.result == UTF16 ? USHORT : UINT);
			return lookup.array_of(unit, len_text(conv::utf8_codepoints(text) + (sz)terminates)) ?? null;
		default:
			return fixed_type(lookup, builtin.result);
	}
}

<*
 The compile-time value of `args[idx]`.
 @param [&in] args
 @return? NOT_FOUND
*>
fn CtValue? known_argument(AnalyzerContext* context, List{Argument*}* args, sz idx) @local
{
	return idx < args.len() ? args.get(idx).known(context) : NOT_FOUND~;
}
