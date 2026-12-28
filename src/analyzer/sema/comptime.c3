module analyzer::sema::query;
import analyzer, std::collections::list, std::io;

enum CtKind : char
{
	INTEGER,
	BOOLEAN,
	STRING,
	TYPE,
	TYPEID,
	SYMBOL,
	LIST,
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
 instantiated; of a `VALUE`, only its type is known.
*>
struct CtValue (Printable)
{
	CtKind kind;
	<* The type a `TYPE` or `TYPEID` names; the type of any other value, null for a literal's default. *>
	Type* type;
	union
	{
		int128 integer;
		bool boolean;
		String text;
		CtSymbol symbol;
		CtList list;
	}
}

<*
 `self` as hover shows it: a known number, boolean, string or type; nothing for anything else. An
 integer of an unsigned type prints unsigned.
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
		case TYPE:
		case TYPEID: return self.type ? formatter.printf("%s", self.type) : 0;
		default: return 0;
	}
}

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
 How deep constants and macro calls are evaluated into each other, so that a cycle cannot hang.
*>
const int MAX_CT_DEPTH = 32;

<*
 Evaluates compile-time expressions of `sf`: literals, constants, the `$` parameters `params` of the
 macro being evaluated with their `args`, target constants such as `$$C_INT_SIZE`, operators, and calls
 of macros through their `$switch`, `$if` and `return`. Anything else is unknown.
*>
struct CtEvaluator
{
	AnalyzerContext* context;
	SourceFile* sf;
	NodeArray params;
	CtValue[] args;
	<* Generic arguments of the declaration `sf` writes the expression in. *>
	GenericBinding binding;
	<* Set, if given, when the value depends on the compilation target. *>
	bool* varies;
	int depth;
}

fn void CtEvaluator.set_varies(&self)
{
	if (self.varies) *self.varies = true;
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
	if (!expr || expr.kind == ERROR || self.depth > MAX_CT_DEPTH) return NOT_FOUND~;
	switch (expr.kind)
	{
		case LITERAL_EXPR:
			LiteralExpr* lit = expr.as(LiteralExpr);
			switch (lit.literal_kind)
			{
				case INT_LITERAL:  return { .kind = INTEGER, .integer = (int128)lit.integer };
				case BOOL_LITERAL: return { .kind = BOOLEAN, .boolean = lit.boolean };
				default:           return NOT_FOUND~;
			}
		case GROUP_EXPR:
			return self.value(expr.as(GroupExpr).inner);
		case TYPE_EXPR:
			return { .kind = TYPE, .type = substitute(self.context, resolve(self.context, self.sf, expr), self.binding) };
		case CT_REFLECT_EXPR:
			return self.reflected(expr.as(CtReflectExpr).inner_expr);
		case CT_FEATURE_EXPR:
			self.set_varies();
			return { .kind = BOOLEAN, .boolean = any_feature_list_holds(self.context, self.context.features, self.sf, expr.as(CtFeatureExpr).expr_list) };
		case COMPILER_CONST_EXPR:
			self.set_varies();
			return target_constant(self.context.target, expr.as(CompilerConstExpr).name.text);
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
			int128 index = -1;
			Node* position = des.data.range.as(RangeExpr).start.get() ?? null;
			if (try known = self.value(position) && known.kind == INTEGER) index = known.integer;
			return self.entry(list.list, index);
		case UNARY_EXPR:
			UnaryExpr* ue   = expr.as(UnaryExpr);
			CtValue operand = self.value(ue.expr)!;
			switch (ue.operator)
			{
				case UNARYOP_NEG:    if (operand.kind == INTEGER) return { .kind = INTEGER, .integer = -operand.integer };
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
			CtValue cond    = self.value(te.cond)!;
			if (cond.kind != BOOLEAN) return NOT_FOUND~;
			return self.value(cond.boolean ? te.then_expr : te.else_expr);
		case CALL_EXPR:
			return self.call(expr.as(CallExpr));
		default:
			return NOT_FOUND~;
	}
}

<*
 The value of the constant or `$` parameter `ident` names.
 @param [&in] ident
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.named(&self, IdentExpr* ident)
{
	String name = ident.ident.text;
	if (!@ok(ident.path_expr.get()))
	{
		foreach (idx, param : self.params)
		{
			if (param.as(VarDecl).name.is(name)) return self.args[idx];
		}
		// A compile-time variable has the value it starts with; a `typeid` parameter, some type.
		if (name.starts_with("$"))
		{
			Location last = { ident.range.end.line, ident.range.end.column - 1 };
			Node* decl = resolve_symbol_at(self.context, self.sf, last)!;
			if (decl.kind != VAR_DECL) return NOT_FOUND~;
			if (try init = decl.as(VarDecl).init_expr.get())
			{
				CtEvaluator inner = *self;
				inner.depth++;
				return inner.value(init);
			}
			Type* declared = resolve_in_place(self.context, decl.as(VarDecl).type.get() ?? null);
			if (declared && declared.kind == TYPE_TYPEID) return { .kind = TYPEID };
			return NOT_FOUND~;
		}
	}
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
	CtEvaluator inner = { .context = self.context, .sf = source_file::file_of(self.context, decl)!, .varies = self.varies, .depth = self.depth + 1 };
	return inner.value(init);
}

<*
 @param [&in] be
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.binary(&self, BinaryExpr* be)
{
	CtValue left = self.value(be.left)!;
	// `&&` and `||` are decided by their left side when it can.
	if (left.kind == BOOLEAN && (be.op == OP_AND || be.op == OP_CT_AND) && !left.boolean) return left;
	if (left.kind == BOOLEAN && (be.op == OP_OR || be.op == OP_CT_OR) && left.boolean) return left;
	CtValue right = self.value(be.right)!;
	if (@ok(left.named_type()))
	{
		if (be.op != OP_EQ && be.op != OP_NE) return NOT_FOUND~;
		bool equal = self.binary_values(left, right)!.boolean;
		return { .kind = BOOLEAN, .boolean = be.op == OP_EQ ? equal : !equal };
	}
	if (left.kind != right.kind) return NOT_FOUND~;
	switch (left.kind)
	{
		case BOOLEAN:
			switch (be.op)
			{
				case OP_AND:
				case OP_CT_AND:
				case OP_OR:
				case OP_CT_OR: return right;
				case OP_EQ:    return { .kind = BOOLEAN, .boolean = left.boolean == right.boolean };
				case OP_NE:    return { .kind = BOOLEAN, .boolean = left.boolean != right.boolean };
				default:       return NOT_FOUND~;
			}
		case INTEGER:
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
				case OP_EQ:      return { .kind = BOOLEAN, .boolean = left_int == right_int };
				case OP_NE:      return { .kind = BOOLEAN, .boolean = left_int != right_int };
				case OP_LT:      return { .kind = BOOLEAN, .boolean = left_int < right_int };
				case OP_LE:      return { .kind = BOOLEAN, .boolean = left_int <= right_int };
				case OP_GT:      return { .kind = BOOLEAN, .boolean = left_int > right_int };
				case OP_GE:      return { .kind = BOOLEAN, .boolean = left_int >= right_int };
				default:         break;
			}
			return NOT_FOUND~;
		default:
			return NOT_FOUND~;
	}
}

<*
 What the macro `call` invokes returns, its `$` parameters bound to the call's arguments.
 @param [&in] call
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.call(&self, CallExpr* call)
{
	CallTarget target = call_target(self.context, self.sf, call);
	if (!target.decl || target.decl.kind != MACRO_DECL) return NOT_FOUND~;
	MacroDecl* mac = target.decl.as(MacroDecl);
	if (call.args.len != mac.params.len) return NOT_FOUND~;
	// `CtValue` holds an `int128`, aligned beyond a plain allocation.
	CtValue[] args = alloc::new_array_aligned(tmem, CtValue, mac.params.len);
	foreach (idx, param : mac.params)
	{
		// Only compile-time parameters are known in the body.
		if (!param || param.kind != VAR_DECL || !param.as(VarDecl).name.text().starts_with("$")) return NOT_FOUND~;
		args[idx] = self.value(call.args[idx])!;
	}
	CtEvaluator body = {
		.context = self.context, .sf = source_file::file_of(self.context, target.decl)!, .params = mac.params, .args = args, .varies = self.varies,
		.depth = self.depth + 1
	};
	// A macro returning nothing has no value.
	return body.returned((mac.body.get() ?? NOT_FOUND~)!) ?? NOT_FOUND~;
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
			CtIfStmt* ct_if = stmt.as(CtIfStmt);
			CtValue cond    = self.value(ct_if.expr)!;
			if (cond.kind != BOOLEAN) return NOT_FOUND~;
			return self.returned_from(cond.boolean ? ct_if.then_stmts : ct_if.else_stmts);
		case CT_SWITCH_STMT:
			return self.switched(stmt.as(CtSwitchStmt));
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
 What the `$switch` returns: the body of its first case equal to its value, or of the first true case
 when it has no value; an empty case takes the next body, and `$default` any value.
 @param [&in] sw
 @return? NO_RETURN, NOT_FOUND
*>
fn CtValue? CtEvaluator.switched(&self, CtSwitchStmt* sw)
{
	Node*? cond = sw.cond.get();
	CtValue subject;
	if (try cond) subject = self.value(cond)!;
	bool matched;
	foreach (case_node : sw.cases)
	{
		if (!case_node) return NOT_FOUND~;
		Node* body;
		switch (case_node.kind)
		{
			case CASE_STMT:
				CaseStmt* cs = case_node.as(CaseStmt);
				if (!matched)
				{
					if (@ok(cs.to_expr.get())) return NOT_FOUND~;
					CtValue value = self.value(cs.expr)!;
					if (@ok(cond))
					{
						matched = self.binary_values(subject, value)!.boolean;
					}
					else
					{
						if (value.kind != BOOLEAN) return NOT_FOUND~;
						matched = value.boolean;
					}
				}
				body = cs.body;
			case DEFAULT_STMT:
				matched = true;
				body = case_node.as(DefaultStmt).body;
			default:
				return NOT_FOUND~;
		}
		if (!matched) continue;
		if (body.kind == COMPOUND_STMT && !body.as(CompoundStmt).statements.len) continue;
		return self.returned(body);
	}
	return NO_RETURN~;
}

<*
 Whether `left` equals `right`, as a `$case` compares them.
 @return? NOT_FOUND
*>
fn CtValue? CtEvaluator.binary_values(&self, CtValue left, CtValue right)
{
	// A type equals its typeid; one not known equals nothing known.
	if (try left_type = left.named_type())
	{
		Type* right_type = right.named_type()!;
		if (!left_type || !right_type) return NOT_FOUND~;
		return { .kind = BOOLEAN, .boolean = same_type(self.context, left_type, right_type) };
	}
	if (left.kind != right.kind) return NOT_FOUND~;
	switch (left.kind)
	{
		case INTEGER: return { .kind = BOOLEAN, .boolean = left.integer == right.integer };
		case BOOLEAN: return { .kind = BOOLEAN, .boolean = left.boolean == right.boolean };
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
			if (access != STATIC) return NOT_FOUND~;
			return self.type_property(value.type, TypeProperty::lookup_field(name, name)!, loc);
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
	if (!props.contains(prop)) return NOT_FOUND~;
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
			return { .kind = VALUE, .type = named_type(self.context, self.sf, loc, "TypeKind") };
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
fn CtValue? CtEvaluator.entry(&self, CtList list, int128 index)
{
	switch (list.entry)
	{
		case VALUE:
			return { .kind = VALUE, .type = list.owner };
		case TYPEID:
			Type* instance = list.owner;
			bool known = instance && index >= 0 && index < instance.args.len;
			return { .kind = TYPEID, .type = known ? instance.args[(sz)index] : null };
		case MEMBER:
			Node* owner = decl_of(self.context, canonical(self.context, list.owner), self.sf) ?? null;
			bool is_struct = owner && owner.kind == STRUCT_DECL;
			CtSymbol member = { .target = is_struct && owner.as(StructDecl).is_bitstruct ? BITFIELD_OF_TYPE : MEMBER_OF_TYPE };
			if (is_struct && index >= 0 && index < owner.as(StructDecl).fields.len)
			{
				member.decl = owner.as(StructDecl).fields[(sz)index];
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
				if (function && function.kind == TYPE_FUNCTION && index >= 0 && index < function.args.len) param.type = function.args[(sz)index];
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
			Node* chosen = params[(sz)index];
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
			return owner.as(StructDecl).fields.len;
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
 The value of the target constant `$$name` for `target`, when known.
 @return? NOT_FOUND
*>
fn CtValue? target_constant(Target target, String name) @local
{
	switch (name)
	{
		case "C_SHORT_SIZE":     return { .kind = INTEGER, .integer = c_type_bits(target, SHORT)! };
		case "C_INT_SIZE":       return { .kind = INTEGER, .integer = c_type_bits(target, INT)! };
		case "C_LONG_SIZE":      return { .kind = INTEGER, .integer = c_type_bits(target, LONG)! };
		case "C_LONG_LONG_SIZE": return { .kind = INTEGER, .integer = c_type_bits(target, LONG_LONG)! };
		case "POINTER_SIZE":
			int bits = arch::ptr_size(target.os, target.arch) * 8;
			if (!bits) return NOT_FOUND~;
			return { .kind = INTEGER, .integer = bits };
		default: return NOT_FOUND~;
	}
}

enum CType : char
{
	SHORT,
	INT,
	LONG,
	LONG_LONG,
}

<*
 Bits of the C type `type` on `target`; unknown for a `long` on an unsupported architecture.
 @return? NOT_FOUND
*>
fn int? c_type_bits(Target target, CType type) @local
{
	if (target.os == OsType.UNKNOWN && (target.arch == ArchType.MSP430 || target.arch == ArchType.AVR))
	{
		switch (type)
		{
			case SHORT:
			case INT:       return 16;
			case LONG:      return 32;
			case LONG_LONG: return 64;
		}
	}
	switch (type)
	{
		case SHORT: return 16;
		case INT:   return 32;
		case LONG:
			if (target.os == OsType.WIN32) return 32;
			int bits = arch::ptr_size(target.os, target.arch) * 8;
			return bits ?: NOT_FOUND~;
		case LONG_LONG: return 64;
	}
}