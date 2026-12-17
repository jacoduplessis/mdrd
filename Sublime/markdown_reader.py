"""Preview Markdown files in Markdown Reader.

The preview is the app's own window, which reloads whenever the file is
saved. This plugin only asks macOS to open files in the app; it never reads
or sends their contents.

- In a Markdown file: Cmd-Shift-M, the Command Palette or the context menu.
- In the sidebar: right-click one or more Markdown files.
"""

import os
import subprocess

import sublime
import sublime_plugin

SETTINGS = "Markdown Reader.sublime-settings"
EXTENSIONS = {".md", ".markdown", ".mdown", ".mkd", ".mkdn"}


def is_markdown_view(view):
    name = view.file_name() or ""
    return view.match_selector(0, "text.html.markdown") or os.path.splitext(name)[1].lower() in EXTENSIONS


def markdown_files(paths):
    """The selected paths that are Markdown files (folders are skipped)."""
    return [path for path in paths or []
            if os.path.splitext(path)[1].lower() in EXTENSIONS and os.path.isfile(path)]


def open_in_app(paths, message):
    settings = sublime.load_settings(SETTINGS)
    app = os.path.expanduser(settings.get("app_path", "~/Applications/Markdown Reader.app"))
    if not os.path.isdir(app):
        sublime.error_message(
            "Markdown Reader was not found at:\n{}\n\n"
            "Set \"app_path\" with Preferences: Markdown Reader Settings.".format(app))
        return
    args = ["/usr/bin/open"]
    if settings.get("keep_focus", False):
        args.append("-g")   # open in the background, so Sublime Text keeps the focus
    # Absolute paths, so none can be taken for an option of `open`.
    args += ["-a", app] + [os.path.abspath(path) for path in paths]
    try:
        subprocess.run(args, check=True, timeout=10, capture_output=True)
    except (OSError, subprocess.SubprocessError) as error:
        sublime.error_message("Could not open Markdown Reader:\n{}".format(error))
        return
    sublime.status_message(message)


class OpenInMarkdownReaderCommand(sublime_plugin.TextCommand):
    """Opens the current file in Markdown Reader (or brings its window forward)."""

    def run(self, edit):
        path = self.view.file_name()
        if not path:
            sublime.status_message("Markdown Reader: save the file first, then open the preview")
            return
        message = ("Markdown Reader shows the saved file; save to update it" if self.view.is_dirty()
                   else "Opened in Markdown Reader; it updates whenever you save")
        sublime.set_timeout_async(lambda: open_in_app([path], message), 0)

    def is_enabled(self):
        return is_markdown_view(self.view)

    def is_visible(self):
        return is_markdown_view(self.view)


class OpenPathsInMarkdownReaderCommand(sublime_plugin.WindowCommand):
    """Sidebar: opens the selected Markdown files in Markdown Reader."""

    def run(self, paths=[]):
        files = markdown_files(paths)
        if files:
            sublime.set_timeout_async(lambda: open_in_app(files, "Opened in Markdown Reader"), 0)

    def is_visible(self, paths=[]):
        return bool(markdown_files(paths))
