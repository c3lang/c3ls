module analyzer::sema::lookup;

import analyzer::core;
import analyzer::core::arch;
import analyzer::core::constants;
import std::io;

fn void Lookup.init(&self, Allocator alloc, Target target)
{
	self.arena.init(alloc, 4096);
	self.types.init(&self.arena);
	self.named_types.init(&self.arena);
	self.param_types.init(&self.arena);
	self.constant_types.init(&self.arena);
	self.target = target;

	init_builtin_types(self);
}

fn void Lookup.free(&self) => self.arena.free();

fn void init_builtin_types(Lookup* lookup)
{
	foreach (pt : PrimitiveType::values)
	{
		Type* type = alloc::new(&lookup.arena, Type);
		type.name = pt.name.copy(&lookup.arena);
		type.kind = pt.type_kind;
		lookup.types.set(type.name, type);
		if (pt.kind == COMPILE_TIME) continue;
		char bytes = pt.size ? (char)pt.size : arch::ptr_size(lookup.target.os, lookup.target.arch);
		BitSizes bits = core::int_to_bit_size((sz)bytes * 8);
		type.data.builtin.bitsize = bits.ordinal;
		type.data.builtin.bytesize = bytes;
		AlignData align = pt.kind == FLOAT ? lookup.target.layout.floats[bits.ordinal] : lookup.target.layout.integers[bits.ordinal];
		type.data.builtin.abi_alignment = align.align > 0 ? (char)align.align : bytes;
		type.data.builtin.pref_alignment = align.pref_align > 0 ? (char)align.pref_align : bytes;
	}
	// `String` is a slice: a pointer and a length.
	char ptr = arch::ptr_size(lookup.target.os, lookup.target.arch);
	Type* string = alloc::new(&lookup.arena, Type);
	*string = { .kind = TYPE_STRING, .name = "String" };
	string.data.builtin.bytesize = ptr * 2;
	string.data.builtin.abi_alignment = ptr;
	lookup.types.set(string.name, string);
	lookup.string = string;
}

fn Type*? get_type_by_name(Lookup* lookup, String name)
{
	if (name.len == 0) return NOT_FOUND~;
	return lookup.types.get(name);
}

<*
 The built-in type `pt`.
*>
fn Type* Lookup.builtin(&self, PrimitiveType pt) => self.types.get(pt.name)!!;

<*
 The type declared as `name` whose qualified name is `qname`.
*>
fn Type* Lookup.named(&self, String qname, String name)
{
	if (try found = self.named_types.get(qname)) return found;
	Type* type = alloc::new(&self.arena, Type);
	*type = { .kind = TYPE_NAMED, .name = name.copy(&self.arena), .qname = qname.copy(&self.arena) };
	self.named_types.set(type.qname, type);
	return type;
}

<*
 The struct or union `name` declared inside the named type `outer`.
 @param [&inout] outer
*>
fn Type* Lookup.nested(&self, Type* outer, String name)
{
	Type* type = self.named(string::tformat("%s.%s", outer.qname, name), name);
	type.inner = outer;
	return type;
}

<*
 @param [&inout] element
*>
fn Type* Lookup.pointer_to(&self, Type* element)
{
	if (!element.pointer_to) element.pointer_to = self.make(TYPE_POINTER, element);
	return element.pointer_to;
}

<*
 @param [&inout] element
*>
fn Type* Lookup.slice_of(&self, Type* element)
{
	if (!element.slice_of) element.slice_of = self.make(TYPE_SLICE, element);
	return element.slice_of;
}

<*
 `t?`; an optional type stays as it is.
 @param [&inout] element
*>
fn Type* Lookup.optional_of(&self, Type* element)
{
	if (element.kind == TYPE_OPTIONAL) return element;
	if (!element.optional_of) element.optional_of = self.make(TYPE_OPTIONAL, element);
	return element.optional_of;
}

<*
 @param [&inout] element
*>
fn Type* Lookup.array_of(&self, Type* element, String len) => self.derive(TYPE_ARRAY, element, len, {});

<*
 @param [&inout] element
*>
fn Type* Lookup.vector_of(&self, Type* element, String len, bool simd = false) => self.derive(TYPE_VECTOR, element, len, {}, simd: simd);

<*
 The array or vector `type`, with its length changed to `len`.
 @param [&in] type
*>
fn Type* Lookup.with_len(&self, Type* type, String len) => self.derive(type.kind, type.inner, len, {}, simd: type.simd);

<*
 The instance of the generic type `generic` with `args`.
 @param [&inout] generic
*>
fn Type* Lookup.instance(&self, Type* generic, Type*[] args) => args.len ? self.derive(TYPE_NAMED, generic, "", args) : generic;

<*
 @param [&inout] ret
*>
fn Type* Lookup.function(&self, Type* ret, Type*[] params, bool variadic) => self.derive(TYPE_FUNCTION, ret, "", params, variadic);

<*
 The generic parameter `name` declared by `owner`, a module or a declaration.
*>
fn Type* Lookup.generic_param(&self, String owner, String name)
{
	String key = string::tformat("%s %s", owner, name);
	if (try found = self.param_types.get(key)) return found;
	Type* type = alloc::new(&self.arena, Type);
	*type = { .kind = TYPE_GENERIC_PARAM, .name = name.copy(&self.arena), .qname = owner.copy(&self.arena) };
	self.param_types.set(key, type);
	return type;
}

<*
 The constant `text` passed as a generic argument.
*>
fn Type* Lookup.constant(&self, String text)
{
	if (try found = self.constant_types.get(text)) return found;
	Type* type = alloc::new(&self.arena, Type);
	*type = { .kind = TYPE_CONSTANT, .name = text.copy(&self.arena) };
	self.constant_types.set(type.name, type);
	return type;
}

<*
 @param [&in] inner
*>
fn Type* Lookup.make(&self, TypeKind kind, Type* inner)
{
	Type* type = alloc::new(&self.arena, Type);
	*type = { .kind = kind, .inner = inner };
	return type;
}

<*
 The type of `kind` built from `inner` with `len` and `args`, made once.
 @param [&inout] inner
*>
fn Type* Lookup.derive(&self, TypeKind kind, Type* inner, String len, Type*[] args, bool variadic = false, bool simd = false)
{
	for (Type* t = inner.derived; t; t = t.next_derived)
	{
		if (t.kind == kind && t.len == len && mem::equals(t.args, args) && t.variadic == variadic && t.simd == simd) return t;
	}
	Type* type = self.make(kind, inner);
	type.len = len.copy(&self.arena);
	type.args = alloc::clone_slice(&self.arena, args);
	type.variadic = variadic;
	type.simd = simd;
	if (kind == TYPE_NAMED)
	{
		type.name = inner.name;
		type.qname = inner.qname;
	}
	type.next_derived = inner.derived;
	inner.derived = type;
	return type;
}

<*
 The generic type an instance is made from; any other type itself.
*>
fn Type* Type.generic_base(&self) => self.kind == TYPE_NAMED && self.args.len ? self.inner : self;

<*
 The type `self` is built on, through pointers, optionals, slices, arrays and vectors: `List{int}` for
 `List{int}[]*`.
*>
fn Type* Type.root(&self)
{
	Type* current = self;
	while (current.kind != TYPE_NAMED && current.kind != TYPE_FUNCTION && current.inner) current = current.inner;
	return current;
}

<*
 The type holding a nested struct or union, or null.
*>
fn Type* Type.outer(&self) => self.kind == TYPE_NAMED && !self.args.len ? self.inner : null;

fn sz? Type.to_format(&self, Formatter* formatter) @dynamic
{
	switch (self.kind)
	{
		case TYPE_NAMED:
			sz written;
			if (Type* outer = self.outer()) written += formatter.printf("%s.", outer)!;
			written += formatter.print(self.name)!;
			if (!self.args.len) return written;
			written += formatter.print("{")!;
			foreach (idx, arg : self.args) written += formatter.printf(idx ? ", %s" : "%s", arg)!;
			return written + formatter.print("}")!;
		case TYPE_POINTER: return formatter.printf("%s*", self.inner);
		case TYPE_SLICE: return formatter.printf("%s[]", self.inner);
		case TYPE_ARRAY: return formatter.printf("%s[%s]", self.inner, self.len);
		case TYPE_VECTOR: return formatter.printf("%s[<%s%s>]", self.inner, self.len, self.simd ? ":simd" : "");
		case TYPE_OPTIONAL: return formatter.printf("%s?", self.inner);
		case TYPE_FUNCTION:
			sz written = formatter.printf("fn %s(", self.inner)!;
			foreach (idx, param : self.args) written += formatter.printf(idx ? ", %s" : "%s", param)!;
			if (self.variadic) written += formatter.print(self.args.len ? ", ..." : "...")!;
			return written + formatter.print(")")!;
		default:
			return formatter.print(self.name);
	}
}
