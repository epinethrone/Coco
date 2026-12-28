"""Portable profile-family contract and negative controls.

This is deliberately a narrow source contract, not a Swift compiler or
a substitute for rendered iOS tests. The approved shell owns styling;
tabs choose content, selected state and semantic indicators only.
"""
import json
from pathlib import Path
import re
import unittest

from validate_ios import UI_TESTS

ROOT = Path(__file__).resolve().parents[1]
PROFILE = ROOT / "Hermes/ProfileView.swift"
NATIVE = (
    "testProfileTabsShareActivityChrome",
    "testUnifiedProfileDetailSheetGeometry",
)
TABS = ("activity", "permissions", "computer", "scheduled", "identity")

# Preserve strings while stripping comments. The checked Swift constructs
# use ordinary strings; this is intentionally not a general Swift lexer.
LEX = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\n]*')


def compact(source, *, strings=True):
    def replace(match):
        value = match.group()
        return value if strings and value.startswith('"') else " "
    return re.sub(r"\s+", "", LEX.sub(replace, source))


def profile_part(source):
    start = source.index("struct ProfileView: View {")
    end = source.index("struct PermissionSettingsView: View {", start)
    return source[start:end]


def check(source, editor):
    """Report each violated invariant, independently of the test runner."""
    issues = []
    def require(ok, rule, detail):
        if not ok:
            issues.append(f"{rule}: {detail}")

    try:
        raw = profile_part(source)
    except ValueError:
        return ["PROFILE-SHELL-01: Shared ProfileView not found; review architectural changes explicitly."]
    code = compact(raw)
    bare = LEX.sub(" ", raw)

    # Strip the only authorized uses of selection state before checking
    # every remaining token, including aliases and helper methods.
    allowed = (
        r"@State\s+private\s+var\s+tab\s*:\s*ProfileTab\s*=\s*\.activity",
        r"\btab\s*=\s*\.permissions\b",
        r"\btab\s*=\s*item\b",
        r"\.selectedCapsule\s*\(\s*tab\s*==\s*item\s*,\s*fill\s*:\s*Color\.activitySelection\s*\)",
        r"\.accessibilityAddTraits\s*\(\s*tab\s*==\s*item\s*\?\s*\[\.isSelected\]\s*:\s*\[\]\s*\)",
        r"\bswitch\s+tab\b",
    )
    for pattern in allowed:
        bare = re.sub(pattern, " ", bare)
    require(not re.search(r"\btab\b|\$tab\b", bare),
            "PROFILE-SHELL-01", "Tab selection may dispatch content or selected state only; no tab-dependent styling or aliases.")
    # Keep one route for each tab and nothing else in the dispatcher.
    dispatch = "switchtab{" + "".join(f"case.{x}:{x}Page" for x in TABS) + "}"
    require(dispatch in code and code.count("switchtab{") == 1,
            "PROFILE-SHELL-02", "All five tabs must return only their page content through the shared dispatcher.")
    layout = compact("""
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    header(topInset: topInset)
                    tabBar
                    ScrollView {
                        page
                            .padding(.horizontal, 16)
                            .padding(.top, 20)
                            .padding(.bottom, 30)
                    }
                    .softVerticalScrollEdge()
                }
            }
        }
        """)
    require(code.count(layout) == 1 and code.count("header(topInset:topInset)") == 1
            and code.count(".background(Color.activityPage)") == 1,
            "PROFILE-SHELL-03", "Keep one header, tab bar, scrolling body, shared margins and Activity canvas.")
    # The approved Activity metrics are independent of selection.
    header = code.split("privatefuncheader(topInset:CGFloat)->someView{", 1)[-1].split("staticfuncshowsResponding", 1)[0]
    for token in (
        ".padding(.top,topInset+4)", ".frame(width:88,height:88)",
        ".padding(.top,-40)", ".font(.title2.weight(.semibold))",
        '.accessibilityIdentifier("profile.header.name")',
    ):
        require(token in header, "PROFILE-SHELL-04", f"Preserve Activity header geometry: {token}")
    tabs = code.split("privatevartabBar:someView{", 1)[-1].split("privatevarpage:someView{", 1)[0]
    require("ForEach(ProfileTab.allCases,id:\\.self)" in tabs
            and ".selectedCapsule(tab==item,fill:Color.activitySelection)" in tabs
            and ".background{Capsule().fill(Color.activityTabs)}" in tabs
            and ".frame(height:40)" in tabs
            and ".padding(5)" in tabs and ".padding(.horizontal,16).padding(.top,16)" in tabs
            and "Color.selectionSurface" not in tabs and ".strokeBorder(" not in tabs
            and ".shadow(" not in tabs,
            "PROFILE-SHELL-05", "Use one tab capsule, selection token, spacing and row height.")
    # The Permissions notification dot/accessibility announcement are
    # semantic content, not an alternate shape, palette or layout.
    tab_source = raw.split("private var tabBar: some View", 1)[-1].split("private var page: some View", 1)[0]
    tab_bare = LEX.sub(" ", tab_source)
    for allowed_use in (
        r"\bitem\s+in\b", r"\btab\s*=\s*item\b",
        r"\.selectedCapsule\s*\(\s*tab\s*==\s*item\s*,\s*fill\s*:\s*Color\.activitySelection\s*\)",
        r"\.accessibilityAddTraits\s*\(\s*tab\s*==\s*item\s*\?\s*\[\.isSelected\]\s*:\s*\[\]\s*\)", r"\bitem\.(?:icon|title)\b",
        r"\bitem\s*==\s*\.permissions\s*&&\s*chat\.parkedApprovalCount\s*>\s*0",
    ):
        tab_bare = re.sub(allowed_use, " ", tab_bare)
    require(not re.search(r"\bitem\b", tab_bare), "PROFILE-SHELL-06",
            "A tab item may select its icon, title, selected state or approval notification; never a separate tab style.")
    # One sheet, navigation stack and detail binding for all routes.
    require(code.count(".sheet(") == 1 and code.count(".sheet(item:$detail)") == 1
            and ".fullScreenCover(" not in code and code.count("NavigationStack{") == 1
            and ".presentationDetents([.large])" in code
            and ".presentationDragIndicator(.hidden)" in code
            and ".presentationCornerRadius(36)" in code
            and ".presentationBackground(Self.cardBackground)" in code
            and "detailContent(presentation)" in code and "detailBadge(presentation.route)" in code
            and "CloseCircleButton(font:.system(size:17,weight:.medium))" in code,
            "PROFILE-SHEET-01", "All detail routes use Activity's single large sheet, shared badge and circular close.")
    require("structIdentityEditor:View{" in compact(editor)
            and "NavigationStack{" not in compact(editor.split("struct IdentityEditor: View {", 1)[-1])
            and ".sheet(" not in compact(editor.split("struct IdentityEditor: View {", 1)[-1]),
            "PROFILE-SHEET-02", "SOUL/MEMORY are content inside the common sheet, not separate presentations.")
    return issues


class ProfileDesignTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PROFILE.read_text(encoding="utf-8")
        cls.editor = (ROOT / "Hermes/StepDetailViews.swift").read_text(encoding="utf-8")

    def test_production_profile_obeys_contract(self):
        self.assertEqual(check(self.source, self.editor), [])

    def test_original_tab_regressions_are_rejected_individually(self):
        mutations = (
            (".background(Color.activityPage)", ".background(tab == .activity ? Color.activityPage : Self.cardBackground)"),
            ("topInset + 4", "topInset + (tab == .activity ? 4 : 10)"),
            (".frame(width: 88, height: 88)", ".frame(width: tab == .activity ? 88 : 96, height: tab == .activity ? 88 : 96)"),
            (".padding(.top, -40)", ".padding(.top, tab == .activity ? -40 : 2)"),
            (".font(.title2.weight(.semibold))", ".font(tab == .activity ? .title2.weight(.semibold) : .title.weight(.bold))"),
            ("page\n                            .padding(.horizontal, 16)", "page\n                            .padding(.horizontal, tab == .activity ? 16 : 20)"),
            ("fill: Color.activitySelection", "fill: tab == .activity ? Color.activitySelection : Color.selectionSurface"),
            (".fill(Color.activityTabs)", ".fill(tab == .activity ? Color.activityTabs : Color.page)"),
            ("case .working:", "case .working where tab == .activity:"),
        )
        for before, after in mutations:
            with self.subTest(regression=after):
                self.assertIn(before, self.source, "Negative control must exercise actual production source")
                mutated = self.source.replace(before, after, 1)
                self.assertTrue(any(x.startswith("PROFILE-SHELL-") for x in check(mutated, self.editor)))

    def test_rejects_alias_route_divergence_and_per_item_style(self):
        mutations = (
            ("header(topInset: topInset)", "header(topInset: tab == .activity ? topInset : 0)"),
            ("case .permissions: permissionsPage", "case .permissions: permissionsPage.background(Color.page)"),
            ("private var tabBar: some View {", "private var tabBar: some View {\n        let isActivity = tab == .activity"),
            ("fill: Color.activitySelection", "fill: item == .activity ? Color.activitySelection : Color.page"),
            (".frame(height: 40)", ".frame(height: 32)"),
            (".frame(height: 40)", ".frame(height: tab == item ? 40 : 32)"),
            (".frame(height: 40)", ".frame(height: 40).opacity(tab == item ? 1 : 0.7)"),
        )
        for before, after in mutations:
            with self.subTest(regression=after):
                self.assertIn(before, self.source)
                self.assertTrue(check(self.source.replace(before, after, 1), self.editor))

    def test_rejects_split_detail_sheets(self):
        for before, after in (
            (".presentationDetents([.large])", ".presentationDetents([.fraction(0.82), .large])"),
            (".presentationDragIndicator(.hidden)", ".presentationDragIndicator(.visible)"),
            (".presentationCornerRadius(36)", ".presentationCornerRadius(20)"),
            (".sheet(item: $detail)", ".sheet(item: $activityItem)"),
            (".sheet(item: $detail)", ".sheet(item: $otherDetail) { Text(\"Other\") }\n        .sheet(item: $detail)"),
        ):
            with self.subTest(regression=after):
                self.assertIn(before, self.source)
                self.assertTrue(any(x.startswith("PROFILE-SHEET-") for x in check(self.source.replace(before, after, 1), self.editor)))

    def test_rejects_nested_identity_stack(self):
        editor = self.editor.replace("struct IdentityEditor: View {", "struct IdentityEditor: View {\nvar other: some View { NavigationStack { Text(\"Other\") } }", 1)
        self.assertTrue(any(x.startswith("PROFILE-SHEET-02") for x in check(self.source, editor)))

    def test_native_visual_checks_are_registered(self):
        native = (ROOT / "HermesUITests/HermesUITests.swift").read_text(encoding="utf-8")
        contract = json.loads((ROOT / "scripts/quality-contract.json").read_text(encoding="utf-8"))
        for test in NATIVE:
            self.assertIn(f"func {test}(", native)
            self.assertIn(test, UI_TESTS)
            self.assertIn(f"HermesUITests/{test}", contract["requiredTests"])
            self.assertNotIn(f"HermesUITests/{test}", contract["allowedSkips"])


if __name__ == "__main__":
    unittest.main()
