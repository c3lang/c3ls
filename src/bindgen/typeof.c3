module lsp::bindgen;
import std, analyzer;

const String TYPEOF_PROBE_PREFIX = "__c3_typeof_";

<*
 A declaration whose type has a `typeof`, with those of its parameters.
*>
struct TypeofUse @local
{
	ClangNode* node;
	<* C expression or type that has the type of `node`. *>
	String c_operand;
}

<*
 A `typeof` of an expression as clang spells it, and the type it is.
*>
struct TypeofResult @local
{
	String spelled;
	String type;
}

<*
 Replaces each `typeof` of an expression in the types of `nodes` by one of its type. Clang only spells the expression
 there, but prints the type of a typedef in full.
 @param section : "Probe declarations that the nodes come from, if they are not of the header."
*>
fn void? CTranslationUnit.resolve_typeofs(&self, BindgenOptions options, ClangNode[] nodes, String section = "")
{
	List{TypeofUse} uses;
	uses.tinit();
	collect_typeof_uses(&self.types, nodes, "", &uses);
	if (!uses.len()) return;

	DString probe;
	probe.tinit();
	probe.append(section);
	foreach (i, use : uses) probe.appendf("typedef __typeof__(%s) %s%d;\n", use.c_operand, TYPEOF_PROBE_PREFIX, i);
	foreach (&declaration : probe_declarations(options, probe.str_view(), TYPEOF_PROBE_PREFIX)!)
	{
		if (declaration.isInvalid) continue;
		List{TypeofResult} results;
		results.tinit();
		collect_typeof_results(declaration, &results);
		ClangNode* node = uses[declaration.name[TYPEOF_PROBE_PREFIX.len..].to_int()!].node;
		node.type.resolve_typeofs(results.array_view());
		if (node.kind != "FunctionDecl") continue;
		foreach (&child : node.inner) child.type.resolve_typeofs(results.array_view());
	}
}

<*
 @param c_object : "C expression of an object of the record that `nodes` are in; empty if there is none."
*>
fn void collect_typeof_uses(Lookup* types, ClangNode[] nodes, String c_object, List{TypeofUse}* uses) @local
{
	foreach (i, &node : nodes)
	{
		bool has_typeof = node.type.qualType.contains("typeof");
		switch (node.kind)
		{
			case "RecordDecl":
				String record = "";
				if (node.name.len)
				{
					record = record_c_object(tmem, node, node.name);
				}
				else if (i + 1 < nodes.len)
				{
					record = unnamed_record_c_object(types, &nodes[i + 1], c_object);
				}
				collect_typeof_uses(types, node.inner, record, uses);
			case "FieldDecl":
				if (!has_typeof) continue;
				bool has_object = c_object.len && node.name.len;
				uses.push({ node, has_object ? string::tformat("%s.%s", c_object, node.name) : node.type.qualType });
			case "FunctionDecl":
			case "VarDecl":
			case "TypedefDecl":
				if (has_typeof) uses.push({ node, node.name });
		}
	}
}

<*
 C expression of the unnamed record that comes before `user`, the declaration of what it is for. Empty if there is none.
 @param [&in] user
 @param c_object : "The object that `user` is a member of, if it is one."
*>
fn String unnamed_record_c_object(Lookup* types, ClangNode* user, String c_object) @local
{
	Type* type = read_c_type(types, user.type.qualType);
	switch (user.kind)
	{
		case "FieldDecl":   return element_c_object(tmem, user.name.len && c_object.len ? string::tformat("%s.%s", c_object, user.name) : c_object, type);
		case "VarDecl":     return element_c_object(tmem, user.name, type);
		case "TypedefDecl": return element_c_object(tmem, string::tformat("(*(%s *)0)", user.name), type);
		default:            return "";
	}
}

<*
 Collects every `typeof` of an expression in the type tree below `node`.
 @param [&in] node
*>
fn void collect_typeof_results(ClangNode* node, List{TypeofResult}* results) @local
{
	if (node.kind == "TypeOfExprType" && node.inner.len) results.push({ node.type.qualType, node.inner[^1].type.qualType });
	foreach (&child : node.inner) collect_typeof_results(child, results);
}

<*
 Clang writes `typeof (expression)` but `typeof(type)`, so a replaced one no longer matches.
*>
fn void ClangType.resolve_typeofs(&self, TypeofResult[] results)
{
	foreach (String* text : (String*[]) { &self.qualType, &self.desugaredQualType })
	{
		// Longest first, as `typeof` can be nested.
		for (sz round = 0; round < results.len; round++)
		{
			TypeofResult longest;
			foreach (result : results)
			{
				if (result.spelled.len > longest.spelled.len && text.contains(result.spelled)) longest = result;
			}
			if (!longest.spelled.len) break;
			*text = text.treplace(longest.spelled, string::tformat("typeof(%s)", longest.type));
		}
	}
}
