module lsp::unknown_type_argument_test;
import lsp, uri;

// In the macro, `$Typeof(value)` has no known type.
const String SOURCE = "module app;\nstruct Box <Type>\n{\n\tType* item;\n\tType[] all;\n\tType[2] pair;\n}\nfn void Box.put(&self, Type* item) => self.item = item;\nfn Type? Box.get(&self) => *self.item;\ntypedef Handle <Type> = inline Type*;\nalias Pointer <Type> = Type*;\nfn Type take(Type* ptr) <Type> => *ptr;\nfn Type sum(Type[] all) <Type> => all[0];\nalias Callback <Type> = fn Type*(Type* item);\nmacro make($Type, #init) @safemacro\n{\n\t$Type made = #init;\n\treturn made;\n}\nmacro make_from($Type, #init) @safemacro\n{\n\t$Type* source = #init;\n\treturn *source;\n}\nmacro try_all(value)\n{\n\tBox{$Typeof(value)} box;\n\tbox.put(&value);\n\t$Typeof(value)* item = box.item;\n\t$Typeof(value) copied = box.get()!!;\n\tHandle{$Typeof(value)} handle = (Handle{$Typeof(value)})&value;\n\tPointer{$Typeof(value)} pointer = &value;\n\tCallback{$Typeof(value)} callback = null;\n\tbool is_set = handle != null && pointer != null && callback == null;\n\t$Typeof(value) taken = take{$Typeof(value)}(&value);\n\t$Typeof(value) first = sum{$Typeof(value)}(box.pair[..]);\n\t$Typeof(value) made = make($Typeof(value), value);\n\t$Typeof(value) made_first = make_from($Typeof(value), &value);\n\treturn is_set && *item == copied && taken == made && first == made_first;\n}\nfn void main()\n{\n\tbool same = try_all(3);\n}\n";

fn void features_work_everywhere_a_type_argument_is_unknown() @test
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	proj.workspace.process_file("/virtual/app.c3", SOURCE);
	Uri uri = uri::from_file_path(tmem, "/virtual/app.c3");
	bool has_put;
	foreach (line, text : SOURCE.tsplit("\n"))
	{
		for (sz character = 0; character <= text.len; character++) @pool()
		{
			LspPosition pos = { line, character };
			(void)hover::hover(&proj, uri, pos);
			(void)definition::goto_definition(&proj, uri, pos);
			CompletionItem[] items = completion::resolve(&proj, uri, pos) ?? {};
			if (!text[:character].ends_with("\tbox.")) continue;
			foreach (item : items) has_put |= item.label == "put";
		};
	}
	assert(has_put);
}
