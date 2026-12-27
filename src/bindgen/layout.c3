module lsp::bindgen;
import std, analyzer;

struct TargetType
{
	String c3_name;
	<* A C type with its layout. *>
	String c_name;
	<* Its layout when clang does not have `c_name`. *>
	TypeLayout layout;
}

<* Bytes of the largest vector c3c allows without `--max-vector-size`. *>
const sz MAX_VECTOR_SIZE @local = 512;

<*
 C3 types, each with a C type that has the same layout on every target.
*>
const TargetType[*] TARGET_TYPES = {
	{ "bool", "_Bool", { 1, 1 } },
	{ "char", "char", { 1, 1 } },
	{ "ichar", "char", { 1, 1 } },
	{ "short", "__INT16_TYPE__", { 2, 2 } },
	{ "ushort", "__INT16_TYPE__", { 2, 2 } },
	{ "int", "__INT32_TYPE__", { 4, 4 } },
	{ "uint", "__INT32_TYPE__", { 4, 4 } },
	{ "long", "__INT64_TYPE__", { 8, 8 } },
	{ "ulong", "__INT64_TYPE__", { 8, 8 } },
	{ "int128", "__int128", { 16, 16 } },
	{ "uint128", "__int128", { 16, 16 } },
	{ "float16", "_Float16", { 2, 2 } },
	{ "bfloat", "__bf16", { 2, 2 } },
	{ "float", "float", { 4, 4 } },
	{ "double", "double", { 8, 8 } },
	{ "CLong", "long", { 8, 8 } },
	{ "CULong", "long", { 8, 8 } },
	{ "sz", "__SIZE_TYPE__", { 8, 8 } },
	{ "usz", "__SIZE_TYPE__", { 8, 8 } },
	{ "iptr", "__INTPTR_TYPE__", { 8, 8 } },
	{ "uptr", "__INTPTR_TYPE__", { 8, 8 } },
	{ POINTER_LAYOUT, "void *", { 8, 8 } },
	{ "ZString", "void *", { 8, 8 } },
	{ "CVaList", "void *", { 8, 8 } },
	{ "CVaListData", "__builtin_va_list", { 24, 8 } },
};
const String POINTER_LAYOUT @local = "void*";

const String LAYOUT_PROBE_PREFIX @local = "__c3_layout_";
const String RECORD_DUMP_HEADER @local = "*** Dumping AST Record Layout";

<*
 A member in clang's dump of a record's layout; those of the records it holds follow it, deeper.
*>
struct DumpedMember @local
{
	int depth;
	sz offset;
	<* Bitfields: bits from `offset`. *>
	int first_bit;
	String text;
}

struct RecordDump @local
{
	DumpedMember[] members;
	TypeLayout layout;
}

alias RecordDumps @local = HashMap{String, RecordDump};

<*
 Whether `st` is a known record without members, or with only flexible ones. It has no size, except for MSVC.
 @param [&in] st
*>
fn bool lacks_sized_members(CStruct* st)
{
	foreach (f : st.fields) if (!is_flexible(f.type)) return false;
	return !st.is_opaque;
}

<*
 Whether C3 can declare the record as a bitstruct.
*>
fn bool CStruct.is_bitstruct(&self)
{
	foreach (f : self.fields) if (f.bit_width < 0) return false;
	return !self.is_union && self.fields.len() > 0;
}

<*
 Declares a record holding `member`, and takes its size, which makes clang dump it.
 @param [&inout] out
*>
fn void append_dumped_record(DString* out, String id, String member) @local
{
	out.appendf("struct %s%s { %s; };\n", LAYOUT_PROBE_PREFIX, id, member);
	out.appendf("static char %ssize_%s[sizeof(struct %s%s)];\n", LAYOUT_PROBE_PREFIX, id, LAYOUT_PROBE_PREFIX, id);
}

<*
 Records for clang to dump: one holding each C3 type that depends on the target, each stored type and each record.
 Anonymous members have no name to hold them by, but are in the dump of their record.
*>
fn String build_layout_probe(CTranslationUnit* tu)
{
	DString out;
	out.tinit();
	foreach (i, type : TARGET_TYPES) append_dumped_record(&out, string::tformat("target_%d", i), string::tformat("%s object", type.c_name));
	foreach (stored : tu.stored_types) append_dumped_record(&out, stored.c3_name, string::tformat("%s object", stored.c_name));

	HashSet{String} anonymous;
	anonymous.tinit();
	foreach (&st : tu.structs)
	{
		foreach (f : st.fields) if (f.bit_width < 0 && f.c_name.len == 0) anonymous.add(f.type.name);
	}
	foreach (i, &st : tu.structs)
	{
		if (!st.c_object.len || st.is_opaque || anonymous.contains(st.c3_name)) continue;
		append_dumped_record(&out, string::tformat("%d", i), string::tformat("__typeof__(%s) object", st.c_object));
	}
	return out.str_view();
}

<*
 Clang's text for an unnamed record without what varies between its dumps: the records around it, and whether it is
 `(unnamed at a.h:1:2)` or `(anonymous at a.h:1:2)`.
*>
fn String without_scope(String text) @local
{
	sz? location = text.rindex_of(" at ");
	sz? keyword_len = text.index_of_char(' ');
	if (try location && try keyword_len) return text[:keyword_len].tconcat(text[location..]);
	return text;
}

<*
 Name of a probe record, otherwise the text and members: a macro can put different unnamed records at one location.
*>
fn String dumped_record_key(String text, DumpedMember[] members) @local
{
	if (text.starts_with("struct " +++ LAYOUT_PROBE_PREFIX)) return text["struct ".len..];
	DString key;
	key.tinit();
	key.append(text);
	foreach (member : members) key.appendf("\n%d %d %s", member.offset - members[0].offset, member.first_bit, member.text);
	return key.str_view();
}

<*
 Reads clang's `-fdump-record-layouts` output, whose lines are `offset[:first_bit-last_bit] | text`, with the
 text indented by depth, and `| [sizeof=N, align=N]` at the end of each record.
*>
fn RecordDumps read_record_dumps(String text) @local
{
	RecordDumps dumps;
	dumps.tinit();
	foreach (dump : text.tsplit(RECORD_DUMP_HEADER))
	{
		List{DumpedMember} members;
		members.tinit();
		foreach (line : dump.tsplit("\n"))
		{
			String[] columns = line.tsplit("| ", 2);
			if (columns.len < 2) continue;
			String content = columns[1].trim_right();
			if (content.starts_with("[sizeof="))
			{
				if (members.len() == 0) break;
				DumpedMember[] inner = members.array_view()[1..];
				dumps.set(dumped_record_key(members[0].text, inner), {
					.members = inner,
					.layout = { dumped_number(content, "sizeof=") ?? 0, (uint)(dumped_number(content, " align=") ?? 1) }
				});
				break;
			}
			String[] place = columns[0].trim().tsplit(":", 2);
			String name = content.trim_left();
			members.push({
				.depth = (int)(content.len - name.len),
				.offset = place[0].to_int() ?? 0,
				.first_bit = place.len > 1 ? place[1].tsplit("-")[0].to_int() ?? 0 : 0,
				.text = without_scope(name)
			});
		}
	}
	return dumps;
}

fn int? dumped_number(String text, String label) @local
{
	return leading_number(text[text.index_of(label)! + label.len..]);
}

<*
 Reads the layouts of the types of `build_layout_probe`. A record with bitfields that clang gives no layout for
 becomes opaque.
*>
fn void CTranslationUnit.read_layouts(&self, String text)
{
	RecordDumps dumps = read_record_dumps(text);
	foreach (i, type : TARGET_TYPES)
	{
		if (try dump = dumps.get(string::tformat("%starget_%d", LAYOUT_PROBE_PREFIX, i))) self.type_layouts.set(type.c3_name, dump.layout);
	}
	foreach (stored : self.stored_types)
	{
		if (try dump = dumps.get(LAYOUT_PROBE_PREFIX.tconcat(stored.c3_name))) self.type_layouts.set(stored.c3_name, dump.layout);
	}
	foreach (i, &st : self.structs)
	{
		if (try dump = dumps.get(string::tformat("%s%d", LAYOUT_PROBE_PREFIX, i)))
		{
			// The typedef the record is probed by can set another alignment.
			String record = dump.members[0].text.strip_suffix(" object");
			RecordDump own = dumps.get(dumped_record_key(record, dump.members[1..])) ?? dump;
			self.read_record_layout(&dumps, st, dump.members[1..], dump.members[0].offset, own.layout);
		}
	}
	foreach (&st : self.structs)
	{
		if (st.has_layout) continue;
		foreach (f : st.fields) st.is_opaque |= f.bit_width >= 0;
	}
}

<*
 Reads the offsets of the fields of `st`, which starts at `start` in the dump `members` come from.
 @param [&inout] st
*>
fn void CTranslationUnit.read_record_layout(&self, RecordDumps* dumps, CStruct* st, DumpedMember[] members, sz start, TypeLayout layout)
{
	sz index;
	foreach (i, member : members)
	{
		if (member.depth != members[0].depth) continue;
		if (index == st.fields.len()) return;
		CField* f = st.fields.get_ref(index++);
		f.offset = member.offset - start;
		f.bit_offset = f.offset * 8 + member.first_bit;
		if (f.bit_width >= 0 || f.c_name.len > 0) continue;
		sz end = i + 1;
		while (end < members.len && members[end].depth > member.depth) end++;
		DumpedMember[] inner = members[i + 1..end - 1];
		if (try record = find_struct_by_name(self, f.type.name) && try dump = dumps.get(dumped_record_key(member.text, inner)))
		{
			self.read_record_layout(dumps, record, inner, member.offset, dump.layout);
		}
	}
	if (index != st.fields.len()) return;
	if (lacks_sized_members(st) && layout.size > 0)
	{
		st.fields.clear();
		st.fields.push({ .c3_name = "bytes", .type = self.char_array(layout.size), .bit_width = -1 });
	}
	st.has_layout = true;
	st.layout = layout;
}

fn Type* CTranslationUnit.char_array(&self, sz size)
{
	return self.types.array_of(self.named_type("char"), string::tformat("%d", size));
}

<*
 The layout C3 gives `type`, whose records have the one of C.
 @param [&in] type
*>
fn TypeLayout CTranslationUnit.layout_of(&self, Type* type)
{
	switch (type.kind)
	{
		case TYPE_POINTER:
		case TYPE_FUNCTION:
			return self.type_layouts.get(POINTER_LAYOUT)!!;
		case TYPE_ARRAY:
			TypeLayout element = self.layout_of(type.inner);
			return { element.size * (type.len.to_int() ?? 0), element.alignment };
		case TYPE_VECTOR:
			sz size = self.layout_of(type.inner).size * (type.len.to_int() ?? 0);
			return { size, (uint)size };
		default:
			break;
	}
	if (try known = self.type_layouts.get(type.name)) return known;
	TypeLayout layout = self.declared_layout(type.name);
	self.type_layouts.set(type.name, layout);
	return layout;
}

<*
 Whether `type` is a vector larger than c3c allows by default.
 @param [&in] type
*>
fn bool CTranslationUnit.is_oversized_vector(&self, Type* type)
{
	return type.kind == TYPE_VECTOR && self.layout_of(type).size > MAX_VECTOR_SIZE;
}

fn TypeLayout CTranslationUnit.declared_layout(&self, String c3_name)
{
	foreach (&st : self.structs)
	{
		if (st.c3_name != c3_name) continue;
		return st.has_layout ? st.layout : self.natural_layout(st);
	}
	foreach (&e : self.enums) if (e.c3_name == c3_name) return self.layout_of(e.backing_type);
	foreach (&td : self.typedefs) if (td.c3_name == c3_name) return self.layout_of(td.type);
	unreachable("No layout for %s", c3_name);
}

<*
 The layout C3 gives `st` without attributes.
 @param [&in] st
*>
fn TypeLayout CTranslationUnit.natural_layout(&self, CStruct* st)
{
	sz end;
	sz alignment = 1;
	foreach (f : st.fields)
	{
		TypeLayout field = self.layout_of(f.type);
		alignment = max(alignment, field.alignment);
		end = st.is_union ? max(end, field.size) : mem::aligned_offset(end, field.alignment) + field.size;
	}
	return { mem::aligned_offset(end, alignment), alignment };
}

<*
 Finds the attributes that give every record the layout it has in C.
*>
fn void CTranslationUnit.lay_out_records(&self)
{
	foreach (&st : self.structs)
	{
		if (st.is_opaque || !st.has_layout) continue;
		if (st.is_bitstruct())
		{
			Type* type = self.bitstruct_type(st.layout.size, st.layout.size);
			st.fields[0].bitstruct_type = type;
			st.alignment = self.layout_of(type).alignment != st.layout.alignment ? st.layout.alignment : 0;
			continue;
		}
		self.place_bitstructs(st);
		if (!self.lay_out(st)) self.lay_out(st, is_packed: true);
	}
}

<*
 Finds the `@align`s that `st` needs with or without `@packed`.
 @param [&inout] st
 @return "Whether they can give it its layout in C."
*>
fn bool CTranslationUnit.lay_out(&self, CStruct* st, bool is_packed = false)
{
	st.is_packed = is_packed;
	sz end;
	sz alignment = 1;
	for (sz i = 0; i < st.fields.len(); i++)
	{
		CField* f = st.fields.get_ref(i);
		Type* type = f.bit_width >= 0 ? f.bitstruct_type : f.type;
		if (!type) continue;
		TypeLayout field = self.layout_of(type);
		sz own = is_packed ? 1 : field.alignment;
		if (!st.is_union)
		{
			if (mem::aligned_offset(end, own) > f.offset) return false;
			sz needed = own;
			bool is_natural = field.alignment <= st.layout.alignment && mem::aligned_offset(end, field.alignment) == f.offset;
			if (is_natural && f.offset > end) needed = field.alignment;
			while (mem::aligned_offset(end, needed) < f.offset) needed *= 2;
			f.alignment = needed > own ? needed : 0;
			own = needed;
			end = f.offset + field.size;
		}
		alignment = max(alignment, own);
	}
	st.alignment = st.layout.alignment > alignment ? st.layout.alignment : 0;
	return alignment <= st.layout.alignment;
}

<*
 Gives adjacent bitfields the bitstruct that takes the bytes between the members around them. In a union, each has
 its own.
 @param [&inout] st
*>
fn void CTranslationUnit.place_bitstructs(&self, CStruct* st)
{
	sz end;
	for (sz i = 0; i < st.fields.len(); i++)
	{
		CField* first = st.fields.get_ref(i);
		if (first.bit_width < 0)
		{
			end = first.offset + self.layout_of(first.type).size;
			continue;
		}
		if (st.is_union)
		{
			if (first.c_name.len > 0) first.bitstruct_type = self.bitstruct_type(math::next_power_of_2((first.bit_width + 7) / 8), st.layout.alignment);
			continue;
		}
		CField* last = first;
		while (i + 1 < st.fields.len() && st.fields.get(i + 1).bit_width >= 0) last = st.fields.get_ref(++i);
		first.offset = end;
		sz used_end = max(end, (last.bit_offset + last.bit_width + 7) / 8);
		if (i + 1 < st.fields.len())
		{
			used_end = st.fields.get(i + 1).offset;
		}
		else if (mem::aligned_offset(used_end, st.layout.alignment) != st.layout.size)
		{
			used_end = st.layout.size;
		}
		if (used_end > end) first.bitstruct_type = self.bitstruct_type(used_end - end, st.layout.alignment, end);
	}
}

<*
 Type for a bitstruct of `size` bytes: an integer if one may be aligned to at most `alignment` and is at `offset`,
 otherwise bytes.
*>
fn Type* CTranslationUnit.bitstruct_type(&self, sz size, sz alignment, sz offset = 0)
{
	foreach (name : (String[]) { "char", "ushort", "uint", "ulong" })
	{
		TypeLayout layout = self.type_layouts.get(name)!!;
		if (layout.size == size && offset % layout.alignment == 0 && layout.alignment <= alignment) return self.named_type(name);
	}
	return self.char_array(size);
}
