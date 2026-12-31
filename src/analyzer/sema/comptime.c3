module analyzer::sema::query;
import analyzer, std::collections::list, std::io;

enum CtKind : char
{
	INTEGER,
	REAL,
	BOOLEAN,
	STRING,
	TYPE,
	TYPEID,
	SYMBOL,
	LIST,
	NAME,
	VALUE,
}

<*
 What `$reflect` reflects, or a member or parameter a compile-time list holds: what it is to reflection,
 its declaration and its type, each null when not known.
*>
struct CtSymbol
{
	Node* decl;
	Type* type;
	ReflectTarget target;
	<* An expression parameter, which stands for any argument. *>
	bool any_argument;
}

enum CtEntry : char
{
	MEMBER,
	PARAM,
	VALUE,
	TYPEID,
}

<*
 A compile-time list: the members of the type `owner`, the parameters of the function or macro `decl` or
 of the function type `owner`, values of the type `owner`, or the generic arguments of `owner`.
*>
struct CtList
{
	CtEntry entry;
	Type* owner;
	Node* decl;
}

<*
 A value known at compile time. A `TYPE` or `TYPEID` without `type` names a type not known before it is
 instantiated; a `NAME` is the value `text` of an enum or constdef; of a `VALUE`, only its type is known.
*>
struct CtValue (Printable)
{
	CtKind kind;
	<* The type a `TYPE` or `TYPEID` names; the type of any other value, null for a literal's default. *>
	Type* type;
	union
	{
		int128 integer;
		double real;
		bool boolean;
		String text;
		CtSymbol symbol;
		CtList list;
	}
}

<*
 `self` as hover shows it: a known number, boolean, string, enum value or type; nothing for anything else.
 An integer of an unsigned type prints unsigned.
*>
fn sz? CtValue.to_format(&self, Formatter* formatter) @dynamic
{
	switch (self.kind)
	{
		case INTEGER:
			bool is_unsigned = self.type && !(PrimitiveType::lookup_field(name, self.type.name).is_signed ?? true);
			if (is_unsigned) return formatter.printf("%s", (uint128)self.integer);
			return formatter.printf("%s", self.integer);
		case BOOLEAN: return formatter.print(self.boolean ? "true" : "false");
		case STRING: return formatter.printf("\"%s\"", self.text);
		case NAME: return formatter.print(self.text);
		case TYPE:
		case TYPEID: return self.type ? formatter.printf("%s", self.type) : 0;
		default: return 0;
	}
}

<*
 @return? NOT_FOUND : "Not a number"
*>
fn double? CtValue.as_real(self) => self.kind == REAL ? self.real : self.kind == INTEGER ? self.integer : NOT_FOUND~;

<*
 @return? NOT_FOUND : "Not an integer"
*>
fn sz? CtValue.as_index(self) => self.kind == INTEGER ? (sz)self.integer : NOT_FOUND~;

<*
 @return? NOT_FOUND : "Not a boolean"
*>
fn bool? CtValue.as_bool(self) => self.kind == BOOLEAN ? self.boolean : NOT_FOUND~;

<*
 The text of a string, with its escapes replaced.
 @return? NOT_FOUND : "Not a string"
*>
fn String? CtValue.as_string(self) => self.kind == STRING ? self.text.tunescape(allow_unquoted: true, lenient: true) ?? NOT_FOUND~ : NOT_FOUND~;

<*
 The type `self` names, as a type or a `typeid`.
 @return? NOT_FOUND
*>
fn Type*? CtValue.named_type(self) => self.kind == TYPE || self.kind == TYPEID ? self.type : NOT_FOUND~;

<*
 The type `self` has as a value. A list of values is a slice of them; a type, a reflected symbol and a
 list of members or parameters have none.
*>
fn Type* CtValue.runtime_type(self, AnalyzerContext* context)
{
	Lookup* lookup = &context.lookup;
	switch (self.kind)
	{
		case INTEGER: return self.type ?: lookup.builtin(INT);
		case BOOLEAN: return lookup.builtin(BOOL);
		case STRING: return self.type ?: lookup.string;
		case TYPEID: return lookup.builtin(TYPEID);
		case REAL:
		case NAME:
		case VALUE: return self.type;
		case LIST:
			switch (self.list.entry)
			{
				case VALUE: return self.list.owner ? lookup.slice_of(self.list.owner) : null;
				case TYPEID: return lookup.slice_of(lookup.builtin(TYPEID));
				default: return null;
			}
		default: return null;
	}
}

<*
 Evaluates compile-time expressions of `sf`: literals, constants, the compile-time parameters of the macro being
 followed, target constants such as `$$C_INT_SIZE`, operators, and calls of macros through their `$switch`, `$if`
 and `return`. Anything else is unknown.
*>
struct CtEvaluator
{
	AnalyzerContext* context;
	SourceFile* sf;
}

<*
 Marks the running evaluation as depending on the compilation target.
*>
fn void CtEvaluator.set_varies(&self)
{
	for (Expansion* each = self.context.expansion; each; each = each.outer)
	{
		if (each.varies) *each.varies = true;
	}
}

<*
 The value of `expr`, written in `sf`, when known at compile time.
 @return? CtEvaluator.value!
*>
fn CtValue? ct_value(AnalyzerContext* context, SourceFile* sf, Node* expr)
{
	CtEvaluator eval = { .context = context, .sf = sf };
	return eval.value(expr);
}

<*
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.value(&self, Node* expr)
{
	if (!expr || expr.kind == ERROR) return NOT_FOUND~;
	switch (expr.kind)
	{
		case LITERAL_EXPR:
			LiteralExpr* lit = expr.as(LiteralExpr);
			switch (lit.literal_kind)
			{
				case INT_LITERAL:  return { .kind = INTEGER, .integer = (int128)lit.integer };
				case BOOL_LITERAL: return { .kind = BOOLEAN, .boolean = lit.boolean };
				case REAL_LITERAL: return { .kind = REAL, .type = self.context.lookup.builtin(lit.number), .real = lit.real };
				case STRING_LITERAL: return { .kind = STRING, .text = lit.string };
				default:           return NOT_FOUND~;
			}
		case GROUP_EXPR:
			return self.value(expr.as(GroupExpr).inner);
		case TYPE_EXPR:
			return { .kind = TYPE, .type = resolve(self.context, self.sf, expr) };
		case CT_REFLECT_EXPR:
			return self.reflected(expr.as(CtReflectExpr).inner_expr);
		case CT_FEATURE_EXPR:
			self.set_varies();
			return { .kind = BOOLEAN, .boolean = any_feature_list_holds(self.context, self.context.features, self.sf, expr.as(CtFeatureExpr).expr_list) };
		case COMPILER_CONST_EXPR:
			self.set_varies();
			return target_constant(self.context.target, BuiltinConstant::lookup_field(name, expr.as(CompilerConstExpr).name.text)!);
		case IDENT_EXPR:
			return self.named(expr.as(IdentExpr));
		case ACCESS_EXPR:
			AccessExpr* acc = expr.as(AccessExpr);
			return self.property(self.value(acc.left)!, acc.member.spelling(), acc.access_kind, expr.range.start);
		case DESIGNATOR_EXPR:
			DesignatorExpr* des = expr.as(DesignatorExpr);
			if (des.designator_kind != INDEX) return NOT_FOUND~;
			CtValue list = self.value((des.path.get() ?? NOT_FOUND~)!)!;
			if (list.kind != LIST) return NOT_FOUND~;
			// An index is the start of a single-element range.
			Node* position = des.data.range.as(RangeExpr).start.get() ?? null;
			return self.entry(list.list, self.value(position).as_index() ?? -1);
		case UNARY_EXPR:
			UnaryExpr* ue   = expr.as(UnaryExpr);
			CtValue operand = self.value(ue.expr)!;
			switch (ue.operator)
			{
				case UNARYOP_NEG:
					if (operand.kind == INTEGER) return { .kind = INTEGER, .integer = -operand.integer };
					if (operand.kind == REAL) return { .kind = REAL, .type = operand.type, .real = -operand.real };
					if (operand.kind == VALUE) return operand;
				case UNARYOP_BITNEG: if (operand.kind == INTEGER) return { .kind = INTEGER, .integer = ~operand.integer };
				case UNARYOP_NOT:    if (operand.kind == BOOLEAN) return { .kind = BOOLEAN, .boolean = !operand.boolean };
				case UNARYOP_PLUS:   if (operand.kind == INTEGER) return operand;
				default:             break;
			}
			return NOT_FOUND~;
		case BINARY_EXPR:
			return self.binary(expr.as(BinaryExpr));
		case TERNARY_EXPR:
			TernaryExpr* te = expr.as(TernaryExpr);
			return self.value(self.value(te.cond).as_bool()! ? te.then_expr : te.else_expr);
		case CALL_EXPR:
			return self.call(expr.as(CallExpr));
		case CT_DEFINED_EXPR:
			bool all = true;
			foreach (each : expr.as(CtDefinedExpr).expr_list) all &= self.is_defined(each)!;
			return { .kind = BOOLEAN, .boolean = all };
		case VAARG_EXPR:
			Expansion* expansion = self.context.expansion;
			VaargExpr* vaarg = expr.as(VaargExpr);
			if (!expansion || expansion.is_partial) return NOT_FOUND~;
			if (!@ok(vaarg.expr.get())) return { .kind = INTEGER, .type = self.context.lookup.builtin(SZ), .integer = expansion.varargs.len() };
			Argument*[] possible = expansion.vaargs(self.context, self.sf, vaarg);
			return possible.len == 1 ? possible[0].known(self.context) : NOT_FOUND~;
		default:
			return NOT_FOUND~;
	}
}

<*
 Whether `expr` in a `$defined` is valid: the names, members and elements it needs exist.
 @return? NOT_FOUND
*>
fn bool? CtEvaluator.is_defined(&self, Node* expr)
{
	if (!expr) return NOT_FOUND~;
	AnalyzerContext* context = self.context;
	switch (expr.kind)
	{
		case GROUP_EXPR:
			return self.is_defined(expr.as(GroupExpr).inner);
		case IDENT_EXPR:
			Ident* ident = expr.as(IdentExpr).ident;
			if (context.expansion)
			{
				if (try argument = context.expansion.argument_named(ident.text)) return context.expansion.is_partial ? NOT_FOUND~ : argument != null;
			}
			Node*? named = resolve_name(context, self.sf, expr, ident.range.start);
			if (catch named) return false;
			// It may not exist on another target.
			if (named.kind.has_decl_header() && has_feat(context, named)) return NOT_FOUND~;
			return true;
		case ACCESS_EXPR:
			AccessExpr* access = expr.as(AccessExpr);
			if (access.left.kind != TYPE_EXPR && !self.is_defined(access.left)!) return false;
			Type* owner = value_type(type_of(context, self.sf, access.left));
			if (access.access_kind != INSTANCE || !is_known(context, owner)) return NOT_FOUND~;
			return @ok(find_member(context, owner, access.member.spelling(), self.sf, expr.range.start));
		case DESIGNATOR_EXPR:
			DesignatorExpr* element = expr.as(DesignatorExpr);
			Node* indexed = (element.path.get() ?? NOT_FOUND~)!;
			if (element.designator_kind != INDEX || !self.is_defined(indexed)!) return element.designator_kind == INDEX ? false : NOT_FOUND~;
			if (!is_known(context, value_type(type_of(context, self.sf, indexed)))) return NOT_FOUND~;
			return type_of(context, self.sf, expr) != null;
		default:
			return NOT_FOUND~;
	}
}

<*
 Whether `type`, or the type it points to, is built in or has a visible declaration.
*>
fn bool is_known(AnalyzerContext* context, Type* type) @local
{
	Type* root = canonical(context, type);
	if (root && root.kind == TYPE_POINTER) root = canonical(context, root.inner);
	return root && root.kind != TYPE_GENERIC_PARAM && (root.kind != TYPE_NAMED || @ok(decl_of(context, root)));
}

<*
 The value of the constant, compile-time variable or compile-time parameter named by `ident`.
 @param [&in] ident
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.named(&self, IdentExpr* ident)
{
	String name = ident.ident.text;
	if (name.starts_with("$") || name.starts_with("#")) return self.variable(name, ident.range.start);
	Location loc = ident.range.start;
	Node* decl;
	if (try path = ident.path_expr.get())
	{
		decl = find_path_symbol(self.context, self.sf, loc, path.as(PathExpr).path.text.strip_suffix("::"), name).decl!;
	}
	else
	{
		decl = find_symbol_in_context(self.context, self.sf, name, loc)!;
	}
	if (decl.kind != VAR_DECL || !decl.as(VarDecl).var_flags.is_const) return NOT_FOUND~;
	Node* init        = (decl.as(VarDecl).init_expr.get() ?? NOT_FOUND~)!;
	// Platform code can declare the constant differently.
	if (has_feat(self.context, decl)) self.set_varies();
	SourceFile* sf = source_file::file_of(self.context, decl)!;
	Expansion* here = self.context.expansion;
	Expansion constant = new_expansion(decl, here ? here.binding : {}, here);
	constant.@follow(self.context) { return ct_value(self.context, sf, init); };
	return NOT_FOUND~;
}

<*
 The value of a compile-time parameter or variable: the argument of the current macro call, or the initial value of a
 variable that is never reassigned.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.variable(&self, String name, Location loc)
{
	if (self.context.expansion)
	{
		if (try argument = self.context.expansion.argument_named(name)) return argument ? argument.known(self.context) : NOT_FOUND~;
	}
	Node* decl = find_local_decl_in_file(self.sf, name, null, self.context, loc)!;
	if (decl.kind != VAR_DECL) return NOT_FOUND~;
	VarDecl* variable = decl.as(VarDecl);
	bool is_param = variable.var_kind >= VAR_PARAM;
	if (try start = variable.init_expr.get() && !is_param && !is_reassigned(self.sf, decl))
	{
		@resolving(decl) { return self.value(start); };
		return NOT_FOUND~;
	}
	// The argument is not known, but it has to be a type.
	Type* declared = resolve_in_place(self.context, variable.type.get() ?? null);
	return is_param && declared && declared.kind == TYPE_TYPEID ? { .kind = TYPEID } : NOT_FOUND~;
}

struct AssignmentSearch @local
{
	String name;
	bool found;
}

fn ChildVisitResult find_assignment(Node* child, Node* parent, void* user_data) @local
{
	AssignmentSearch* search = user_data;
	switch (child.kind)
	{
		case BINARY_EXPR:
			BinaryExpr* assignment = child.as(BinaryExpr);
			search.found |= (assignment.op >= OP_ASSIGN || assignment.op == OP_CT_CONCAT_ASSIGN) && names_param(assignment.left, search.name);
		case UNARY_EXPR:
		case POST_UNARY_EXPR:
			UnaryExpr* step = child.kind == UNARY_EXPR ? child.as(UnaryExpr) : &child.as(PostUnaryExpr).unary;
			search.found |= (step.operator == UNARYOP_INC || step.operator == UNARYOP_DEC) && names_param(step.expr, search.name);
		default:
			break;
	}
	return search.found ? BREAK : RECURSE;
}

<*
 Whether the local `decl` is ever assigned after its declaration.
 @param [&in] decl
*>
fn bool is_reassigned(SourceFile* sf, Node* decl) @local
{
	AssignmentSearch search = { .name = decl.as(VarDecl).name.text() };
	if (try owner = enclosing_top_level(sf, decl.range.start)) cursor::visit(owner, null, { .on_enter = &find_assignment }, &search);
	return search.found;
}

<*
 @param [&in] be
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.binary(&self, BinaryExpr* be)
{
	switch (be.op)
	{
		case OP_AND:
		case OP_CT_AND:
		case OP_OR:
		case OP_CT_OR:
			// `true` decides `||` and `false` decides `&&`, even when the other side is not known.
			bool decisive = be.op == OP_OR || be.op == OP_CT_OR;
			CtValue? left = self.value(be.left);
			if (try left && left.kind == BOOLEAN && left.boolean == decisive) return left;
			CtValue right = self.value(be.right)!;
			if (right.kind != BOOLEAN) return NOT_FOUND~;
			return right.boolean == decisive || @ok(left) ? right : NOT_FOUND~;
		case OP_EQ:
		case OP_NE:
			CtValue left = self.value(be.left)!;
			bool equal = self.equals(left, self.value_beside(be.right, left)!)!;
			return { .kind = BOOLEAN, .boolean = equal == (be.op == OP_EQ) };
		default:
			break;
	}
	CtValue left = self.value(be.left)!;
	CtValue right = self.value(be.right)!;
	if (try left_real = left.as_real() && try right_real = right.as_real() && (left.kind == REAL || right.kind == REAL))
	{
		return compared(be.op, left_real, right_real);
	}
	if (left.kind == STRING && right.kind == STRING && be.op == OP_CT_CONCAT) return { .kind = STRING, .text = left.text.tconcat(right.text) };
	if (left.kind != INTEGER || right.kind != INTEGER) return NOT_FOUND~;
	int128 left_int = left.integer;
	int128 right_int = right.integer;
	switch (be.op)
	{
		case OP_ADD:     return { .kind = INTEGER, .integer = left_int + right_int };
		case OP_SUB:     return { .kind = INTEGER, .integer = left_int - right_int };
		case OP_MULT:    return { .kind = INTEGER, .integer = left_int * right_int };
		case OP_DIV:     if (right_int != 0) return { .kind = INTEGER, .integer = left_int / right_int };
		case OP_MOD:     if (right_int != 0) return { .kind = INTEGER, .integer = left_int % right_int };
		case OP_SHL:     if (right_int >= 0 && right_int < 128) return { .kind = INTEGER, .integer = left_int << right_int };
		case OP_SHR:     if (right_int >= 0 && right_int < 128) return { .kind = INTEGER, .integer = left_int >> right_int };
		case OP_BIT_AND: return { .kind = INTEGER, .integer = left_int & right_int };
		case OP_BIT_OR:  return { .kind = INTEGER, .integer = left_int | right_int };
		case OP_BIT_XOR: return { .kind = INTEGER, .integer = left_int ^ right_int };
		default:         break;
	}
	return compared(be.op, left_int, right_int);
}

<*
 The result of `left op right`, for `<`, `<=`, `>` and `>=`.
 @return? NOT_FOUND
*>
macro CtValue? compared(OperatorKind op, left, right) @local
{
	switch (op)
	{
		case OP_LT: return { .kind = BOOLEAN, .boolean = left < right };
		case OP_LE: return { .kind = BOOLEAN, .boolean = left <= right };
		case OP_GT: return { .kind = BOOLEAN, .boolean = left > right };
		case OP_GE: return { .kind = BOOLEAN, .boolean = left >= right };
		default:    return NOT_FOUND~;
	}
}

<*
 The value of `expr` in a comparison with `other`. When `other` is an enum value, a bare name is looked up in that enum.
 It is taken as is when the enum has no declaration, like `TypeKind` without the standard library.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.value_beside(&self, Node* expr, CtValue other)
{
	if (other.kind == NAME && expr && expr.kind == IDENT_EXPR && !@ok(expr.as(IdentExpr).path_expr.get()))
	{
		String name = expr.as(IdentExpr).ident.text;
		bool is_value = @ok(enum_member(self.context, self.sf, other.type, name, expr.range.start)) || !@ok(decl_of(self.context, other.type));
		if (is_value) return { .kind = NAME, .type = other.type, .text = name };
	}
	return self.value(expr);
}

<*
 What the macro `call` invokes returns. c3c gives a macro a value at compile time when it takes nothing at run time.
 @param [&in] call
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.call(&self, CallExpr* call)
{
	CallTarget target = call_target(self.context, self.sf, call);
	if (!target.decl || target.decl.kind != MACRO_DECL) return NOT_FOUND~;
	foreach (param : target.params)
	{
		if (!param || param.kind != VAR_DECL) return NOT_FOUND~;
		if (param.as(VarDecl).var_kind == VAR_PARAM && !takes_code_list(param)) return NOT_FOUND~;
	}
	Node* body = (target.decl.as(MacroDecl).body.get() ?? NOT_FOUND~)!;
	CtEvaluator inner = { .context = self.context, .sf = source_file::file_of(self.context, target.decl)! };
	Expansion expansion = expansion_of(self.context, self.sf, call, &target, call.range.start);
	// A macro returning nothing has no value.
	expansion.@follow(self.context) { return inner.returned(body) ?? NOT_FOUND~; };
	return NOT_FOUND~;
}

<* A compile-time statement that returns nothing, which leaves the search to the next one. *>
faultdef NO_RETURN;

<*
 The value the compile-time statement `stmt` returns: NO_RETURN when it returns nothing; unknown
 when it cannot be followed at compile time.
 @return? NO_RETURN, NOT_FOUND
*>
fn CtValue? CtEvaluator.returned(&self, Node* stmt)
{
	if (!stmt || stmt.kind == ERROR) return NOT_FOUND~;
	switch (stmt.kind)
	{
		case RETURN_STMT:
			return self.value((stmt.as(ReturnStmt).expr.get() ?? NOT_FOUND~)!);
		case COMPOUND_STMT:
			return self.returned_from(stmt.as(CompoundStmt).statements);
		case CT_IF_STMT:
		case CT_SWITCH_STMT:
			return self.returned_from(branches_of(stmt)[self.branch(stmt)!]);
		case VAR_DECL:
			return stmt.as(VarDecl).name.text().starts_with("$") ? NO_RETURN~ : NOT_FOUND~;
		default:
			return NOT_FOUND~;
	}
}

<*
 @return? NO_RETURN, NOT_FOUND
*>
fn CtValue? CtEvaluator.returned_from(&self, NodeArray stmts)
{
	foreach (stmt : stmts)
	{
		CtValue? value = self.returned(stmt);
		if (catch failure = value)
		{
			if (failure == NO_RETURN) continue;
			return failure~;
		}
		return value;
	}
	return NO_RETURN~;
}

<*
 Which of the `branches_of` the `$if` or `$switch` `stmt` it compiles to: that of the first case the value, `true` when
 there is none, is equal to, of the type it is or a range it is in.
 @param [&in] stmt
 @return? NOT_FOUND
*>
fn sz? CtEvaluator.branch(&self, Node* stmt)
{
	if (stmt.kind == CT_IF_STMT)
	{
		return self.value(stmt.as(CtIfStmt).expr).as_bool()! ? 0 : 1;
	}
	CtSwitchStmt* choice = stmt.as(CtSwitchStmt);
	CtValue subject = { .kind = BOOLEAN, .boolean = true };
	if (try condition = choice.cond.get()) subject = self.value(condition)!;
	foreach (idx, each : choice.cases)
	{
		if (!each || (each.kind != CASE_STMT && each.kind != DEFAULT_STMT)) return NOT_FOUND~;
		if (each.kind == DEFAULT_STMT) return idx;
		CtValue value = self.value_beside(each.as(CaseStmt).expr, subject)!;
		if (try last = each.as(CaseStmt).to_expr.get())
		{
			CtValue end = self.value(last)!;
			if (subject.kind != INTEGER || value.kind != INTEGER || end.kind != INTEGER) return NOT_FOUND~;
			if (subject.integer >= value.integer && subject.integer <= end.integer) return idx;
			continue;
		}
		if (try type = subject.named_type())
		{
			Type* wanted = value.named_type()!;
			if (!type || !wanted) return NOT_FOUND~;
			// A type also matches the case of a type it embeds.
			for (int depth = 0; type && depth < MAX_ALIAS_DEPTH; type = parent_type(self.context, canonical(self.context, type)), depth++)
			{
				if (same_type(self.context, type, wanted)) return idx;
			}
			continue;
		}
		if (self.equals(subject, value)!) return idx;
	}
	return choice.cases.len;
}

<*
 Whether `left == right`.
 @return? NOT_FOUND
*>
fn bool? CtEvaluator.equals(&self, CtValue left, CtValue right)
{
	// A type equals its typeid; one not known equals nothing known.
	if (try left_type = left.named_type())
	{
		Type* right_type = right.named_type()!;
		if (!left_type || !right_type) return NOT_FOUND~;
		return same_type(self.context, left_type, right_type);
	}
	if (left.kind == REAL || right.kind == REAL) return left.as_real()! == right.as_real()!;
	if (left.kind != right.kind) return NOT_FOUND~;
	switch (left.kind)
	{
		case INTEGER: return left.integer == right.integer;
		case BOOLEAN: return left.boolean == right.boolean;
		case NAME:
		case STRING:  return left.text == right.text;
		default:      return NOT_FOUND~;
	}
}

<*
 What `$reflect(reflected)` reflects: a variable, a member through its type or a value, a function, a
 method, a macro or any other expression. c3c reflects no type.
 @param [&in] reflected
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.reflected(&self, Node* reflected)
{
	if (reflected.kind == TYPE_EXPR) return NOT_FOUND~;
	CtSymbol symbol = { .target = EXPRESSION, .type = type_of(self.context, self.sf, reflected) };
	Location last = { reflected.range.end.line, reflected.range.end.column - 1 };
	Node*? decl = reflected.kind == IDENT_EXPR || reflected.kind == ACCESS_EXPR ? resolve_symbol_at(self.context, self.sf, last) : NOT_FOUND~;
	if (catch decl) return { .kind = SYMBOL, .symbol = symbol };
	bool through_type = reflected.kind == ACCESS_EXPR && reflected.as(AccessExpr).left.kind == TYPE_EXPR;
	switch (decl.kind)
	{
		case VAR_DECL:
			VarDecl* variable = decl.as(VarDecl);
			String name = variable.name.get().text ?? "";
			SourceFile* decl_file = source_file::file_of(self.context, decl) ?? self.sf;
			bool enum_value = (enclosing_top_level(decl_file, decl.range.start).kind ?? NodeKind.ERROR) == ENUM_DECL;
			switch
			{
				case variable.var_kind == VAR_PARAM_EXPR: symbol.any_argument = true;
				case enum_value || name.starts_with("$"): symbol.target = EXPRESSION;
				case variable.var_kind == VAR_FIELD: symbol.target = through_type ? MEMBER_OF_TYPE : MEMBER_OF_VALUE;
				case variable.var_kind == VAR_BITFIELD: symbol.target = through_type ? BITFIELD_OF_TYPE : BITFIELD_OF_VALUE;
				case variable.var_kind == VAR_GLOBAL: symbol.target = GLOBAL;
				default: symbol.target = LOCAL;
			}
			if (!symbol.any_argument) symbol.decl = decl;
		case FN_DECL:
			symbol.target = reflected.kind == ACCESS_EXPR && !through_type ? METHOD_OF_VALUE : FUNCTION;
			symbol.decl = decl;
		case MACRO_DECL:
			symbol.target = MACRO;
			symbol.decl = decl;
		default:
			break;
	}
	return { .kind = SYMBOL, .symbol = symbol };
}

<*
 A property a compile-time value has, as completion offers it and hover describes it.
*>
struct CtProperty
{
	String name;
	String type_desc;
	String doc;
	bool takes_arguments;
}

<*
 Appends to `out` the properties of `value` read with `access`: after `::` those of the type it is, and
 after `.` those of the type a `typeid` names but `typeid`, the reflected ones of a symbol, or `len` of a
 list. Returns false for any other value, whose properties are those of its type.
*>
fn bool ct_properties(AnalyzerContext* context, SourceFile* sf, CtValue value, AccessKind access, List{CtProperty}* out)
{
	if ((value.kind == TYPE) != (access == STATIC)) return false;
	switch (value.kind)
	{
		case TYPE:
		case TYPEID:
			List{TypeProperty} props;
			props.tinit();
			type_properties(context, sf, value.type, &props);
			foreach (prop : props)
			{
				if (value.kind == TYPEID && prop == TYPEID) continue;
				out.push({ prop.name, prop.type_desc, prop.doc, prop.type_desc.starts_with("fn") });
			}
		case SYMBOL:
			foreach (prop : ReflectProperty::values)
			{
				if (value.symbol.has(prop)) out.push({ prop.name, prop.type_desc, prop.doc, prop == GET_TAG || prop == HAS_TAG });
			}
		case LIST:
			out.push({ ValueProperty.LEN.name, "sz", ValueProperty.LEN.doc, false });
		default:
			return false;
	}
	return true;
}

<*
 The property `name` of `value`, read with `::` from a type and with `.` from anything else, at `loc`.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.property(&self, CtValue value, String name, AccessKind access, Location loc)
{
	switch (value.kind)
	{
		case TYPE:
			if (access == STATIC) return self.type_property(value.type, TypeProperty::lookup_field(name, name)!, loc);
			enum_member(self.context, self.sf, value.type, name, loc)!;
			return { .kind = NAME, .type = value.type, .text = name };
		case TYPEID:
			TypeProperty prop = TypeProperty::lookup_field(name, name)!;
			if (access != INSTANCE || prop == TYPEID) return NOT_FOUND~;
			return self.type_property(value.type, prop, loc);
		case SYMBOL:
			if (access != INSTANCE) return NOT_FOUND~;
			return self.reflect_property(value.symbol, ReflectProperty::lookup_field(name, name)!);
		case LIST:
			if (access != INSTANCE || name != ValueProperty.LEN.name) return NOT_FOUND~;
			Type* size_type = self.context.lookup.builtin(SZ);
			if (try count = self.list_len(value.list)) return { .kind = INTEGER, .type = size_type, .integer = count };
			return { .kind = VALUE, .type = size_type };
		default:
			return NOT_FOUND~;
	}
}

<*
 The property `prop` of `type`, at `loc`; unknown for one c3c rejects on it, or one taking arguments.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.type_property(&self, Type* type, TypeProperty prop, Location loc)
{
	List{TypeProperty} props;
	props.tinit();
	type_properties(self.context, self.sf, type, &props);
	// `parent` works on every type, but `type_properties` leaves it out where it is always `void`.
	if (prop != PARENT && !props.contains(prop)) return NOT_FOUND~;
	Lookup* lookup = &self.context.lookup;
	Type* flat = canonical(self.context, type);
	switch (prop)
	{
		case TYPEID:
			return { .kind = TYPEID, .type = type };
		case INNER:
			return { .kind = TYPEID, .type = flat ? flat.inner ?: aliased(self.context, flat) : null };
		case RETURNS:
			if (flat && flat.kind == TYPE_POINTER) flat = flat.inner;
			return { .kind = TYPEID, .type = flat && flat.kind == TYPE_FUNCTION ? flat.inner : null };
		case PARENT:
			return { .kind = TYPEID, .type = flat ? parent_type(self.context, flat) ?: lookup.builtin(VOID) : null };
		case PARAM_STRUCT:
			return { .kind = TYPEID };
		case MEMBERS:
			return { .kind = LIST, .list = { .entry = MEMBER, .owner = type } };
		case PARAMS:
			return { .kind = LIST, .list = { .entry = PARAM, .owner = type } };
		case GENERIC_ARGS:
			return { .kind = LIST, .list = { .entry = TYPEID, .owner = type } };
		case VALUES:
			return { .kind = LIST, .list = { .entry = VALUE, .owner = type } };
		case METHODS:
		case NAMES:
		case TAGS:
			return { .kind = LIST, .list = { .entry = VALUE, .owner = lookup.string } };
		case MAX:
		case MIN:
			if (try limit = integer_limit(type, prop == MAX)) return { .kind = INTEGER, .type = type, .integer = limit };
			return { .kind = VALUE, .type = type };
		case NAN:
		case INF:
			return { .kind = VALUE, .type = type };
		case ALIGNMENT:
		case SIZE:
			// Builtin types have their layout for the target.
			char bytes = type && flat == type ? (prop == SIZE ? type.data.builtin.bytesize : type.data.builtin.abi_alignment) : 0;
			if (bytes && type.kind <= TYPE_STRING) return { .kind = INTEGER, .type = lookup.builtin(SZ), .integer = bytes };
			return { .kind = VALUE, .type = lookup.builtin(SZ) };
		case LEN:
			Node* decl = decl_of(self.context, flat, self.sf) ?? null;
			if (decl && decl.kind == ENUM_DECL) return { .kind = INTEGER, .type = lookup.builtin(SZ), .integer = decl.as(EnumDecl).variants.len };
			return { .kind = VALUE, .type = lookup.builtin(SZ) };
		case HAS_EQUALS:
		case IS_ORDERED:
		case IS_SUBSTRUCT:
		case IS_ANONYMOUS:
		case IS_NESTED:
			return { .kind = VALUE, .type = lookup.builtin(BOOL) };
		case NAME:
		case QNAME:
			// A builtin or declared type is named as written, and qualified by its module.
			String text;
			if (flat && !flat.args.len)
			{
				switch (flat.kind)
				{
					case TYPE_NAMED: text = prop == NAME ? flat.name : flat.qname;
					case TYPE_STRING: if (prop == NAME) text = flat.name;
					default: if (flat.kind < TYPE_STRING) text = flat.name;
				}
			}
			if (text.len) return { .kind = STRING, .type = lookup.string, .text = text };
			return { .kind = VALUE, .type = lookup.string };
		case CNAME:
		case GENERIC_QNAME:
			return { .kind = VALUE, .type = lookup.string };
		case KIND:
			Type* kinds = named_type(self.context, self.sf, loc, "TypeKind");
			if (try kind = type_kind_name(self.context, type)) return { .kind = NAME, .type = kinds, .text = kind };
			return { .kind = VALUE, .type = kinds };
		case GET_TAG:
		case HAS_TAG:
		case IS_GENERIC:
		case FROM_ORDINAL:
		case LOOKUP_FIELD:
			return NOT_FOUND~;
	}
}

<*
 The property `prop` of the reflected `symbol`; unknown for one c3c rejects on it, or one taking arguments.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.reflect_property(&self, CtSymbol symbol, ReflectProperty prop)
{
	if (!symbol.has(prop)) return NOT_FOUND~;
	Lookup* lookup = &self.context.lookup;
	switch (prop)
	{
		case TYPE:
			return { .kind = TYPEID, .type = symbol.type };
		case RETURNS:
			if (symbol.decl && symbol.decl.kind == MACRO_DECL)
			{
				return { .kind = TYPEID, .type = resolve_in_place(self.context, symbol.decl.as(MacroDecl).ret_type.get() ?? null) };
			}
			Type* function = symbol.type;
			if (function && function.kind == TYPE_POINTER) function = function.inner;
			return { .kind = TYPEID, .type = function && function.kind == TYPE_FUNCTION ? function.inner : null };
		case PARAM_STRUCT:
			return { .kind = TYPEID };
		case PARAMS:
			return { .kind = LIST, .list = { .entry = PARAM, .owner = symbol.type, .decl = symbol.decl } };
		case MEMBERS:
			return { .kind = LIST, .list = { .entry = MEMBER, .owner = symbol.type } };
		case TAGS:
			return { .kind = LIST, .list = { .entry = VALUE, .owner = lookup.string } };
		case DEFAULT_VALUE:
			return { .kind = VALUE, .type = symbol.type };
		case NAME:
			String name;
			Node* decl = symbol.decl;
			switch (decl ? decl.kind : NodeKind.ERROR)
			{
				case VAR_DECL: name = decl.as(VarDecl).name.get().text ?? "";
				case FN_DECL: name = decl.as(FnDecl).name.get().text ?? "";
				case MACRO_DECL: name = decl.as(MacroDecl).name.get().text ?? "";
				default: break;
			}
			if (name.len) return { .kind = STRING, .type = lookup.string, .text = name };
			return { .kind = VALUE, .type = lookup.string };
		case QNAME:
		case CNAME:
			return { .kind = VALUE, .type = lookup.string };
		case BITOFFSET:
		case BITSIZE:
			// A bitfield's range is `start..end`, or one bit at `start`.
			if (!symbol.decl) return { .kind = VALUE, .type = lookup.builtin(SZ) };
			VarDecl* field = symbol.decl.as(VarDecl);
			Node* start = field.init_expr.get() ?? null;
			Node* end = field.bit_end.get() ?? start;
			if (start && end && start.kind == LITERAL_EXPR && end.kind == LITERAL_EXPR)
			{
				int128 first = (int128)start.as(LiteralExpr).integer;
				int128 bits = prop == BITOFFSET ? first : (int128)end.as(LiteralExpr).integer - first + 1;
				return { .kind = INTEGER, .type = lookup.builtin(SZ), .integer = bits };
			}
			return { .kind = VALUE, .type = lookup.builtin(SZ) };
		case ALIGNMENT:
		case SIZE:
		case OFFSET:
			return { .kind = VALUE, .type = lookup.builtin(SZ) };
		case HAS_EQUALS:
		case IS_ORDERED:
		case IS_ANONYMOUS:
		case IS_NESTED:
			return { .kind = VALUE, .type = lookup.builtin(BOOL) };
		case GET_TAG:
		case HAS_TAG:
			return NOT_FOUND~;
	}
}

<*
 The entry of `list` at `index`, -1 when not known: then its declaration and type are not known either,
 and a parameter of a macro may be an untyped one when any is.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.entry(&self, CtList list, sz index)
{
	switch (list.entry)
	{
		case VALUE:
			return { .kind = VALUE, .type = list.owner };
		case TYPEID:
			Type* instance = list.owner;
			bool known = instance && index >= 0 && index < instance.args.len;
			return { .kind = TYPEID, .type = known ? instance.args[index] : null };
		case MEMBER:
			Node* owner = decl_of(self.context, canonical(self.context, list.owner), self.sf) ?? null;
			bool is_struct = owner && owner.kind == STRUCT_DECL;
			CtSymbol member = { .target = is_struct && owner.as(StructDecl).is_bitstruct ? BITFIELD_OF_TYPE : MEMBER_OF_TYPE };
			List{Node*} members;
			if (is_struct) members = cursor::struct_members(owner.as(StructDecl));
			if (index >= 0 && index < members.len())
			{
				member.decl = members[index];
				member.type = type_of_symbol(self.context, self.sf, member.decl);
			}
			return { .kind = SYMBOL, .symbol = member };
		case PARAM:
			CtSymbol param = { .target = PARAM };
			Node* callable = list.decl;
			if (!callable || (callable.kind != FN_DECL && callable.kind != MACRO_DECL))
			{
				Type* function = canonical(self.context, list.owner);
				if (function && function.kind == TYPE_POINTER) function = function.inner;
				if (function && function.kind == TYPE_FUNCTION && index >= 0 && index < function.args.len) param.type = function.args[index];
				return { .kind = SYMBOL, .symbol = param };
			}
			NodeArray params = callable.kind == FN_DECL ? callable.as(FnDecl).params : callable.as(MacroDecl).params;
			if (index < 0 || index >= params.len)
			{
				if (callable.kind != MACRO_DECL) return { .kind = SYMBOL, .symbol = param };
				foreach (each : params)
				{
					if (!each || each.kind != VAR_DECL || !@ok(each.as(VarDecl).type.get())) param.target = UNTYPED_PARAM;
				}
				return { .kind = SYMBOL, .symbol = param };
			}
			Node* chosen = params[index];
			if (!chosen || chosen.kind != VAR_DECL) return { .kind = SYMBOL, .symbol = param };
			param.decl = chosen;
			Node*? written = chosen.as(VarDecl).type.get();
			if (catch written)
			{
				if (callable.kind == MACRO_DECL) param.target = UNTYPED_PARAM;
				return { .kind = SYMBOL, .symbol = param };
			}
			param.type = resolve_in_place(self.context, written);
			return { .kind = SYMBOL, .symbol = param };
	}
}

<*
 How many entries `list` has, when known.
 @return? NOT_FOUND
*>
fn sz? CtEvaluator.list_len(&self, CtList list)
{
	switch (list.entry)
	{
		case MEMBER:
			Node* owner = decl_of(self.context, canonical(self.context, list.owner), self.sf)!;
			if (owner.kind != STRUCT_DECL) return NOT_FOUND~;
			return cursor::struct_members(owner.as(StructDecl)).len();
		case PARAM:
			if (list.decl && list.decl.kind == FN_DECL) return list.decl.as(FnDecl).params.len;
			if (list.decl && list.decl.kind == MACRO_DECL) return list.decl.as(MacroDecl).params.len;
			Type* function = canonical(self.context, list.owner);
			if (function && function.kind == TYPE_POINTER) function = function.inner;
			if (!function || function.kind != TYPE_FUNCTION) return NOT_FOUND~;
			return function.args.len;
		case TYPEID:
			if (!list.owner) return NOT_FOUND~;
			return list.owner.args.len;
		case VALUE:
			return NOT_FOUND~;
	}
}

<*
 The largest value of the integer type `type`, or its smallest; unknown for any other type. The largest
 `uint128` is held as the `int128` of the same bits.
 @return? NOT_FOUND
*>
fn int128? integer_limit(Type* type, bool largest) @local
{
	if (!type) return NOT_FOUND~;
	PrimitiveType primitive = PrimitiveType::lookup_field(name, type.name)!;
	if (!primitive.is_int() || !type.data.builtin.bytesize) return NOT_FOUND~;
	uint bits = type.data.builtin.bytesize * 8u;
	if (!primitive.is_signed)
	{
		if (!largest) return 0;
		if (bits >= 128) return (int128)~(uint128)0;
		return ((int128)1 << bits) - 1;
	}
	int128 top = (int128)1 << (bits - 1);
	return largest ? top - 1 : -top;
}

<*
 Whether `prop` applies to the reflected `self`: c3c rejects `returns` on a macro without a declared
 return type, and an expression parameter has every property but those only parameters have.
*>
fn bool CtSymbol.has(&self, ReflectProperty prop)
{
	if (self.any_argument)
	{
		foreach (target : prop.targets)
		{
			if (target != PARAM && target != UNTYPED_PARAM) return true;
		}
		return false;
	}
	if (!array::contains(prop.targets, self.target)) return false;
	if (prop == RETURNS && self.target == MACRO) return @ok(self.decl.as(MacroDecl).ret_type.get());
	return true;
}

<*
 Properties a typedef takes from its underlying type, as `max` of `typedef MyInt = int`.
*>
const TypeProperty[*] TYPEDEF_INHERITED = { MAX, MIN, NAN, INF, LEN, MEMBERS, IS_SUBSTRUCT, VALUES, NAMES };

<*
 Appends to `out`, each once, the properties c3c accepts after `type::`, as `TypeProperty` marks them for
 its kind of type. A typedef adds what a value of its underlying type has, such as `max` or `len`; an alias
 is its target. A type not known before it is instantiated has every property, and a name of no type none.
*>
fn void type_properties(AnalyzerContext* context, SourceFile* sf, Type* type, List{TypeProperty}* out, int depth = 0)
{
	// An alias or typedef chain this long is a cycle.
	if (depth > 32) return;
	if (!type)
	{
		out.clear();
		out.push_all(TypeProperty::values[..]);
		return;
	}
	switch (type.kind)
	{
		case TYPE_FUNCTION:
			add_target_properties(FUNCTION, out);
		case TYPE_POINTER:
			// `$Typeof(&f)` of a function `f` is its function pointer type.
			add_target_properties(type.inner && type.inner.kind == TYPE_FUNCTION ? FUNCTION : POINTER, out);
		case TYPE_SLICE:
			add_target_properties(SLICE, out);
		case TYPE_ARRAY:
		case TYPE_VECTOR:
			add_target_properties(ARRAY, out);
		case TYPE_STRING:
			// c3c's builtin typedef of `inline char[]`: a slice has nothing a typedef inherits.
			add_target_properties(TYPEDEF, out);
		case TYPE_NAMED:
			Node* decl = decl_of(context, type, sf) ?? null;
			if (!decl) return;
			decl_properties(context, decl, out, depth);
			if (type.args.len) add_target_properties(GENERIC_INSTANCE, out);
		case TYPE_OPTIONAL:
		case TYPE_GENERIC_PARAM:
		case TYPE_CONSTANT:
			type_properties(context, sf, null, out);
		default:
			PrimitiveType? primitive = PrimitiveType::lookup_field(name, type.name);
			if (catch primitive) return;
			switch
			{
				case primitive == VOID: add_target_properties(VOID, out);
				case primitive == UNTYPEDLIST: add_target_properties(UNTYPED_LIST, out);
				case primitive.is_int(): add_target_properties(INT, out);
				case primitive.is_float(): add_target_properties(FLOAT, out);
				default: add_target_properties(BUILTIN, out);
			}
	}
}

<*
 Appends to `out` the properties `TypeProperty` marks for `target` that it lacks.
*>
fn void add_target_properties(TypeTarget target, List{TypeProperty}* out) @local
{
	foreach (prop : TypeProperty::values)
	{
		if (array::contains(prop.targets, target) && !out.contains(prop)) out.push(prop);
	}
}

<*
 Appends the properties of the type `decl` declares: a struct, enum, interface, typedef or alias.
 @param [&in] decl
*>
fn void decl_properties(AnalyzerContext* context, Node* decl, List{TypeProperty}* out, int depth) @local
{
	switch (decl.kind)
	{
		case STRUCT_DECL:
			StructDecl* sd = decl.as(StructDecl);
			add_target_properties(sd.is_bitstruct ? BITSTRUCT : sd.is_union ? UNION : STRUCT, out);
		case ENUM_DECL:
			EnumDecl* ed = decl.as(EnumDecl);
			add_target_properties(ed.is_constdef ? CONSTDEF : ENUM, out);
			// The lookup names an associated value, which a plain enum has none of.
			if (!ed.assoc_params.len) out.remove_first_item(LOOKUP_FIELD);
		case INTERFACE_DECL:
			add_target_properties(INTERFACE, out);
		case TYPEDEF_DECL:
			add_target_properties(TYPEDEF, out);
			SourceFile* file = source_file::file_of(context, decl) ?? null;
			List{TypeProperty} underlying;
			underlying.tinit();
			type_properties(context, file, resolve_in_place(context, decl.as(TypedefDecl).base_type.get() ?? null), &underlying, depth + 1);
			foreach (prop : underlying)
			{
				if (array::contains(TYPEDEF_INHERITED[..], prop) && !out.contains(prop)) out.push(prop);
			}
		case ALIAS_DECL:
			SourceFile* file = source_file::file_of(context, decl) ?? null;
			type_properties(context, file, resolve_in_place(context, decl.as(AliasDecl).target.get() ?? null), out, depth + 1);
		default:
			break;
	}
}

<*
 The value of `constant` for `target`, when known: the bits of a C type or a pointer.
 @return? NOT_FOUND
*>
fn CtValue? target_constant(Target target, BuiltinConstant constant) @local
{
	bool is_small = target.os == OsType.UNKNOWN && (target.arch == ArchType.MSP430 || target.arch == ArchType.AVR);
	int bits;
	switch (constant)
	{
		case C_SHORT_SIZE:     bits = 16;
		case C_INT_SIZE:       bits = is_small ? 16 : 32;
		case C_LONG_SIZE:      bits = is_small || target.os == OsType.WIN32 ? 32 : arch::ptr_size(target.os, target.arch) * 8;
		case C_LONG_LONG_SIZE: bits = 64;
		case POINTER_SIZE:     bits = arch::ptr_size(target.os, target.arch) * 8;
		default:               break;
	}
	return bits ? { .kind = INTEGER, .integer = bits } : NOT_FOUND~;
}
