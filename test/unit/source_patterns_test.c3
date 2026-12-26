module lsp::source_patterns_test @test;
import lsp, lsp::core, lsp::server, lsp::workspace_fixture, std::io, std::collections;

const String[] SOURCE_FILES = {
	"ws/top.c3",
	"ws/src/main.c3",
	"ws/src/types.c3i",
	"ws/src/sub/deep/inner.c3",
	"ws/src/.hidden/secret.c3",
	"ws/other/other.c3",
	"ws/.claude/worktrees/a/src/main.c3",
};
const String[] FILES_IN_SRC = { "ws/src/main.c3", "ws/src/types.c3i", "ws/src/sub/deep/inner.c3" };
const String[] FILES_IN_ROOT = { "ws/top.c3", "ws/src/main.c3", "ws/src/types.c3i", "ws/src/sub/deep/inner.c3", "ws/other/other.c3" };

macro void @check_sources(String entry, String[] built)
{
	List{FixtureFile} files;
	files.tinit();
	files.push({ "ws/project.json", string::tformat(`{ "sources": [ "%s" ] }`, entry) });
	foreach (idx, path : SOURCE_FILES) files.push({ path, string::tformat("module m%d;\n", idx) });
	workspace_fixture::@in_workspace("c3_ls_source_patterns_test", files.array_view(); Path root)
	{
		LspProject* proj = server::project_manager.projects.get(workspace_fixture::key(root, "ws"))!!;
		foreach (path : SOURCE_FILES)
		{
			String key = workspace_fixture::key(root, path);
			bool expected = array::contains(built, path);
			assert(proj.files.has_key(key) == expected, "%s: loading %s", entry, path);
			assert(proj.builds_file(key) == expected, "%s: building %s", entry, path);
		}
	};
}

fn void recursive_patterns_skip_dot_directories()
{
	@check_sources("src/**", FILES_IN_SRC);
	@check_sources("./src/**", FILES_IN_SRC);
	@check_sources("**", FILES_IN_ROOT);
	@check_sources("./**", FILES_IN_ROOT);
}

fn void directory_names_are_recursive()
{
	@check_sources("src", FILES_IN_SRC);
	@check_sources("src/", FILES_IN_SRC);
	@check_sources(".", FILES_IN_ROOT);
}

fn void single_star_leaves_out_subdirectories()
{
	@check_sources("src/*", { "ws/src/main.c3", "ws/src/types.c3i" });
	@check_sources("*", { "ws/top.c3" });
}

fn void named_paths_may_be_hidden()
{
	@check_sources("src/.hidden/**", { "ws/src/.hidden/secret.c3" });
	@check_sources("src/.hidden/secret.c3", { "ws/src/.hidden/secret.c3" });
}

fn void dotfiles_are_sources_only_on_windows()
{
	workspace_fixture::@in_workspace("c3_ls_source_dotfile_test", {
		{ "ws/project.json", `{ "sources": [ "src/**" ] }` },
		{ "ws/src/.draft.c3", "module draft;\n" },
	}; Path root)
	{
		String key = workspace_fixture::key(root, "ws/src/.draft.c3");
		LspProject* proj = server::project_manager.projects.get(workspace_fixture::key(root, "ws"))!!;
		assert(proj.files.has_key(key) == env::WIN32);
		assert(proj.builds_file(key) == env::WIN32);
	};
}

fn void object_files_in_sources_are_not_loaded()
{
	workspace_fixture::@in_workspace("c3_ls_source_object_test", {
		{ "ws/project.json", `{ "sources": [ "src/**", "native.o" ] }` },
		{ "ws/src/main.c3", "module main;\n" },
		{ "ws/native.o", "not C3" },
	}; Path root)
	{
		LspProject* proj = server::project_manager.projects.get(workspace_fixture::key(root, "ws"))!!;
		assert(!proj.files.has_key(workspace_fixture::key(root, "ws/native.o")));
	};
}

fn void worktree_file_belongs_to_the_worktree_project()
{
	workspace_fixture::@in_workspace("c3_ls_source_worktree_test", {
		{ "ws/project.json", `{ "sources": [ "./**" ] }` },
		{ "ws/src/main.c3", "module main;\nfn void run() {}\n" },
		{ "ws/.claude/worktrees/a/project.json", `{ "sources": [ "./**" ] }` },
		{ "ws/.claude/worktrees/a/src/main.c3", "module main;\nfn void run() {}\n" },
	}; Path root)
	{
		LspProject* outer = workspace_fixture::project_of(root, "ws/src/main.c3");
		LspProject* worktree = workspace_fixture::project_of(root, "ws/.claude/worktrees/a/src/main.c3");
		assert(worktree != outer);
		assert(worktree != &server::project_manager.default_project);
		assert(worktree.files.has_key(workspace_fixture::key(root, "ws/.claude/worktrees/a/src/main.c3")));
		assert(!worktree.files.has_key(workspace_fixture::key(root, "ws/src/main.c3")));
	};
}
