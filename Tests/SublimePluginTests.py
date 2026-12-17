"""Tests for the Sublime Text plugin (Sublime/markdown_reader.py).

Runs outside Sublime Text, with small stand-ins for its `sublime` and
`sublime_plugin` modules, and records the `open` calls instead of making
them. Run with `./build.sh test`.
"""

import importlib.util
import os
import subprocess
import sys
import tempfile
import types

failures = 0


def check(condition, name):
    global failures
    print(("  ok    " if condition else "  FAIL  ") + name)
    if not condition:
        failures += 1


# Stand-ins for Sublime Text's modules.
messages = []
settings = {}
sublime = types.ModuleType("sublime")
sublime.load_settings = lambda name: settings
sublime.error_message = lambda text: messages.append(("error", text))
sublime.status_message = lambda text: messages.append(("status", text))
sublime.set_timeout_async = lambda function, delay=0: function()
sublime_plugin = types.ModuleType("sublime_plugin")


class TextCommand:
    def __init__(self, view):
        self.view = view


class WindowCommand:
    def __init__(self, window=None):
        self.window = window


sublime_plugin.TextCommand = TextCommand
sublime_plugin.WindowCommand = WindowCommand
sys.modules["sublime"] = sublime
sys.modules["sublime_plugin"] = sublime_plugin

spec = importlib.util.spec_from_file_location("markdown_reader", sys.argv[1])
plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugin)

calls = []
subprocess.run = lambda args, **options: calls.append(args)


class View:
    def __init__(self, name, dirty=False, markdown_syntax=True):
        self.name, self.dirty, self.markdown_syntax = name, dirty, markdown_syntax

    def file_name(self):
        return self.name

    def is_dirty(self):
        return self.dirty

    def match_selector(self, point, selector):
        return self.markdown_syntax and selector == "text.html.markdown"


with tempfile.TemporaryDirectory() as folder:
    app = os.path.join(folder, "Markdown Reader.app")
    os.mkdir(app)
    notes, readme, other = (os.path.join(folder, name) for name in ("notes.md", "README.markdown", "data.txt"))
    for path in (notes, readme, other):
        open(path, "w").close()
    settings.update(app_path=app, keep_focus=False)

    # In a file.
    plugin.OpenInMarkdownReaderCommand(View(notes)).run(None)
    check(calls[-1] == ["/usr/bin/open", "-a", app, notes], "the file opens in the app")
    check(messages[-1] == ("status", "Opened in Markdown Reader; it updates whenever you save"), "status says it updates on save")
    plugin.OpenInMarkdownReaderCommand(View(notes, dirty=True)).run(None)
    check("save to update" in messages[-1][1], "unsaved changes: status says to save")
    count = len(calls)
    plugin.OpenInMarkdownReaderCommand(View(None)).run(None)
    check(len(calls) == count and "save the file first" in messages[-1][1], "an untitled buffer is not opened")
    check(not plugin.OpenInMarkdownReaderCommand(View(other, markdown_syntax=False)).is_visible(), "hidden in non-Markdown files")
    check(plugin.OpenInMarkdownReaderCommand(View(readme, markdown_syntax=False)).is_enabled(), "available for .markdown files in any syntax")
    settings["keep_focus"] = True
    plugin.OpenInMarkdownReaderCommand(View(notes)).run(None)
    check(calls[-1][:2] == ["/usr/bin/open", "-g"], "keep_focus opens the app in the background")
    settings["keep_focus"] = False

    # In the sidebar.
    sidebar = plugin.OpenPathsInMarkdownReaderCommand()
    check(sidebar.is_visible(paths=[notes]) and sidebar.is_visible(paths=[folder, other, readme]), "sidebar: shown when a Markdown file is selected")
    check(not sidebar.is_visible(paths=[folder, other]) and not sidebar.is_visible(paths=[]), "sidebar: hidden for folders and other files")
    sidebar.run(paths=[notes, folder, other, readme])
    check(calls[-1] == ["/usr/bin/open", "-a", app, notes, readme], "sidebar: opens all selected Markdown files at once")
    count = len(calls)
    sidebar.run(paths=[os.path.join(folder, "missing.md")])
    check(len(calls) == count, "sidebar: a missing file is not opened")

    # Relative paths become absolute, so a name like "-a.md" cannot be read as an option.
    os.chdir(folder)
    open("-a.md", "w").close()
    sidebar.run(paths=["-a.md"])
    check(calls[-1][-1] == os.path.join(os.path.realpath(folder), "-a.md") or calls[-1][-1] == os.path.join(folder, "-a.md"),
          "paths are passed as absolute paths")

    # A missing app is reported, not run.
    settings["app_path"] = os.path.join(folder, "Missing.app")
    count = len(calls)
    plugin.OpenInMarkdownReaderCommand(View(notes)).run(None)
    check(len(calls) == count and messages[-1][0] == "error", "a missing app is reported")

print("\nAll Sublime Text plugin tests passed." if failures == 0 else "\n{} Sublime Text plugin test(s) FAILED.".format(failures))
sys.exit(1 if failures else 0)
