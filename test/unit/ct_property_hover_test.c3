module lsp::ct_property_hover_test;
import lsp, uri;

const String SOURCE = "module t;\nimport std::io;\nstruct Point { int x; int y; } struct Pair { int left, right; char kind; }\nbitstruct Header : short { int mode : 0..3; bool flag : 4; }\nenum Status : int { IDLE, RUNNING, FINISHED }\nstruct Box <Type> { Type value; }\nalias Cb = fn int(int a, double b);\nmacro int mac(int a, $b) => a;\nfn int Point.get_x(&self) => self.x;\nfn void main()\n{\n%s\n}\n";

<*
 The value hover shows on the last property of `expr`, written as `io::printn(<expr>);`, as c3c prints it.
*>
fn String evaluated(String expr)
{
	LspProject proj;
	proj.init(mem);
	defer proj.free();
	String line = string::tformat("\tio::printn(%s);", expr);
	proj.workspace.process_file("/virtual/values.c3", string::tformat(SOURCE, line));
	Uri doc = uri::from_file_path(tmem, "/virtual/values.c3");
	String hover_text = hover::hover(&proj, doc, { 11, line.len - 3 })!!;
	String marker = "Compile-Time Evaluation:\n";
	sz? found = hover_text.index_of(marker);
	if (catch found) return string::tformat("<none: %s>", hover_text);
	String rest = hover_text[found + marker.len..];
	return rest[:rest.index_of_char('\n') ?? rest.len];
}

fn void chained_properties_show_the_value_c3c_gives() @test
{
	String[2][*] cases = {
		{ "$reflect(mac).returns.name", "\"int\"" },
		{ "$reflect(mac).params.len", "2" },
		{ "$reflect(mac).name", "\"mac\"" },
		{ "$reflect(Point.get_x).name", "\"get_x\"" },
		{ "$reflect(Point.y).name", "\"y\"" },
		{ "Point::members.len", "2" },
		{ "Point::members[1].name", "\"y\"" },
		{ "Pair::members.len", "3" },
		{ "Pair::members[1].name", "\"right\"" },
		{ "Cb::params.len", "2" },
		{ "Box{int}::generic_args.len", "1" },
		{ "$reflect(Header.mode).bitoffset", "0" },
		{ "$reflect(Header.mode).bitsize", "4" },
		{ "$reflect(Header.flag).bitsize", "1" },
		{ "Status::len", "3" },
		{ "uint128::max", "340282366920938463463374607431768211455" },
		{ "ichar::min", "-128" },
		{ "double::alignment", "8" },
		{ "any::size", "16" },
		{ "Point::qname", "\"t::Point\"" },
	};
	foreach (entry : cases)
	{
		String got = evaluated(entry[0]);
		assert(got == entry[1], "%s shows %s, c3c gives %s", entry[0], got, entry[1]);
	}
}
