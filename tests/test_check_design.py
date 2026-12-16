import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("check_design", ROOT / "scripts" / "check_design.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

_ACTIONS = None


def setUpModule():
    # Messages are printed as Actions annotations under GITHUB_ACTIONS; these
    # tests read the plain form (OutputTests covers the other).
    global _ACTIONS
    _ACTIONS = os.environ.pop("GITHUB_ACTIONS", None)


def tearDownModule():
    if _ACTIONS is not None:
        os.environ["GITHUB_ACTIONS"] = _ACTIONS


APP = MODULE.APP
CORE = MODULE.CORE
SCREEN = APP + "Library/Screen.swift"


def rules(path, source, shared=False):
    return [f.rule for f in MODULE.scan_swift(path, source, shared)]


class CodeOnlyTests(unittest.TestCase):
    def test_keeps_lines_and_blanks_comments_and_strings(self):
        source = 'let a = "Color.red" // Color.blue\n/* print(1)\n */ let b = 2\n'
        code = MODULE.code_only(source)
        self.assertEqual(code.count("\n"), source.count("\n"))
        self.assertNotIn("Color.red", code)
        self.assertNotIn("Color.blue", code)
        self.assertNotIn("print", code)
        self.assertIn("let b = 2", code)

    def test_interpolation_is_code(self):
        code = MODULE.code_only('let s = "\\(Color.red) and Color.blue"\n')
        self.assertIn("Color.red", code)
        self.assertNotIn("Color.blue", code)

    def test_nested_comments_raw_and_multiline_strings(self):
        source = (
            '/* a /* b */ print(1) */ let x = 1\n'
            'let r = #"Color.red \\(y) "quoted" "#\n'
            'let m = """\n    print(2)\n    """\n'
            'let e = "a\\"b print(3)"\n'
        )
        code = MODULE.code_only(source)
        self.assertNotIn("print", code)
        self.assertNotIn("Color.red", code)
        self.assertIn("let x = 1", code)
        self.assertIn("let e =", code)

    def test_unterminated_string_stops_at_line_end(self):
        code = MODULE.code_only('let s = "open\nprint(1)\n')
        self.assertIn("print(1)", code)

    def test_strings_inside_an_interpolation_keep_the_lexer_in_step(self):
        source = (
            'let s = "\\(names.map { "(" + $0 }.joined()) done"\n'
            '// print("old debug")\n'
            'let t = "Color.red"\n'
            'let r = #"\\#(f(")")) Color.blue"#\n'
        )
        code = MODULE.code_only(source)
        self.assertIn("names.map", code)
        self.assertIn(".joined()", code)
        self.assertNotIn("print", code)
        self.assertNotIn("Color.red", code)
        self.assertNotIn("Color.blue", code)
        self.assertNotIn("done", code)


class LineRuleTests(unittest.TestCase):
    CASES = {
        "color-literal": (
            "Color(red: 0.9, green: 0.8, blue: 0.7)",
            "Color(hue: hue, saturation: 0.4, brightness: 0.9)",
        ),
        "system-color": (".foregroundStyle(.red)", ".foregroundStyle(.white)"),
        "font-size": (".font(.system(size: 13))", ".font(.callout)"),
        "animation-literal": (
            "withAnimation(.easeInOut(duration: 0.2)) { open = true }",
            "withAnimation(Motion.animation(Motion.quick, reduceMotion: reduce)) { open = true }",
        ),
        "raw-spinner": ("ProgressView()", "ProgressView(value: 0.5)"),
        "rounded-field": (".textFieldStyle(.roundedBorder)", ".textFieldStyle(.paper)"),
        "ns-alert": ("let alert = NSAlert()", ".alert(\"Delete?\", isPresented: $asking) {}"),
        "shadow": (".shadow(color: .black.opacity(0.2), radius: 4)", ".shadow(color: Paper.shadow, radius: 4)"),
        "log": ('print("loaded")', 'MomentsLog.library.info("loaded")'),
        "silent-save": ("try? modelContext.save()", "modelContext.saveOrReport()"),
        "image-decode": ("let image = NSImage(contentsOf: url)", "let image = await ImageDecoding.thumbnail(url)"),
        "text-style": (".font(.footnote)", ".font(.caption)"),
        "corner-radius": (
            ".background(Paper.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))",
            ".background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))",
        ),
        "corner-style": (
            ".background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card))",
            ".clipShape(.rect(cornerRadius: PaperRadius.photo))",
        ),
        "spacing-scale": ("VStack(spacing: 18) {", "VStack(spacing: 16) {"),
        "white-surface": (".background(Color.white, in: Circle())", ".foregroundStyle(.white)"),
        "outline": (
            ".overlay(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous).strokeBorder(Paper.line))",
            "Divider().overlay(Paper.line)",
        ),
        "empty-state": (
            'ContentUnavailableView("No photos", systemImage: "photo")',
            'PaperEmptyState(symbol: "photo", title: title)',
        ),
        "palette": ("typealias Palette = Paper", "let tone = Paper.ink"),
    }

    def test_each_rule_catches_its_case_and_passes_the_shared_way(self):
        for rule, (bad, good) in self.CASES.items():
            with self.subTest(rule=rule):
                self.assertIn(rule, rules(SCREEN, f"func f() {{\n    {bad}\n}}\n"))
                self.assertNotIn(rule, rules(SCREEN, f"func f() {{\n    {good}\n}}\n"))

    def test_more_ways_to_write_the_same_thing(self):
        cases = {
            "log": ('os.Logger(subsystem: "s", category: "c")', 'Swift.print("x")'),
            "ns-alert": ("let a = NSAlert.init()",),
            "animation-literal": (".animation(Animation.default, value: x)",),
            "image-decode": ("let i = CIImage(contentsOf: url)",),
            "silent-save": ("try? ctx.save()",),
            "whole-table-query": ("@Query private var items: Array<MediaItem>",),
        }
        for rule, sources in cases.items():
            for source in sources:
                with self.subTest(rule=rule, source=source):
                    self.assertEqual(rules(SCREEN, source + "\n"), [rule])

    def test_calls_over_several_lines_are_read_whole_and_counted_once(self):
        self.assertEqual(rules(SCREEN, "let c = Color(\n    red: 0.9,\n    green: 0.8,\n    blue: 0.7\n)\n"), ["color-literal"])
        self.assertEqual(rules(SCREEN, "field.textFieldStyle(\n    .roundedBorder\n)\n"), ["rounded-field"])
        self.assertEqual(rules(SCREEN, ".shadow(\n    color: Paper.shadow,\n    radius: 8\n)\n"), [])
        found = MODULE.scan_swift(SCREEN, "a(\n    b,\n    Color(red: 0.1, green: 0, blue: 0)\n)\n", False)
        self.assertEqual([(f.rule, f.line) for f in found], [("color-literal", 3)])

    def test_progress_bars_are_not_spinners(self):
        bars = (
            'ProgressView("Copying", value: done, total: count)',
            'ProgressView("Copying \\(name)", value: Double(done), total: 3)',
            "ProgressView(progress)",
            "ProgressView(model.importProgress)",
            "ProgressView(timerInterval: start...end)",
            "ProgressView(\n    value: done,\n    total: count\n)",
            ".progressViewStyle(.linear)",
        )
        for source in bars:
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), [])
        for source in ('ProgressView("Loading")', "ProgressView { Text(\"x\") }", "ProgressView()\n    .controlSize(.small)",
                       "ProgressView(label)", "ProgressView(model.statusText)"):
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), ["raw-spinner"])

    def test_spacing_above_eight_points_keeps_to_the_steps(self):
        self.assertEqual(MODULE.paper_steps(), frozenset({10.0, 12.0, 14.0, 16.0, 20.0, 24.0, 32.0, 40.0, 48.0}))
        free = (
            ".padding(.vertical, 5)", ".padding(7)", "HStack(spacing: 3) {", ".padding(2.5)",
            ".padding(.horizontal, PaperMetrics.screenInset)", "VStack(spacing: 10 * scale) {",
            ".padding([.top, .bottom], 24)", "Grid(horizontalSpacing: 12, verticalSpacing: 10) {",
            "LazyVGrid(columns: columns, spacing: 16) {", ".lineSpacing(3)",
        )
        for source in free:
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), [])
        off = (
            ".padding(.horizontal, 34)", "HStack(alignment: .top, spacing: 22) {", ".padding(13)",
            ".padding([.leading, .trailing], 18)", "Grid(horizontalSpacing: 13, verticalSpacing: 10) {",
            ".padding(EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18))",
        )
        for source in off:
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), ["spacing-scale"])

    def test_text_styles_and_serif_titles(self):
        for source in (".font(.subheadline)", ".font(.footnote.monospacedDigit())",
                       ".font(.system(.title3, design: .serif).weight(.medium))",
                       ".font(.system(.footnote, design: .serif).italic())"):
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), ["text-style"])
        for source in (".font(.caption2.weight(.semibold))", ".font(.system(.body, design: .serif))",
                       ".font(PaperType.title)", ".font(.headline)", ".font(.title2)"):
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), [])

    def test_corners(self):
        self.assertEqual(rules(SCREEN, ".cornerRadius(8)\n"), ["corner-radius", "corner-style"])
        self.assertEqual(rules(SCREEN, ".cornerRadius(radius)\n"), ["corner-style"])
        self.assertEqual(rules(SCREEN, "RoundedRectangle(cornerRadius: size / 2)\n"), ["corner-style"])
        self.assertEqual(rules(SCREEN, "RoundedRectangle(\n    cornerRadius: PaperRadius.card,\n    style: .continuous\n)\n"), [])
        self.assertEqual(rules(SCREEN, "let r = RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)\n"), [])

    def test_white_only_on_photos_and_the_accent(self):
        self.assertEqual(rules(SCREEN, ".fill(selected ? Color.white : Paper.accent)\n"), ["white-surface"])
        self.assertEqual(rules(SCREEN, ".background(.white.opacity(0.4))\n"), ["white-surface"])
        for source in (".foregroundStyle(.white, Paper.accent)", ".foregroundStyle(selected ? Color.white : Paper.ink)",
                       ".background(Paper.raised)", ".fill(whiteBalance)"):
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source + "\n"), [])

    def test_bare_with_animation_uses_the_default_curve(self):
        self.assertIn("animation-literal", rules(SCREEN, "withAnimation { open = true }\n"))

    def test_motion_names_are_not_animation_literals(self):
        source = "static let move = Animation.spring(duration: 0.3)\nlet curve = spring: 0.2\n"
        self.assertEqual(rules(SCREEN, "let a = Motion.move\nlet spring: Double = 1\n"), [])
        self.assertIn("animation-literal", rules(SCREEN, source))

    def test_strings_and_comments_do_not_count(self):
        source = (
            'let help = "Use .foregroundStyle(.red) and print(x)"\n'
            "// withAnimation(.easeInOut) { }\n"
            "/* NSAlert() */\n"
        )
        self.assertEqual(rules(SCREEN, source), [])

    def test_design_folder_may_define_the_palette(self):
        source = "static let ink = Color(red: 0.2, green: 0.2, blue: 0.2)\n.font(.system(size: 28))\n"
        self.assertEqual(rules(APP + "Design/Paper.swift", source), [])
        self.assertEqual(sorted(rules(SCREEN, source)), ["color-literal", "font-size"])

    def test_ui_rules_do_not_apply_to_the_package(self):
        self.assertEqual(rules(CORE + "Design/Tempo.swift", "let a = Animation.easeOut(duration: 1)\n"), [])

    def test_log_applies_to_the_package_but_not_to_the_logger(self):
        self.assertEqual(rules(CORE + "Trips/Trip.swift", 'print("x")\n'), ["log"])
        self.assertEqual(rules(APP + "Diagnostics/MomentsLog.swift", 'let l = Logger(subsystem: "s", category: "c")\n'), [])
        self.assertEqual(rules(SCREEN, "items.forEach { debugPrint($0) }\n"), ["log"])
        self.assertEqual(rules(SCREEN, "model.print(page)\n"), [])

    def test_saves_of_other_things_are_not_silent_saves(self):
        self.assertEqual(rules(SCREEN, "try? cache.save()\ntry? self.store.save()\n"), [])
        self.assertEqual(rules(SCREEN, "try? item.modelContext?.save()\n"), ["silent-save"])
        self.assertEqual(rules(SCREEN, "try? self.backgroundContext.save()\n"), ["silent-save"])

    def test_shared_decoders_may_decode(self):
        self.assertEqual(rules(APP + "Library/ImageDecoding.swift", "CGImageSourceCreateWithURL(url as CFURL, nil)\n"), [])

    def test_allow_comment_on_the_line_or_above(self):
        self.assertEqual(rules(SCREEN, "NSImage(data: d) // design-allow: image-decode 只读尺寸\n"), [])
        self.assertEqual(rules(SCREEN, "// design-allow: image-decode 只读尺寸\nNSImage(data: d)\n"), [])
        self.assertEqual(rules(SCREEN, "// design-allow: image-decode 只读尺寸\n\nNSImage(data: d)\n"), ["image-decode"])

    def test_allow_comment_at_a_line_end_covers_only_that_line(self):
        found = MODULE.scan_swift(SCREEN, "NSImage(data: a) // design-allow: image-decode 只读尺寸\nNSImage(data: b)\n", False)
        self.assertEqual([(f.rule, f.line) for f in found], [("image-decode", 2)])

    def test_allow_comment_names_one_rule_and_needs_a_reason(self):
        self.assertEqual(rules(SCREEN, "NSImage(data: d) // design-allow: log because\n"), ["image-decode"])
        self.assertEqual(rules(SCREEN, "NSImage(data: d) // design-allow: image-decode\n"), ["image-decode"])

    def test_whole_table_query(self):
        self.assertEqual(rules(SCREEN, "@Query private var items: [MediaItem]\n"), ["whole-table-query"])
        self.assertEqual(
            rules(SCREEN, "@Query(sort: \\MediaItem.capturedAt)\nprivate var faces:\n    [FaceObservation]\n"),
            ["whole-table-query"],
        )
        self.assertEqual(rules(SCREEN, "@Query(filter: #Predicate<MediaItem> { $0.isDeleted })\nprivate var tags: [Tag]\n"), [])
        self.assertEqual(rules(SCREEN, "@Query private var trash: [Trash]\nvar items: [MediaItem] = []\n"), [])

    def test_core_imports(self):
        path = CORE + "Map/Route.swift"
        self.assertEqual(rules(path, "import Foundation\nimport SwiftUI\n"), ["core-import"])
        self.assertEqual(rules(path, "#if canImport(SwiftUI)\nimport SwiftUI\n#endif\n"), [])
        self.assertEqual(rules(path, "#if os(macOS)\nimport AppKit\n#elseif canImport(UIKit)\nimport UIKit\n#endif\n"), [])
        # Linux takes the #else and would fail to import UIKit.
        self.assertEqual(rules(path, "#if os(macOS)\nimport AppKit\n#else\nimport UIKit\n#endif\n"), ["core-import"])
        self.assertEqual(rules(path, "#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\n"), [])
        self.assertEqual(rules(SCREEN, "import SwiftUI\n"), [])

    def test_core_imports_read_the_branch_linux_takes(self):
        path = CORE + "Map/Route.swift"
        self.assertEqual(rules(path, "#if canImport(Foundation)\nimport SwiftUI\n#endif\n"), ["core-import"])
        self.assertEqual(rules(path, "import struct SwiftUI.Color\n@preconcurrency import Combine\n"), ["core-import", "core-import"])
        self.assertEqual(rules(path, "#if canImport(UIKit)\nimport UIKit\n#elseif canImport(AppKit)\nimport AppKit\n#endif\n"), [])
        self.assertEqual(rules(path, "#if os(Linux)\nimport Glibc\n#else\nimport Darwin\n#endif\n"), [])
        # Linux skips it, but the iPhone build would reach AppKit.
        self.assertEqual(rules(path, "#if !os(Linux)\nimport AppKit\n#endif\n"), ["core-import"])

    def test_conditions(self):
        linux, iphone = MODULE.LINUX, MODULE.IPHONE
        self.assertIs(MODULE.condition("os(macOS) || canImport(AppKit)", iphone), False)
        self.assertIs(MODULE.condition("!os(macOS)", iphone), True)
        self.assertIs(MODULE.condition("canImport(UIKit) && !targetEnvironment(simulator)", iphone), None)
        self.assertIs(MODULE.condition("DEBUG", linux), None)
        self.assertIs(MODULE.condition("!(os(Linux) || os(Windows))", linux), False)
        self.assertIs(MODULE.condition("swift(>=5.9) && canImport(Foundation)", linux), True)
        self.assertIs(MODULE.condition("os(", linux), None)


class SheetAndSharedTests(unittest.TestCase):
    def test_sheet_without_paper_sheet(self):
        self.assertEqual(rules(SCREEN, "struct RenameSheet: View {\n    var body: some View { Text(\"x\") }\n}\n"), ["sheet-shell"])
        self.assertEqual(rules(SCREEN, "struct RenameSheet: View {\n    var body: some View { PaperSheet(title: \"x\") {} }\n}\n"), [])
        self.assertEqual(rules(SCREEN, "struct Picker<T>: View {}\nstruct SheetModel {}\n"), [])

    def test_shared_files_keep_appkit_behind_a_guard(self):
        self.assertEqual(rules(SCREEN, "import AppKit\n", shared=True), ["ios-shared"])
        self.assertEqual(rules(SCREEN, "#if os(macOS)\nimport AppKit\n#endif\n", shared=True), [])
        self.assertEqual(rules(SCREEN, "#if canImport(AppKit)\nimport AppKit\n#endif\n", shared=True), [])
        self.assertEqual(rules(SCREEN, "import AppKit\n", shared=False), [])

    def test_shared_files_read_every_branch(self):
        ok = (
            "#if canImport(UIKit)\nimport UIKit\n#elseif canImport(AppKit)\nimport AppKit\n#endif\n",
            "#if os(iOS)\nimport UIKit\n#else\nimport AppKit\n#endif\n",
            "#if os(macOS)\n#if DEBUG\nimport AppKit\n#endif\n#endif\n",
        )
        for source in ok:
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source, shared=True), [])
        bad = (
            "#if !os(macOS)\nimport AppKit\n#endif\n",
            "#if DEBUG\nimport AppKit\n#endif\n",
            "#if os(macOS)\nimport SwiftUI\n#endif\nimport Cocoa\n",
        )
        for source in bad:
            with self.subTest(source=source):
                self.assertEqual(rules(SCREEN, source, shared=True), ["ios-shared"])


class FlickerTests(unittest.TestCase):
    CELL_HEAD = (
        "struct Cell: View {\n"
        "    @State private var image: ThumbnailImage?\n"
        "    var body: some View {\n"
        "        Color.clear\n"
    )

    def cell(self, task, extra=""):
        return self.CELL_HEAD + task + "    }\n" + extra + "}\n"

    def flicker_rules(self, path, source):
        return [r for r in rules(path, source) if r in ("thumb-fallback", "deferred-fix")]

    def test_clearing_the_picture_before_the_load_is_caught(self):
        task = (
            "        .task(id: \"\\(id)|\\(size)\") {\n"
            "            if let cached = thumbnails.cachedImage(for: id) { image = cached; return }\n"
            "            image = nil\n"
            "            image = await thumbnails.image(for: id)\n"
            "        }\n"
        )
        found = MODULE.scan_swift(SCREEN, self.cell(task), False)
        lines = sorted((f.rule, f.line) for f in found if f.rule == "thumb-fallback")
        # The clear itself, and the cell with no stand-in of any size.
        self.assertEqual(lines, [("thumb-fallback", 1), ("thumb-fallback", 7)])
        self.assertIn("bestCachedImage", found[0].message)

    def test_a_cell_with_any_size_stand_in_passes(self):
        task = (
            "        .task(id: \"\\(id)|\\(size)\") {\n"
            "            slot.begin(id)\n"
            "            let loaded = await thumbnails.image(for: id)\n"
            "            slot.finish(id, loaded: loaded)\n"
            "        }\n"
        )
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(task, "    let b = thumbnails.bestCachedImage(for: id)\n")), [])
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(task)), ["thumb-fallback"])
        self.assertEqual(self.flicker_rules(PHONE + "Recent/RecentCell.swift", self.cell(task)), ["thumb-fallback"])

    def test_clearing_only_for_another_photo_or_with_no_load_passes(self):
        conditional = (
            "        .task(id: id) {\n"
            "            if shownID != id { image = nil }\n"
            "            image = await loader.load(id)\n"
            "        }\n"
        )
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(conditional)), [])
        after = (
            "        .task(id: id) {\n"
            "            let loaded = await loader.load(id)\n"
            "            image = nil\n"
            "        }\n"
        )
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(after)), [])

    def test_a_one_shot_load_is_not_a_cell(self):
        sheet = self.cell("        .task { image = await ThumbnailCache.shared.image(for: item) }\n")
        self.assertEqual(self.flicker_rules(SCREEN, sheet), [])

    def test_correcting_after_the_first_frame_is_caught(self):
        for body in (
            "        .onAppear { proxy.scrollTo(id) }\n",
            "        .onAppear {\n            DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) }\n        }\n",
            "        .task {\n            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { offset = 0 }\n        }\n",
            "        .onAppear(perform: { DispatchQueue.main.async { selection = first } })\n",
        ):
            with self.subTest(body=body):
                self.assertEqual(self.flicker_rules(SCREEN, self.cell(body)), ["deferred-fix"])

    def test_focusing_a_field_next_turn_passes(self):
        for body in (
            "        .onAppear { DispatchQueue.main.async { isFocused = true } }\n",
            "        .onAppear { DispatchQueue.main.async { focusedField = .name } }\n",
            "        .onAppear { model.load() }\n",
        ):
            with self.subTest(body=body):
                self.assertEqual(self.flicker_rules(SCREEN, self.cell(body)), [])

    def test_a_stated_exception_and_comments_pass(self):
        allowed = "        .onAppear { proxy.scrollTo(id) } // design-allow: deferred-fix the list is built after appearing\n"
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(allowed)), [])
        commented = "        // .onAppear { proxy.scrollTo(id) }\n"
        self.assertEqual(self.flicker_rules(SCREEN, self.cell(commented)), [])
        above = "// design-allow: thumb-fallback the face file comes first\n"
        task = "        .task(id: id) { image = await thumbnails.image(for: id) }\n"
        self.assertEqual(self.flicker_rules(SCREEN, above + self.cell(task)), [])

    def test_design_and_the_package_are_not_read(self):
        body = self.cell("        .onAppear { proxy.scrollTo(id) }\n")
        self.assertEqual(self.flicker_rules(MODULE.DESIGN + "Paper.swift", body), [])
        self.assertEqual(self.flicker_rules(CORE + "Thing.swift", body), [])

    def test_advisory_hints_never_fail(self):
        source = self.cell(
            "        .task(id: \"\\(id)|\\(revision)\") { await load() }\n",
            "    var content: some View {\n        if isLoading {\n            WaitingIndicator()\n"
            "        } else {\n            Text(\"x\")\n        }\n    }\n")
        found = MODULE.advisory(SCREEN, MODULE.code_only(source), source.split("\n"))
        self.assertEqual(sorted(f.kind for f in found), ["loading-branch", "task-key"])
        self.assertEqual(self.flicker_rules(SCREEN, source), [])

    def test_the_rules_are_named_for_the_ui_spec(self):
        self.assertIn("thumb-fallback", MODULE.ui_rules())
        self.assertIn("deferred-fix", MODULE.ui_rules())


class CatalogTests(unittest.TestCase):
    @staticmethod
    def catalog(strings):
        return json.dumps({"sourceLanguage": "en", "strings": strings, "version": "1.0"}, ensure_ascii=False, indent=2)

    @staticmethod
    def unit(value):
        return {"stringUnit": {"state": "translated", "value": value}}

    def test_missing_language(self):
        text = self.catalog({"Chapters": {"localizations": {"de": self.unit("Kapitel")}}})
        findings = MODULE.scan_catalog("macos/Sources/Moments/Localizable.xcstrings", text)
        self.assertEqual([f.rule for f in findings], ["catalog-languages"])
        self.assertIn("中文", findings[0].message)
        self.assertGreater(findings[0].line, 1)

    def test_complete_stale_and_untranslatable_entries_pass(self):
        text = self.catalog({
            "Chapters": {"localizations": {"de": self.unit("Kapitel"), "zh-Hans": self.unit("篇章")}},
            "Old": {"extractionState": "stale", "localizations": {}},
            "%lld": {},
            "ID": {"shouldTranslate": False},
        })
        self.assertEqual(MODULE.scan_catalog("x.xcstrings", text), [])

    def test_plural_variations_count_as_translated(self):
        plural = {"variations": {"plural": {"one": self.unit("1 篇章"), "other": self.unit("%lld 篇章")}}}
        text = self.catalog({"%lld chapters": {"localizations": {"de": plural, "zh-Hans": plural}}})
        self.assertEqual(MODULE.scan_catalog("x.xcstrings", text), [])

    TABLE = "| 语言 | 不要写 | 要写 | 为什么 |\n|---|---|---|---|\n"
    NO_EXCEPTIONS = "<!-- copy-exceptions -->\n| 英文键 | 规则 | 原因 |\n|---|---|---|\n<!-- end copy-exceptions -->\n"
    GUIDE = (
        "# 文案\n\n<!-- glossary -->\n" + TABLE +
        "| 中文 | `章节` | `篇章` | maple 定的。 |\n"
        "| 德文 | `Bibliothek` | `Mediathek` | wie Apple. |\n"
        "| 英文 | `...` | `…` | one character. |\n"
        "<!-- end glossary -->\n\n" + NO_EXCEPTIONS
    )

    @classmethod
    def guide(cls, *rows, exceptions=()):
        text = "<!-- glossary -->\n" + cls.TABLE + "".join(r + "\n" for r in rows) + "<!-- end glossary -->\n"
        text += "<!-- copy-exceptions -->\n| 英文键 | 规则 | 原因 |\n|---|---|---|\n"
        return MODULE.read_copy_guide(text + "".join(r + "\n" for r in exceptions) + "<!-- end copy-exceptions -->\n")

    def test_glossary(self):
        guide = MODULE.read_copy_guide(self.GUIDE)
        self.assertEqual([(t.language, t.wrong, t.right) for t in guide.terms],
                         [("zh-Hans", "章节", "篇章"), ("de", "Bibliothek", "Mediathek"), ("en", "...", "…")])
        self.assertEqual(guide.exceptions, {})
        text = self.catalog({"Chapters": {"localizations": {"de": self.unit("Kapitel"), "zh-Hans": self.unit("章节")}}})
        findings = MODULE.scan_catalog("x.xcstrings", text, guide)
        self.assertEqual([f.rule for f in findings], ["glossary"])
        self.assertIn("篇章", findings[0].message)
        self.assertIn(MODULE.COPY_SPEC, findings[0].message)

    def test_glossary_reads_each_language_where_it_lives(self):
        guide = MODULE.read_copy_guide(self.GUIDE)
        text = self.catalog({
            "Library": {"localizations": {"de": self.unit("Bibliothek"), "zh-Hans": self.unit("图库")}},
            "Choose...": {"localizations": {"de": self.unit("Auswählen…"), "zh-Hans": self.unit("选择…")}},
            # The German word in a Chinese text, or the reverse, is not checked.
            "Bibliothek": {"localizations": {"de": self.unit("Mediathek"), "zh-Hans": self.unit("Bibliothek 章")}},
            # An English translation that differs from its key is read too.
            "Pick": {"localizations": {"en": self.unit("Pick..."), "de": self.unit("Wählen"), "zh-Hans": self.unit("选")}},
        })
        found = sorted((f.rule, f.text) for f in MODULE.scan_catalog("x.xcstrings", text, guide))
        self.assertEqual(found, [("glossary", "Bibliothek"), ("glossary", "Choose..."), ("glossary", "Pick...")])

    def test_the_guide_in_the_repository_reads(self):
        guide = MODULE.read_copy_guide((ROOT / MODULE.COPY_SPEC).read_text(encoding="utf-8"))
        self.assertIn(("zh-Hans", "章节", "篇章"), [(t.language, t.wrong, t.right) for t in guide.terms])

    def test_a_broken_guide_says_so(self):
        head = "<!-- glossary -->\n" + self.TABLE
        row = "| 中文 | `章节` | `篇章` | x |\n"
        end = "<!-- end glossary -->\n"
        broken = {
            "no table": ("# 文案\n没有表\n", 1),
            "no end": (head + row, 5),  # the next table's marker is a stray line in this one
            "empty": (head + end, 1),
            "no header": ("<!-- glossary -->\n|---|---|---|---|\n" + row + end, 2),
            "no header or line": ("<!-- glossary -->\n" + row + "| 中文 | `相片` | `照片` | y |\n" + end, 2),
            "no line under the header": ("<!-- glossary -->\n| 语言 | 不要写 | 要写 | 为什么 |\n" + row + end, 3),
            "unknown language": (head + "| 法文 | `x` | `y` | z |\n" + end, 4),
            "no backticks": (head + "| 中文 | 相片 | 照片 | x |\n" + end, 4),
            "three cells": (head + "| 中文 | `章节` | `篇章` |\n" + end, 4),
            "escaped pipe": (head + "| 中文 | `a\\|b` | `c` | x |\n" + end, 4),
            "no reason": (head + "| 中文 | `章节` | `篇章` | . |\n" + end, 4),
            "stray line": (head + row + "章节不要用\n" + end, 5),
            "end first": (end + head, 1),
            "two tables": (head + row + end + head, 6),
            "no exceptions table": (head + row + end, 1),
            "exception without a reason": (head + row + end + "<!-- copy-exceptions -->\n| 英文键 | 规则 | 原因 |\n"
                                           "|---|---|---|\n| `Key` | glossary | . |\n<!-- end copy-exceptions -->\n", 9),
            "exception of an unknown rule": (head + row + end + "<!-- copy-exceptions -->\n| 英文键 | 规则 | 原因 |\n"
                                             "|---|---|---|\n| `Key` | font-size | 定过 |\n<!-- end copy-exceptions -->\n", 9),
        }
        for name, (text, line) in broken.items():
            if name != "no exceptions table" and "exception" not in name:
                text += self.NO_EXCEPTIONS
            with self.subTest(name), self.assertRaises(MODULE.BadCopyGuide) as caught:
                MODULE.read_copy_guide(text)
            self.assertEqual(caught.exception.line, line, name)

    def test_entries_maple_approved_can_be_exempt(self):
        rows = ("| 中文 | `章节` | `篇章` | x |",)
        text = self.catalog({"Chapters": {"localizations": {"de": self.unit("Kapitel"), "zh-Hans": self.unit("章节,")}}})
        self.assertEqual(sorted(f.rule for f in MODULE.scan_catalog("x.xcstrings", text, self.guide(*rows))),
                         ["copy-punctuation", "glossary"])
        exempt = self.guide(*rows, exceptions=("| `Chapters` | glossary | 书名里的原话，maple 12-05 定 |",))
        self.assertEqual([f.rule for f in MODULE.scan_catalog("x.xcstrings", text, exempt)], ["copy-punctuation"])
        exempt = self.guide(*rows, exceptions=("| `Chapters` | glossary | 原话 |", "| `Chapters` | copy-punctuation | 原话 |"))
        self.assertEqual(MODULE.scan_catalog("x.xcstrings", text, exempt), [])
        other = self.guide(*rows, exceptions=("| `Chapter` | glossary | 原话 |",))
        self.assertEqual(len(MODULE.scan_catalog("x.xcstrings", text, other)), 2)

    def test_three_dots_are_reported_once(self):
        guide = self.guide("| 中文 | `...` | `…` | x |")
        text = self.catalog({"Wait": {"localizations": {"de": self.unit("Warte…"), "zh-Hans": self.unit("等等...")}}})
        self.assertEqual([f.rule for f in MODULE.scan_catalog("x.xcstrings", text, guide)], ["glossary"])

    def test_english_keys_with_straight_quotes(self):
        guide = self.guide('| 英文 | `"` | `“ ”` | x |')
        text = self.catalog({'Say "hi"': {"localizations": {"de": self.unit("„Hallo“"), "zh-Hans": self.unit("说「你好」")}}})
        self.assertEqual([f.rule for f in MODULE.scan_catalog("x.xcstrings", text, guide)], ["glossary"])

    def test_chinese_marks(self):
        def marks(value):
            text = self.catalog({"Key": {"localizations": {"de": self.unit("Wert"), "zh-Hans": self.unit(value)}}})
            return [f.rule for f in MODULE.scan_catalog("x.xcstrings", text)]

        good = ("在这台 Mac 上。", "%lld 张照片", "从%1$@到%2$@，%3$@", "关于%@", "第 %1$lld 张，共 %2$lld 张",
                "从「照片」App 导入", "起始日期（YYYY-MM-DD）", "AI · 原为%@", "好的？是！", "%1$@和%2$@",
                "共 %lld 张（%.1f MB）", "打开 https://example.com 查看", "等等…", "上午 10:30", "保存失败：%@",
                "Moments 诊断信息", "已完成 50%% 了", "版本 %@.%@", "%@.zip", "按 ⌘, 打开设置", "%@：%@")
        for value in good:
            with self.subTest(value=value):
                self.assertEqual(marks(value), [])
        bad = ("好的,走吧", "完成.", "注意:这里", "是吗?", "日期(可选)", "(可选)日期", "在这台Mac上", "共%lld张",
               "%lld张", "第1张", "AI整理", "%.1f秒", "共%1$lld张", "%ld张", "「照片」App里", "访问example.com",
               "iCloud同步", "上午10:30", "保存失败:%@", "A.好的", "你好 ,世界", "完成 .", "已完成 50%%的")
        for value in bad:
            with self.subTest(value=value):
                self.assertEqual(marks(value), ["copy-punctuation"])

    def test_chinese_marks_in_plural_variations(self):
        plural = {"variations": {"plural": {"one": self.unit("1张"), "other": self.unit("%lld 张")}}}
        text = self.catalog({"%lld photos": {"localizations": {"de": self.unit("%lld Fotos"), "zh-Hans": plural}}})
        found = MODULE.scan_catalog("x.xcstrings", text)
        self.assertEqual([(f.rule, f.text) for f in found], [("copy-punctuation", "1张")])


def finding(rule, path, line=1):
    return MODULE.Finding(rule, path, line, "text", "message")


class CompareTests(unittest.TestCase):
    def test_more_than_listed_fails_with_the_new_line(self):
        found = [finding("log", "a.swift", 3), finding("log", "a.swift", 9)]
        problems, lower, may = MODULE.compare(found, {"log": {"a.swift": 1}}, {"a.swift": {9}}, {"a.swift"})
        self.assertEqual(len(problems), 1)
        self.assertIn("a.swift:9:", problems[0])
        self.assertIn("名单上有 1 处，现在 2 处", problems[0])
        self.assertEqual((lower, may), ([], []))

    def test_unknown_new_line_shows_every_case(self):
        found = [finding("log", "a.swift", 3), finding("log", "a.swift", 9)]
        problems, _, _ = MODULE.compare(found, {"log": {"a.swift": 1}})
        self.assertEqual(len(problems), 2)

    def test_new_file_fails(self):
        problems, _, _ = MODULE.compare([finding("shadow", "b.swift")], {})
        self.assertEqual(len(problems), 1)

    def test_fewer_must_be_lowered_only_where_the_branch_changed(self):
        baseline = {"log": {"a.swift": 2, "b.swift": 1}}
        found = [finding("log", "a.swift")]
        problems, lower, may = MODULE.compare(found, baseline, {}, {"a.swift"})
        self.assertEqual(problems, [])
        self.assertEqual(len(lower), 1)
        self.assertIn("a.swift", lower[0])
        self.assertEqual(len(may), 1)
        self.assertIn("b.swift", may[0])
        _, lower, may = MODULE.compare(found, baseline)
        self.assertEqual((len(lower), len(may)), (0, 2))


class Fixture:
    """A small git repository with app code, a baseline and a branch."""

    def __init__(self, directory):
        self.root = Path(directory)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")
        self.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n}\n')
        self.write(APP + "Library/Other.swift", 'func b() {\n    print("b")\n}\n')
        self.write("macos/ios-shared-sources.txt", "Library/Other.swift\n")
        self.write(MODULE.BASELINE, json.dumps({"rules": {"log": {APP + "Library/Other.swift": 1, APP + "Library/Screen.swift": 1}}}))
        self.git("add", "-A")
        self.git("-c", "commit.gpgsign=false", "commit", "-q", "-m", "start")
        self.git("checkout", "-q", "-b", "work")

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

    def commit(self, message):
        self.git("add", "-A")
        self.git("-c", "commit.gpgsign=false", "commit", "-q", "-m", message)

    def commit_empty(self, message):
        self.git("-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", message)

    def run(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = MODULE.main(list(argv), root=self.root)
        return code, out.getvalue()


class RepositoryTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def test_clean_fixture_passes(self):
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)
        self.assertIn("规范检查通过", out)

    def test_added_case_fails_and_points_at_it(self):
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    NSLog("b")\n}\n')
        self.fixture.commit("log more")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("Screen.swift:3:", out)
        self.assertNotIn("Screen.swift:2:", out)
        self.assertIn("MomentsLog", out)

    def test_fixing_a_case_needs_the_list_lowered(self):
        self.fixture.write(APP + "Library/Screen.swift", "func a() {}\n")
        self.fixture.commit("fix")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("--update", out)
        self.assertEqual(self.fixture.run("--update")[0], 0)
        self.fixture.commit("lower")
        self.assertEqual(self.fixture.run("--base", "main")[0], 0)
        listed = json.loads((self.fixture.root / MODULE.BASELINE).read_text())["rules"]["log"]
        self.assertNotIn(APP + "Library/Screen.swift", listed)

    def test_a_fix_elsewhere_is_only_a_note(self):
        self.fixture.write(APP + "Library/Screen.swift", "func a() {}\n")
        self.fixture.commit("fix")
        self.fixture.git("checkout", "-q", "main")
        self.fixture.git("merge", "-q", "work")
        code, out = self.fixture.run()
        self.assertEqual(code, 0, out)
        self.assertIn("提示", out)

    def test_a_new_rule_lists_its_cases_only_when_asked(self):
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    let c = ContentUnavailableView("x", systemImage: "y")\n}\n')
        self.fixture.commit("an old empty page")
        code, out = self.fixture.run("--update")
        self.assertEqual(code, 1)
        self.assertIn("empty-state", out)
        self.assertEqual(self.fixture.run("--update", "--add-rule", "log")[0], 2)
        self.assertEqual(self.fixture.run("--update", "--add-rule", "no-such-rule")[0], 2)
        code, out = self.fixture.run("--update", "--add-rule", "empty-state")
        self.assertEqual(code, 0, out)
        self.assertIn("新规则", out)
        listed = json.loads((self.fixture.root / MODULE.BASELINE).read_text())["rules"]
        self.assertEqual(listed["empty-state"], {APP + "Library/Screen.swift": 1})
        self.assertIn("outline", listed)
        self.assertEqual(listed["outline"], {})
        self.fixture.commit("list the new rule")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)
        # Once the list names a rule, even with nothing listed, a hand-made
        # entry is capped by the base's list again.
        self.fixture.git("checkout", "-q", "main")
        self.fixture.git("merge", "-q", "work")
        self.fixture.git("checkout", "-q", "-b", "more")
        self.fixture.write(APP + "Library/Other.swift", 'func b() {\n    print("b")\n    let c = ContentUnavailableView("x", systemImage: "y")\n}\n')
        data = json.loads((self.fixture.root / MODULE.BASELINE).read_text())
        data["rules"]["empty-state"][APP + "Library/Other.swift"] = 1
        self.fixture.write(MODULE.BASELINE, json.dumps(data))
        self.fixture.commit("raise by hand")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1, out)

    def test_update_never_raises_a_total_but_allows_a_move(self):
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    print("c")\n}\n')
        code, out = self.fixture.run("--update")
        self.assertEqual(code, 1)
        self.assertIn("名单只能变短", out)
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    print("c")\n}\n')
        self.fixture.write(APP + "Library/Other.swift", "func b() {}\n")
        self.assertEqual(self.fixture.run("--update")[0], 0)

    def test_catalog_terms_come_from_the_copy_guide(self):
        catalog = json.dumps({"sourceLanguage": "en", "version": "1.0", "strings": {"Chapters": {"localizations": {
            "de": {"stringUnit": {"state": "translated", "value": "Kapitel"}},
            "zh-Hans": {"stringUnit": {"state": "translated", "value": "章节"}}}}}}, ensure_ascii=False)
        self.fixture.write("macos/Sources/Moments/Resources/Localizable.xcstrings", catalog)
        self.fixture.commit("catalog")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn(MODULE.COPY_SPEC + ":1:", out)
        self.assertIn("不见了", out)
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE)
        self.fixture.commit("guide")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("应为「篇章」", out)
        code, out = self.fixture.run("--list", "glossary")
        self.assertIn("Localizable.xcstrings", out)
        code, out = self.fixture.run("--update")
        self.assertEqual(code, 1)
        self.assertIn("名单只能变短", out)
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE.replace("| 中文 | `章节` | `篇章` | maple 定的。 |\n", ""))
        self.fixture.commit("drop the term")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

    def test_a_broken_guide_turns_the_check_red(self):
        catalog = json.dumps({"sourceLanguage": "en", "version": "1.0", "strings": {}})
        self.fixture.write("macos/Sources/Moments/Resources/Localizable.xcstrings", catalog)
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE.replace("| 中文 | `章节` | `篇章` | maple 定的。 |",
                                                                        "| 中文 | 章节 | 篇章 | maple 定的。 |"))
        self.fixture.commit("broken")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn(MODULE.COPY_SPEC + ":6:", out)

    def test_removing_a_term_needs_a_reason(self):
        catalog = json.dumps({"sourceLanguage": "en", "version": "1.0", "strings": {}})
        self.fixture.write("macos/Sources/Moments/Resources/Localizable.xcstrings", catalog)
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE)
        self.fixture.commit("guide")
        self.fixture.git("checkout", "-q", "main")
        self.fixture.git("merge", "-q", "work")
        self.fixture.git("checkout", "-q", "-b", "loosen")
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE.replace("| 德文 | `Bibliothek` | `Mediathek` | wie Apple. |\n", ""))
        self.fixture.commit("drop a term")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("德文「Bibliothek」", out)
        self.assertIn("Glossary-removed", out)
        self.fixture.commit_empty("Note\n\nGlossary-removed: <reason>")
        self.assertEqual(self.fixture.run("--base", "main")[0], 1)
        self.fixture.commit_empty("Note\n\nGlossary-removed: maple 12-06 said Bibliothek is fine")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

    def test_new_chinese_mark_is_not_listed_by_update(self):
        catalog = json.dumps({"sourceLanguage": "en", "version": "1.0", "strings": {"Done": {"localizations": {
            "de": {"stringUnit": {"state": "translated", "value": "Fertig"}},
            "zh-Hans": {"stringUnit": {"state": "translated", "value": "完成."}}}}}}, ensure_ascii=False)
        self.fixture.write("macos/Sources/Moments/Resources/Localizable.xcstrings", catalog)
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE)
        self.fixture.commit("catalog")
        code, out = self.fixture.run("--list", "copy-punctuation")
        self.assertEqual(code, 0)
        self.assertIn("完成.", out)
        self.assertEqual(self.fixture.run("--update")[0], 1)
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("全角", out)

    def test_list_prints_a_rule(self):
        code, out = self.fixture.run("--list", "log")
        self.assertEqual(code, 0)
        self.assertIn(APP + "Library/Screen.swift:2:", out)

    def test_shared_list_names_a_file_that_is_gone(self):
        self.fixture.write("macos/ios-shared-sources.txt", "Library/Other.swift\nLibrary/Gone.swift\n")
        self.fixture.commit("list")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("Gone.swift 不存在了", out)

    def test_shared_file_importing_appkit(self):
        self.fixture.write(APP + "Library/Other.swift", 'import AppKit\nfunc b() {\n    print("b")\n}\n')
        self.fixture.commit("appkit")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("#if os(macOS)", out)

    def test_raising_the_list_by_hand_fails_against_the_base(self):
        listed = {"log": {APP + "Library/Other.swift": 1, APP + "Library/Screen.swift": 2}}
        self.fixture.write(MODULE.BASELINE, json.dumps({"rules": listed}))
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    print("c")\n}\n')
        self.fixture.commit("raise")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("名单只能变短", out)
        self.assertIn("Screen.swift:3:", out)

    def test_listing_a_new_file_fails_against_the_base(self):
        listed = {"log": {APP + "Library/Other.swift": 1, APP + "Library/Screen.swift": 1, APP + "New.swift": 1}}
        self.fixture.write(MODULE.BASELINE, json.dumps({"rules": listed}))
        self.fixture.write(APP + "New.swift", 'print("n")\n')
        self.fixture.commit("new")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("New.swift:1:", out)

    def test_fixing_one_and_adding_one_elsewhere_fails_even_after_update(self):
        self.fixture.write(APP + "Library/Other.swift", "func b() {}\n")
        self.fixture.write(APP + "Library/Screen.swift", 'func a() {\n    print("a")\n    print("c")\n}\n')
        self.assertEqual(self.fixture.run("--update")[0], 0)
        self.fixture.commit("swap")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("Screen.swift:3:", out)

    def test_a_renamed_file_keeps_its_count(self):
        self.fixture.git("mv", APP + "Library/Screen.swift", APP + "Library/Renamed.swift")
        self.fixture.commit("rename")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertNotIn("Renamed.swift:2:", out)
        self.assertIn("--update", out)
        self.assertEqual(self.fixture.run("--update")[0], 0)
        self.fixture.commit("lower")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

    def test_a_broken_catalog_is_a_plain_message(self):
        self.fixture.write("macos/Sources/Moments/Localizable.xcstrings", '{"strings": {\n  "A": }\n')
        self.fixture.commit("broken")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("字串表读不出来", out)
        self.assertNotIn("Traceback", out)

    def test_a_branch_behind_its_base_is_not_blamed_for_what_the_base_fixed(self):
        self.fixture.write(APP + "Library/New.swift", "func n() {}\n")
        self.fixture.commit("unrelated")
        self.fixture.git("checkout", "-q", "main")
        self.fixture.write(APP + "Library/Screen.swift", "func a() {}\n")
        self.fixture.write(MODULE.BASELINE, json.dumps({"rules": {"log": {APP + "Library/Other.swift": 1}}}))
        self.fixture.commit("fix on main")
        self.fixture.git("checkout", "-q", "work")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

    def test_a_base_without_a_list_takes_the_branch_list(self):
        self.fixture.git("checkout", "-q", "main")
        self.fixture.git("rm", "-q", MODULE.BASELINE)
        self.fixture.commit("no list yet")
        self.fixture.git("checkout", "-q", "-b", "start-list")
        self.fixture.write(MODULE.BASELINE, json.dumps({"rules": {"log": {APP + "Library/Other.swift": 1, APP + "Library/Screen.swift": 1}}}))
        self.fixture.commit("list")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

    def test_deleting_a_listed_file_lowers_the_list(self):
        self.fixture.git("rm", "-q", APP + "Library/Screen.swift")
        self.fixture.commit("delete")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1)
        self.assertIn("--update", out)
        self.assertEqual(self.fixture.run("--update")[0], 0)
        self.fixture.commit("lower")
        self.assertEqual(self.fixture.run("--base", "main")[0], 0)

    def test_a_broken_list_is_a_plain_message(self):
        self.fixture.write(MODULE.BASELINE, '{"rules": {\n<<<<<<< HEAD\n')
        self.fixture.commit("conflict")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 2)
        self.assertIn("合并冲突", out)

    def test_list_names_the_rules_when_one_is_unknown(self):
        code, out = self.fixture.run("--list", "nope")
        self.assertEqual(code, 2)
        self.assertIn("raw-spinner", out)

    def test_unknown_base_is_an_error(self):
        code, out = self.fixture.run("--base", "origin/nowhere")
        self.assertEqual(code, 2)
        self.assertIn("git fetch", out)


class OutputTests(unittest.TestCase):
    def test_github_annotation(self):
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}):
            line = MODULE.show("a.swift", 3, "第一行\n    第二行")
        self.assertEqual(line, "::error file=a.swift,line=3::第一行%0A    第二行")
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(MODULE.show("a.swift", 3, "x"), "a.swift:3: x")


class ThisRepositoryTests(unittest.TestCase):
    def test_this_repository_matches_its_list(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = MODULE.main([])
        self.assertEqual(code, 0, out.getvalue())

    def test_every_listed_file_exists(self):
        for rule, files in MODULE.load_baseline(ROOT).items():
            for path in files:
                with self.subTest(rule=rule, path=path):
                    self.assertTrue((ROOT / path).exists())

    def test_every_rule_the_script_reports_is_known(self):
        known = {r.id for r in MODULE.LINE_RULES} | MODULE.OTHER_RULES
        source = (ROOT / "scripts" / "check_design.py").read_text()
        reported = set(re.findall(r"Finding\('([\w-]+)'", source)) | set(re.findall(r"add\('([\w-]+)'", source))
        self.assertGreaterEqual(len(reported), 5)
        self.assertLessEqual(reported, known)

    def test_messages_say_what_to_use(self):
        for rule in MODULE.LINE_RULES:
            with self.subTest(rule=rule.id):
                self.assertRegex(rule.message, r"用|走|放进")



PHONE = MODULE.PHONE
PHONE_PAGE = PHONE + "Chapters/ChaptersList.swift"


def phone_rules(path, source, keys=frozenset()):
    return [f.rule for f in MODULE.scan_swift(path, source, False, frozenset(keys))]


class PhoneTests(unittest.TestCase):
    def test_the_look_rules_hold_in_iphone_pages(self):
        cases = {
            "color-literal": "let c = UIColor(red: 1, green: 0, blue: 0, alpha: 1)\n",
            "system-color": "let c = UIColor.systemRed\n",
            "font-size": "let f = UIFont.systemFont(ofSize: 14)\n",
            "animation-literal": "withAnimation { open = true }\n",
            "raw-spinner": "ProgressView()\n",
            "corner-radius": "RoundedRectangle(cornerRadius: 9, style: .continuous)\n",
            "empty-state": "ContentUnavailableView(\"x\", systemImage: \"y\")\n",
            "ui-alert": "let a = UIAlertController(title: nil, message: nil, preferredStyle: .alert)\n",
            "log": "print(\"x\")\n",
            "silent-save": "try? context.save()\n",
        }
        for rule, source in cases.items():
            with self.subTest(rule=rule):
                self.assertIn(rule, phone_rules(PHONE_PAGE, source))

    def test_the_iphone_design_folder_may_style_but_never_define_colours(self):
        design = PHONE + "Design/Glass.swift"
        self.assertEqual(phone_rules(design, "let f = Font.system(size: 11)\nwithAnimation { x = 1 }\n"), [])
        self.assertEqual(phone_rules(design, "let c = Color(red: 1, green: 0, blue: 0)\n"), ["color-literal"])
        self.assertEqual(phone_rules(design, "extension Paper {\n}\n"), ["palette"])
        # The Mac's Design/ (Paper.swift) is where colours live.
        self.assertEqual(rules(APP + "Design/Paper.swift", "let c = Color(red: 1, green: 0, blue: 0)\n"), [])

    def test_pages_never_read_the_store_icloud_or_photos(self):
        cases = [
            "import SwiftData\n",
            "@preconcurrency import CloudKit\n",
            "import Photos\n",
            "@Environment(\\.modelContext) private var context\n",
            "let d = FetchDescriptor<MediaItem>()\n",
            "@Query var trips: [Trip]\n",
            "let c = CKContainer.default()\n",
            "let r = PHAsset.fetchAssets(with: nil)\n",
        ]
        for source in cases:
            with self.subTest(source=source):
                self.assertIn("phone-data", phone_rules(PHONE_PAGE, source))
        self.assertEqual(phone_rules(PHONE_PAGE, "import SwiftUI\nimport PhotosUI\nimport MomentsCore\n"), [])
        # App/ and Debug/ wire the data in.
        for folder in ("App/", "Debug/"):
            self.assertEqual(phone_rules(PHONE + folder + "Wiring.swift", "import SwiftData\nlet c = ModelContainer()\n"), [])
        # The Mac is not held to it.
        self.assertNotIn("phone-data", rules(APP + "Library/Screen.swift", "import SwiftData\n"))

    def test_shown_text_must_be_in_the_catalog(self):
        keys = {"Chapters", "%lld photos", "From %@", "Delete"}
        source = (
            'Text("Chapters")\n'
            'Text("\\(count) photos")\n'
            'Text("From \\(name)")\n'
            'Button("Delete") { }\n'
            'Text(verbatim: "debug-id")\n'
            'Text("·")\n'
            '// Text("Old words")\n'
            'let s = "Text(\\"inside a string\\")"\n'
            'Text(title)\n'
        )
        self.assertEqual(phone_rules(PHONE_PAGE, source, keys), [])
        cases = [
            'Text("Recently")\n',
            '.navigationTitle("Chaptres")\n',
            'Label("Share", systemImage: "square.and.arrow.up")\n',
            'Text("\\(count) things")\n',
            'let s = String(localized: "Nothing yet")\n',
        ]
        for source in cases:
            with self.subTest(source=source):
                found = MODULE.scan_swift(PHONE_PAGE, source, False, frozenset(keys))
                self.assertEqual([f.rule for f in found], ["phone-copy"])
                self.assertIn("add_translations.py", found[0].message)
        self.assertEqual(phone_rules(PHONE_PAGE, 'Text("Recently") // design-allow: phone-copy test only\n', keys), [])
        # The Mac's strings are extracted by Xcode and checked by macos.yml.
        self.assertEqual(rules(APP + "Library/Screen.swift", 'Text("Recently")\n'), [])

    def test_the_iphone_components_take_their_titles_from_the_catalog(self):
        keys = {"Done", "Shared"}
        self.assertEqual(phone_rules(PHONE_PAGE, 'PhoneGlassButton("Done") { }\nPhoneGlassChip("Shared")\n', keys), [])
        for source in ('PhoneGlassButton("Finish") { }\n', 'PhoneGlassChip("Sharing now")\n',
                       'PhoneSheet("Hello") { }\n', 'PhoneActionButton("Open Settings") { }\n',
                       'PhoneNotice("Sign in", symbol: "icloud")\n',
                       'PhoneNotice("Done", symbol: "icloud", message: Text("Sign in first"))\n'):
            with self.subTest(source=source):
                self.assertEqual(phone_rules(PHONE_PAGE, source, keys), ["phone-copy"])

    def test_iphone_text_follows_the_systems_text_styles(self):
        # The iPhone's styles differ in size, so pages may use the in-between ones.
        for source in ("Text(t).font(.footnote)\n", "Text(t).font(.subheadline.weight(.medium))\n",
                       "Text(t).font(.caption2)\n", "Text(t).font(PaperType.title)\n"):
            with self.subTest(source=source):
                self.assertNotIn("text-style", phone_rules(PHONE_PAGE, source))
        # Titles and serif text come only from PaperType.
        for source in ("Text(t).font(.largeTitle)\n", "Text(t).font(.title3)\n",
                       "Text(t).font(.system(.title2, weight: .bold))\n",
                       "Text(t).font(.system(.body, design: .serif))\n",
                       "Text(t).fontDesign(.serif)\n", "Text(t).font(.system(.body, design: .serif, weight: .bold))\n"):
            with self.subTest(source=source):
                self.assertIn("text-style", phone_rules(PHONE_PAGE, source))
        # The Mac keeps its four tiers.
        self.assertIn("text-style", rules(SCREEN, "Text(t).font(.footnote)\n"))
        # The iPhone's Design/ builds the tiers.
        self.assertEqual(phone_rules(PHONE + "Design/Glass.swift", "let f = Font.system(.title3, design: .serif)\n"), [])

    def test_iphone_sheets_may_use_either_shell(self):
        sheet = "struct ShareSheet: View {\n    var body: some View { EmptyView() }\n}\n"
        self.assertEqual(phone_rules(PHONE_PAGE, sheet), ["sheet-shell"])
        self.assertEqual(phone_rules(PHONE_PAGE, sheet + "let s = PhoneSheet(title: t) { }\n"), [])
        self.assertEqual(phone_rules(PHONE_PAGE, sheet + "let s = PaperSheet(title: t) { }\n"), [])
        self.assertEqual(phone_rules(PHONE_PAGE, sheet + "let s = PhoneNavigationSheet(path: $p) { }\n"), [])
        # The Mac still needs PaperSheet itself.
        self.assertIn("sheet-shell", rules(SCREEN, sheet + "let s = PhoneSheet(title: t) { }\n"))
        self.assertIn("sheet-shell", rules(SCREEN, sheet + "let s = PhoneNavigationSheet(path: $p) { }\n"))

    def test_the_new_rules_are_named_for_the_ui_spec(self):
        self.assertIn("ui-alert", MODULE.ui_rules())
        self.assertIn("color-literal", MODULE.ui_rules())
        self.assertNotIn("phone-data", MODULE.ui_rules())
        self.assertIn("phone-copy", MODULE.known_rules())


class PhoneGapTests(unittest.TestCase):
    def test_colours_that_follow_light_and_dark_go_around_paper(self):
        for source in ("let c = UIColor.secondarySystemBackground\n", "let c = UIColor.label\n",
                       "let c = Color(uiColor: .systemRed)\n", "let c = Color(.systemGray6)\n",
                       "let c = Color(UIColor.separator)\n"):
            with self.subTest(source=source):
                self.assertIn("system-color", phone_rules(PHONE_PAGE, source))
        self.assertEqual(phone_rules(PHONE_PAGE, "let c = Paper.ink\nlet l = label\n"), [])

    def test_every_way_into_the_store_icloud_or_photos(self):
        for source in ("import class CloudKit.CKShare\n", "let m = PHCachingImageManager()\n",
                       "let c = PHAssetCollection.self\n", "let s = CKShare.self\n",
                       "x.modelContainer(for: Trip.self)\n"):
            with self.subTest(source=source):
                self.assertIn("phone-data", phone_rules(PHONE_PAGE, source))
        self.assertEqual(phone_rules(PHONE_PAGE, "let f = PHPickerFilter.images\n"), [])

    def test_a_sheet_named_after_the_shell_does_not_exempt_itself(self):
        sheet = "struct ChapterPhoneSheet: View {\n    var body: some View { EmptyView() }\n}\n"
        self.assertEqual(phone_rules(PHONE_PAGE, sheet), ["sheet-shell"])


class PhoneCatalogTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def test_shown_text_is_looked_up_in_localizable_only(self):
        entry = {"localizations": {"de": {"stringUnit": {"value": "Kapitel"}},
                                   "zh-Hans": {"stringUnit": {"value": "篇章"}}}}
        self.fixture.write(APP + "Resources/Localizable.xcstrings",
                           json.dumps({"sourceLanguage": "en", "strings": {"Chapters": entry}}))
        self.fixture.write(APP + "Resources/InfoPlist.xcstrings",
                           json.dumps({"sourceLanguage": "en", "strings": {"Recent": entry}}))
        self.fixture.write(PHONE_PAGE, 'Text("Chapters")\nText("Recent")\n')
        self.fixture.commit("a page")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1, out)
        self.assertIn("「Recent」不在字串表里", out)
        self.assertNotIn("「Chapters」", out)

    def test_feature_catalogs_work_with_explicit_table_and_reject_mismatches(self):
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE)
        entry_loc = {"localizations": {"de": {"stringUnit": {"value": "Fertig"}},
                                       "zh-Hans": {"stringUnit": {"value": "完成"}}}}
        entry_tr = {"localizations": {"de": {"stringUnit": {"value": "Übersetzen"}},
                                      "zh-Hans": {"stringUnit": {"value": "翻译"}}}}
        entry_set = {"localizations": {"de": {"stringUnit": {"value": "Sprache"}},
                                       "zh-Hans": {"stringUnit": {"value": "语言"}}}}
        self.fixture.write(APP + "Resources/Localizable.xcstrings",
                           json.dumps({"sourceLanguage": "en", "strings": {"Done": entry_loc}}))
        self.fixture.write(APP + "Resources/Translation.xcstrings",
                           json.dumps({"sourceLanguage": "en", "strings": {"Translate": entry_tr}}))
        self.fixture.write(APP + "Resources/Settings.xcstrings",
                           json.dumps({"sourceLanguage": "en", "strings": {"Language": entry_set}}))
        self.fixture.write(PHONE_PAGE, (
            'Text("Done")\n'
            'Text("Translate", tableName: "Translation")\n'
            'let s1 = String(localized: "Translate", table: "Translation")\n'
            'let s2 = String(localized: "Translate", table: L10nTable.translation)\n'
            'Text("Language", tableName: L10nTable.settings)\n'
            'let r = LocalizedStringResource("Translate", table: "Translation")\n'
            'PhoneNotice("Done", symbol: "icloud", message: Text("Translate", tableName: "Translation"))\n'
        ))
        self.fixture.commit("uses feature catalogs cleanly")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 0, out)

        # Calling a feature-catalog key without tableName:/table: fails because SwiftUI
        # looks in Localizable.xcstrings by default; wrong table also fails.
        self.fixture.write(PHONE_PAGE, (
            'Text("Translate")\n'
            'Text("Done", tableName: "Translation")\n'
            'let s = String(localized: "Missing key", table: L10nTable.settings)\n'
        ))
        self.fixture.commit("wrong or missing table")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1, out)
        self.assertIn("「Translate」不在字串表里（Localizable.xcstrings）", out)
        self.assertIn("「Done」不在字串表里（Translation.xcstrings）", out)
        self.assertIn("「Missing key」不在字串表里（Settings.xcstrings）", out)
        self.assertIn("--table Settings", out)

    def test_feature_catalogs_are_checked_for_glossary_punctuation_and_languages(self):
        self.fixture.write(MODULE.COPY_SPEC, CatalogTests.GUIDE)
        bad_catalog = {
            "sourceLanguage": "en",
            "strings": {
                "Only German": {
                    "localizations": {
                        "de": {"stringUnit": {"value": "Nur Deutsch"}},
                    }
                },
                "Bad copy": {
                    "localizations": {
                        "de": {"stringUnit": {"value": "Kapitel"}},
                        "zh-Hans": {"stringUnit": {"value": "这个章节有3张,照片"}},
                    }
                },
            },
        }
        self.fixture.write(APP + "Resources/Translation.xcstrings", json.dumps(bad_catalog, ensure_ascii=False))
        self.fixture.commit("bad entries in feature catalog")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1, out)
        self.assertIn("Translation.xcstrings", out)
        self.assertIn("[catalog-languages]", out)
        self.assertIn("[glossary]", out)
        self.assertIn("[copy-punctuation]", out)


class PhoneBaselineTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.fixture = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def test_iphone_code_is_never_listed(self):
        self.fixture.write(PHONE_PAGE, 'func a() {\n    print("a")\n}\n')
        self.fixture.commit("an iPhone page that logs")
        code, out = self.fixture.run("--update")
        self.assertEqual(code, 1)
        self.assertIn("不能进旧问题名单", out)
        # Even a list edited by hand does not cover it.
        data = json.loads((self.fixture.root / MODULE.BASELINE).read_text())
        data["rules"].setdefault("log", {})[PHONE_PAGE] = 1
        self.fixture.write(MODULE.BASELINE, json.dumps(data))
        code, out = self.fixture.run()
        self.assertEqual(code, 1, out)
        self.assertIn("ChaptersList.swift:2:", out)
        self.fixture.commit("raise the list by hand")
        code, out = self.fixture.run("--base", "main")
        self.assertEqual(code, 1, out)
        self.assertIn("ChaptersList.swift:2:", out)


class VisionLaneRuleTests(unittest.TestCase):
    def test_flags_direct_focus_or_vision_outside_vision_lane(self):
        bad = (
            "func run(image: CGImage) async {\n"
            "    _ = await Task.detached { ChapterCoverLooks.focus(of: image) }.value\n"
            "}\n"
        )
        self.assertEqual(rules(APP + "Timeline/ChapterShelf.swift", bad), ["vision-lane"])

        bad_handler = (
            "func run(image: CGImage) {\n"
            "    let h = VNImageRequestHandler(cgImage: image, options: [:])\n"
            "}\n"
        )
        self.assertEqual(rules(PHONE + "App/SomeHelper.swift", bad_handler), ["vision-lane"])

    def test_allows_calls_inside_vision_lane_run(self):
        good = (
            "func run(image: CGImage) async -> CoverFocus? {\n"
            "    await VisionLane.run {\n"
            "        ChapterCoverLooks.focus(of: image)\n"
            "    }\n"
            "}\n"
        )
        self.assertEqual(rules(APP + "Timeline/ChapterShelf.swift", good), [])

        good_parenthesized = (
            "func run(image: CGImage) async -> CoverFocus? {\n"
            "    await VisionLane.run({\n"
            "        ChapterCoverLooks.focus(of: image)\n"
            "    })\n"
            "}\n"
        )
        self.assertEqual(rules(APP + "Timeline/ChapterShelf.swift", good_parenthesized), [])

        worker = (
            "func score(image: CGImage) {\n"
            "    let h = VNImageRequestHandler(cgImage: image, options: [:])\n"
            "}\n"
        )
        self.assertEqual(rules(APP + "Timeline/ChapterCoverLooks.swift", worker), [])


if __name__ == "__main__":
    unittest.main()
