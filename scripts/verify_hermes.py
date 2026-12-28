#!/usr/bin/env python3
"""Hermes regression gate. Standard library only. Run on an isolated iOS simulator.
A static pass is not iOS acceptance. A simulator pass is not device acceptance.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from collections import Counter

HERE = Path(__file__).resolve().parent
PROTECTED = ('AGENTS.md', 'HermesTests', 'HermesUITests', 'Hermes.xcodeproj',
             'scripts/verify_hermes.py', 'scripts/quality-contract.json',
             'docs/quality-gate.md', 'docs/chat-activity-fidelity-review.md', 'docs/desktop-parity-review.md')
ROOT_SOURCE = 'Hermes/RootView.swift'
SIDE_SOURCE = 'Hermes/SidePanel.swift'


SWIFT_LEX = re.compile(
    r'(#+)"""[\s\S]*?"""\1'
    r'|"""[\s\S]*?"""'
    r'|(#+)"(?:(?!"\2)[^\n])*?"\2'
    r'|"(?:\\.|[^"\\\n])*"'
    r'|/\*[\s\S]*?\*/'
    r'|//[^\n]*'
)


def strip_swift_comments(text):
    def keep_strings(match):
        value = match.group()
        return value if value[0] in '"#' else ('\n' * value.count('\n') + ' ')
    return SWIFT_LEX.sub(keep_strings, text)


def compact_swift(text):
    # Narrow source contracts, not a general Swift parser. Remove comments and
    # strings so a commented-out API or an explanatory string cannot satisfy a rule.
    return re.sub(r'\s+', '', SWIFT_LEX.sub(' ', text))


def collect_swift_tests(root):
    """Collect Swift XCTest and Swift Testing identifiers across HermesTests and HermesUITests."""
    found = {'HermesTests': set(), 'HermesUITests': set()}
    type_re = re.compile(
        r'^(?:@[A-Za-z0-9_().\s]+\s+)?(?:final\s+|public\s+|internal\s+|private\s+|fileprivate\s+)?(?:class|struct|actor|extension)\s+([A-Za-z_][A-Za-z0-9_]*)'
    )
    fn_re = re.compile(r'\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>)?\s*\(')
    for target in ('HermesTests', 'HermesUITests'):
        folder = root / target
        if not folder.exists():
            continue
        for path in sorted(folder.rglob('*.swift')):
            raw = path.read_text(encoding='utf-8')
            src = SWIFT_LEX.sub(lambda m: '\n' * m.group().count('\n') + ' ', raw)
            stack, depth, pending_type, in_at_test = [], 0, None, False
            for line in src.splitlines():
                s = line.strip()
                m_type = type_re.match(s)
                if m_type:
                    pending_type = m_type.group(1)
                if re.search(r'@Test\b', s):
                    in_at_test = True
                m_fn = fn_re.search(s)
                if m_fn and stack:
                    fn_name = m_fn.group(1)
                    if fn_name.startswith('test') or in_at_test:
                        found[target].add(f'{stack[-1][0]}/{fn_name}')
                    in_at_test = False
                elif m_fn:
                    in_at_test = False
                for ch in s:
                    if ch == '{':
                        depth += 1
                        if pending_type is not None:
                            stack.append((pending_type, depth))
                            pending_type = None
                    elif ch == '}':
                        if stack and stack[-1][1] == depth:
                            stack.pop()
                        depth = max(0, depth - 1)
    return found


def contract_issues(root, contract, *, swift_tests=None, ui_gate_tests=None):
    """Static quality-contract integrity: catch renamed, deleted, duplicated, or uncontracted tests in preflight."""
    issues = []
    required = list(contract.get('requiredTests', []))
    allowed = list(contract.get('allowedSkips', []))
    dup_req = sorted(name for name, count in Counter(required).items() if count > 1)
    dup_skip = sorted(name for name, count in Counter(allowed).items() if count > 1)
    overlap = sorted(set(required) & set(allowed))
    if dup_req or dup_skip or overlap:
        issues.append(
            f'CONTRACT-01: quality-contract.json has duplicates/overlap: '
            f'dup_required={dup_req}, dup_allowedSkips={dup_skip}, overlap={overlap}'
        )
    discovered = swift_tests if swift_tests is not None else collect_swift_tests(root)
    all_tests = discovered['HermesTests'] | discovered['HermesUITests']
    missing_req = [name for name in required if name not in all_tests]
    missing_skip = [name for name in allowed if name not in all_tests]
    if missing_req or missing_skip:
        issues.append(
            f'CONTRACT-02: quality-contract.json references missing Swift tests: '
            f'missing_required={missing_req}, missing_allowedSkips={missing_skip}'
        )
    accounted = set(required) | set(allowed)
    uncontracted_ui = sorted(name for name in discovered['HermesUITests'] if name not in accounted)
    if uncontracted_ui:
        issues.append(
            f'CONTRACT-03: HermesUITests methods missing from quality-contract.json: {uncontracted_ui}'
        )
    if ui_gate_tests is None:
        validate_path = root / 'scripts' / 'validate_ios.py'
        if validate_path.exists():
            src = validate_path.read_text(encoding='utf-8')
            m = re.search(r'UI_TESTS\s*=\s*\(([^)]*)\)', src, re.S)
            ui_gate_tests = re.findall(r'"(test[A-Za-z0-9_]+)"', m.group(1)) if m else []
        else:
            ui_gate_tests = []
    req_set = set(required)
    skip_set = set(allowed)
    bad_ui_gate = [
        f'HermesUITests/{name}' for name in ui_gate_tests
        if f'HermesUITests/{name}' not in discovered['HermesUITests']
        or f'HermesUITests/{name}' not in req_set
        or f'HermesUITests/{name}' in skip_set
    ]
    if bad_ui_gate:
        issues.append(
            f'CONTRACT-04: validate_ios.py UI_TESTS not backed by required HermesUITests: {bad_ui_gate}'
        )
    return issues


SIMULATOR_SIGNING_ARGS = (
    'CODE_SIGNING_ALLOWED=YES',
    'CODE_SIGN_IDENTITY=-',
    'CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES',
)


def validate_destination(destination):
    if not destination or 'platform=iOS Simulator' not in destination or 'id=' not in destination:
        raise ValueError('Specify an isolated simulator using --destination "platform=iOS Simulator,id=UUID". Never run fixtures against a real user device.')
    m = re.search(r'id=([^,\s]+)', destination)
    if not m or not re.fullmatch(r'[0-9A-F-]+', m.group(1)):
        raise ValueError(f'Simulator destination id must be an uppercase UUID for Xcode destination matching: {destination}')


def source_issues(root, read=None):
    read = read or (lambda path: (root / path).read_text(encoding='utf-8'))
    issues = []
    side = compact_swift(read(SIDE_SOURCE))
    window = compact_swift(read(ROOT_SOURCE))

    def require(condition, rule, detail):
        if not condition:
            issues.append(f'{rule}: {detail}')

    require('.safeAreaBar(edge:.bottom' in side and '.scrollEdgeEffectStyle(.soft,for:.bottom)' in side,
            'UI-EDGE-01', 'SidePanel must use the approved native soft bottom scroll edge and safeAreaBar. Do not substitute a tinted material rectangle; see docs/quality-gate.md.')
    require('.bottomEdgeFade()' not in side and 'Rectangle().fill(.ultraThinMaterial)' not in side,
            'UI-EDGE-02', 'SidePanel contains the old masked material panel. It tinted the empty dark footer; remove the redundant rectangular background.')
    require('.gesture(SidebarDismissPan(' in window and 'dismissalDrag(' not in window,
            'UI-PAN-01', 'Keep the approved stationary native dismissal recognizer, not the rejected transparent full-screen drag overlay.')
    require('pan.translation(in:coordinateView).x' in window and 'pan.view?.window??pan.view' in window,
            'UI-PAN-02', 'Use the stationary window coordinate reference for cumulative translation. Moving-local coordinates caused oscillation.')
    require('ifprogress>0{Color.clear.contentShape(Rectangle()).gesture(' not in window,
            'UI-PAN-03', 'A full-screen hit-testing overlay consumes sidebar taps and disrupts the opening gesture.')
    require('.gesture(panelDrag(width:panelWidth,opening:true))' in window,
            'UI-PAN-04', 'Preserve the accepted edge-opening path. Changes require a new approved interaction baseline.')
    require('Self.sidebarPreviewProgress' in window and 'sidebarPreviewApplied' in window,
            'TEST-FIXTURE-01', 'The 0/0.5/1 geometry fixture is disconnected. Screenshots without actual displacement are not evidence.')
    require('streamTick' not in compact_swift(read('Hermes/Backend/HermesChat.swift')),
            'PERF-STREAM-01', 'Do not reintroduce the global streamTick invalidation. Use the existing chat-local pulse.')
    media = compact_swift(read('Hermes/AttachmentImages.swift'))
    require('cache.totalCostLimit=Self.costLimit' in media and 'staticletcostLimit=64<<20' in media
            and 'Int(min(UInt64(24<<20),max(UInt64(8<<20),availableBytes/8)))' in media
            and 'Self.cost(image)>budget/2' in media
            and 'recoverableKeys.append(key)}trimRecoverableImages(to:budget)}' in media,
            'MEDIA-MEM-01', 'Keep the 64 MiB advisory ceiling and adaptive 8–24 MiB recoverable budget, including per-entry admission and trimming. Not a process-memory ceiling.')
    insertions = re.findall(r'cache\.setObject\(image,forKey:[^)]*', media)
    require(bool(insertions) and all(',cost:Self.cost(image' in call for call in insertions),
            'MEDIA-MEM-02', 'Every image cache insertion must supply a decoded-byte cost.')
    header = compact_swift(read('Hermes/Chrome.swift'))
    require('@StateprivatevarportraitOpacity:Double=0' in header and '@StateprivatevartitleVisible=true' in header,
            'UI-HEADER-01', 'The chat avatar must start hidden, before any asynchronous entrance task. Do not restore the startup flash.')
    profile = read('Hermes/ProfileView.swift')
    profile_header = profile.split('private var presenceStatus:', 1)[-1].split('private var tabBar:', 1)[0]
    require('Image(systemName: "keyboard")' in profile_header and 'Text(LiveStatus.responding)' in profile_header
            and 'presence.liveStep' not in compact_swift(profile_header)
            and 'WorkingDots(' not in compact_swift(profile_header),
            'UI-PROFILE-01', 'Preserve the stationary keyboard and is responding in the profile header. Live operation narration belongs to the chat pill, not the profile header.')
    require('ifactivity.showsActivityMotion{' in compact_swift(profile)
            and 'ifactivity.showsActivityMotion,' in compact_swift(read('Hermes/ActivityViews.swift')),
            'UI-ACTIVITY-01', 'Activity list/detail motion must use the shared active-execution policy; paused and finished work must not animate.')
    chat = compact_swift(read('Hermes/Backend/HermesChat.swift'))
    pill = chat.split('privatefuncapplyLiveLabel(', 1)[-1].split('funccurrentStatusLine(', 1)[0]
    require('liveStep=label' in pill and 'liveLabel=' not in pill,
            'UI-ACTIVITY-02', 'Do not mirror the held chat pill into Activity records. Activity owns its own projection.')
    require('.sheet(item:$modelPresentation)' in window and 'showModelPicker' not in window
            and 'iflettarget=modelTarget' not in window,
            'UI-MODEL-01', 'Model picker presentation must have one item source of truth. A Boolean with optional target can present an empty page.')
    require('.sheet(item:$modelPresentation){presentationinConversationModelPicker(load:presentation.load,select:presentation.select)}' in window,
            'UI-MODEL-02', 'Present the native model-picker shell from the captured item immediately, not after fetching the catalog.')
    reveal = compact_swift(read('Hermes/StreamingText.swift'))
    body = compact_swift(read('Hermes/MessageBody.swift'))
    settings = read('Hermes/SettingsCore.swift')
    require('revealHaptics' not in reveal and 'revealHaptics' not in settings,
            'UI-HAPTIC-01', 'Reply haptics are default, frame-driven behavior; do not restore the app-specific preference.')
    require('revealed:frame.count' in body and 'now:frame.now' in body and 'RevealFrameDriver(box:box,frame:frame' in body,
            'UI-REVEAL-01', 'Use the same reveal-frame sample for text prefix, opacity and feedback; separate clocks can desynchronize bubble growth.')
    # Native iOS 27 tab labels and finite sidebar settlement.
    require('Image(uiImage:item.outlineImage).accessibilityLabel(item.title)' in window,
            'UI-TAB-01', 'Native TabView labels must expose .accessibilityLabel(item.title) for reliable tab selection and accessibility.')
    toggle_panel = window.split('privatefunctogglePanel(){', 1)[-1].split('privatefuncpanelDrag(', 1)[0]
    panel_drag = window.split('privatefuncpanelDrag(', 1)[-1].split('privatefunchandleDismissal(', 1)[0]
    settle_dismissal = window.split('privatefuncsettleDismissal(close:Bool){', 1)[-1].split('privatefunc', 1)[0]
    require('withAnimation(reduceMotion?nil:.easeOut(duration:' in toggle_panel
            and '.panel' not in toggle_panel
            and 'withAnimation(reduceMotion?nil:.easeOut(duration:' in panel_drag
            and '.panel' not in panel_drag
            and 'withAnimation(reduceMotion?nil:.easeOut(duration:duration))' in settle_dismissal
            and '.smooth(' not in settle_dismissal,
            'UI-PAN-05', 'Sidebar open/close/dismissal settlement must use finite .easeOut animations respecting reduceMotion, not open-ended springs.')
    # Offline fixture isolation across connection, DEBUG harness, and layout switching.
    conn = compact_swift(read('Hermes/Backend/HermesConnection.swift'))
    require('init(loadSavedServer:Bool=true,installationVault:InstallationVault?=nil,offlineFixture:Bool=false)' in conn
            and 'if!offlineFixture,loadSavedServer,lettext=Keychain.string(forKey:Self.storageKey)' in conn
            and 'if!offlineFixture{startHeartbeat()}' in conn
            and conn.count('guard!offlineFixtureelse{throwHermesFailure.failure()}') >= 3
            and conn.count('guard!offlineFixtureelse{returnfalse}') >= 2
            and 'guard!offlineFixture,server!=nil,!manuallyDisconnectedelse{return}' in conn
            and 'guard!offlineFixture,letdata=try?JSONEncoder().encode(record)' in conn
            and 'guard!offlineFixture,varstored=server,state!=.connectingelse{return}' in conn,
            'FIXTURE-ISO-01', 'HermesConnection must fence offlineFixture across Keychain init/persist, heartbeat, mutations, connect, probe, and signedRequest.')
    harness_raw = strip_swift_comments(read('Hermes/DebugHarness.swift'))
    harness_code = compact_swift(read('Hermes/DebugHarness.swift'))
    require(harness_raw.lstrip().startswith('#if DEBUG') and harness_raw.rstrip().endswith('#endif')
            and 'ProcessInfo.processInfo.arguments' in harness_code
            and 'UserDefaults.standard.bool(forKey: "uiHarness")' not in harness_raw
            and 'HermesConnection(loadSavedServer:false,offlineFixture:true)' in harness_code
            and '"UITestTranscript-" + UUID().uuidString' in harness_raw
            and 'AttachmentImages.shared.fetchResult={_,_in.unavailable}' in harness_code
            and 'AttachmentImages.shared.fetchFile={_,_in.nil}' not in harness_code
            and 'AttachmentImages.shared.fetchFile={_,_innil}' in harness_code,
            'FIXTURE-ISO-02', 'DebugHarness must stay #if DEBUG fenced, read -uiHarness from launch arguments, use an offlineFixture connection, isolate per-launch caches, and fence AttachmentImages by default.')
    switch_body = chat.split('funcswitchForLayoutTest(', 1)[-1].split('#endif', 1)[0]
    idx_stored = switch_body.find('storedKey=id')
    idx_runtime = switch_body.find('runtimeID=id')
    idx_cached = switch_body.find('showCached(')
    require(0 <= idx_stored < idx_cached and 0 <= idx_runtime < idx_cached,
            'FIXTURE-ISO-03', 'HermesChat.switchForLayoutTest must assign storedKey and runtimeID before calling showCached so the outgoing queue and cache restore under the new conversation.')
    project = read('Hermes.xcodeproj/project.pbxproj')
    # This project has explicit app source entries and synchronized test groups.
    # Compare current source basenames with the actual Sources phase. This is
    # an orphan/duplicate detector, not a full OpenStep project-file parser.
    phase = project.split('/* Begin PBXSourcesBuildPhase section */', 1)
    require(len(phase) == 2, 'SOURCE-02', 'Cannot inspect the Xcode Sources phase; review project-format changes.')
    if len(phase) == 2:
        names = Counter(re.findall(r'/\* ([^*/]+\.swift) in Sources \*/', phase[1].split('/* End PBXSourcesBuildPhase section */', 1)[0]))
        disk = Counter(path.name for path in (root / 'Hermes').rglob('*.swift'))
        require(names == disk, 'SOURCE-03', f'App Swift source membership mismatch: uncompiled/duplicate={dict(disk - names)}, missing={dict(names - disk)}. Confirm Xcode target membership.')
    obsolete = root / 'Hermes.xcodeproj' / 'HermesApp.swift'
    require(not obsolete.exists(), 'SOURCE-01', 'Obsolete uncompiled HermesApp.swift inside the Xcode project bundle must not return.')
    return issues


def canon(identifier):
    return identifier.removesuffix('()').replace('.', '/').strip('/')


def matches(identifier, expected):
    identifier, expected = canon(identifier), canon(expected)
    return identifier == expected or identifier.endswith('/' + expected)


def test_cases(document):
    """Use xcresulttool's structured test tree, never log lines or test counts alone."""
    cases = []

    def walk(node, parents=()):
        if not isinstance(node, dict):
            raise ValueError('Malformed xcresult test node')
        ident = node.get('nodeIdentifier')
        kind = node.get('nodeType')
        if kind == 'Test Case':
            if not isinstance(ident, str) or not ident:
                raise ValueError('Test Case is missing nodeIdentifier; cannot prove its identity')
            full = ident if '/' in ident else '/'.join((*parents, ident))
            cases.append((full, node.get('result', 'Unknown')))
            # Parent Test Case result includes its parameterized instances.
            # Inspect any nested Test Cases too; do not discard failures.
        new = parents
        if kind == 'Test Suite' and isinstance(ident, str):
            new = (*parents, ident)
        for child in node.get('children', []):
            walk(child, new)

    nodes = document.get('testNodes')
    if not isinstance(nodes, list):
        raise ValueError('xcresulttool did not return a testNodes array')
    for node in nodes:
        walk(node)
    return cases


def result_issues(document, contract):
    cases = test_cases(document)
    failures = []
    if not cases:
        return ['TEST-RESULT-01: no executed test cases in result bundle']
    for required in contract['requiredTests']:
        outcomes = [status for name, status in cases if matches(name, required)]
        if not outcomes:
            failures.append(f'TEST-MISSING: {required} did not appear in the result bundle')
        elif any(status != 'Passed' for status in outcomes):
            failures.append(f'TEST-NOT-PASSED: {required}: {outcomes!r}')
    for name, status in cases:
        if status == 'Passed':
            continue
        if status == 'Skipped' and any(matches(name, allowed) for allowed in contract['allowedSkips']):
            print(f'CONDITIONAL SKIP (not verified): {name}')
            continue
        failures.append(f'TEST-FAIL: {name}: {status}')
    return failures


def fingerprint(root):
    digest = hashlib.sha256()
    for parent in ('Hermes', 'HermesTests', 'HermesUITests', 'Hermes.xcodeproj'):
        for path in sorted((root / parent).rglob('*')):
            if not path.is_file() or 'xcuserdata' in path.parts or path.name in ('.DS_Store',):
                continue
            if path.suffix == '.xcuserstate':
                continue
            digest.update(str(path.relative_to(root)).encode())
            digest.update(b'\0')
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def protect(root, ref):
    if not ref:
        print('UNPINNED CANDIDATE: protected test/contract review is still required.')
        return []
    cmd = ['git', '-C', str(root)]
    subprocess.run(cmd + ['rev-parse', '--verify', f'{ref}^{{commit}}'], check=True, stdout=subprocess.DEVNULL)
    changed = subprocess.check_output(cmd + ['diff', '--name-status', ref, '--', *PROTECTED], text=True)
    new = subprocess.check_output(cmd + ['ls-files', '--others', '--exclude-standard', '--', *PROTECTED], text=True)
    if changed.strip() or new.strip():
        return [f'TEST-INTEGRITY: protected tests, scheme or gate changed from {ref}. User review required.\n{changed}{new}']
    return []


def mutation_checks(root):
    base = {path: (root / path).read_text() for path in (ROOT_SOURCE, SIDE_SOURCE, 'Hermes/Backend/HermesChat.swift', 'Hermes/Backend/HermesConnection.swift', 'Hermes/DebugHarness.swift', 'Hermes/AttachmentImages.swift', 'Hermes/Chrome.swift', 'Hermes/ProfileView.swift', 'Hermes/ActivityViews.swift', 'Hermes/StreamingText.swift', 'Hermes/MessageBody.swift', 'Hermes/SettingsCore.swift', 'Hermes.xcodeproj/project.pbxproj')}
    mutations = [
        (SIDE_SOURCE, '.scrollEdgeEffectStyle(.soft, for: .bottom)', '// .scrollEdgeEffectStyle(.soft, for: .bottom)', 'UI-EDGE-01'),
        (SIDE_SOURCE, '.safeAreaBar(edge: .bottom, spacing: 0)', '.background { Rectangle().fill(.ultraThinMaterial).bottomEdgeFade() }\n.safeAreaBar(edge: .bottom, spacing: 0)', 'UI-EDGE-02'),
        (ROOT_SOURCE, '.gesture(SidebarDismissPan(', '.gesture(dismissalDrag(', 'UI-PAN-01'),
        (ROOT_SOURCE, 'pan.translation(in: coordinateView).x', 'pan.translation(in: pan.view).x', 'UI-PAN-02'),
        (ROOT_SOURCE, 'let preview = Self.sidebarPreviewProgress', 'let preview = Optional<CGFloat>(0)', 'TEST-FIXTURE-01'),
        ('Hermes/Backend/HermesChat.swift', 'final class HermesChat: ObservableObject {', 'final class HermesChat: ObservableObject {\n@Published var streamTick = 0', 'PERF-STREAM-01'),
        ('Hermes/AttachmentImages.swift', 'cache.totalCostLimit = Self.costLimit', '// cache.totalCostLimit = Self.costLimit', 'MEDIA-MEM-01'),
        ('Hermes/AttachmentImages.swift', 'static let costLimit = 64 << 20', 'static let costLimit = 128 << 20', 'MEDIA-MEM-01'),
        ('Hermes/AttachmentImages.swift', 'UInt64(24 << 20)', 'UInt64(48 << 20)', 'MEDIA-MEM-01'),
        ('Hermes/AttachmentImages.swift', 'Self.cost(image) > budget / 2', 'Self.cost(image) > budget', 'MEDIA-MEM-01'),
        ('Hermes/AttachmentImages.swift', 'trimRecoverableImages(to: budget)\n    }', 'trimRecoverableImages(to: Self.costLimit)\n    }', 'MEDIA-MEM-01'),
        ('Hermes/AttachmentImages.swift', ', cost: Self.cost(image)', '', 'MEDIA-MEM-02'),
        ('Hermes/Chrome.swift', '@State private var portraitOpacity: Double = 0', '@State private var portraitOpacity: Double = 1', 'UI-HEADER-01'),
        ('Hermes/ProfileView.swift', 'Text(LiveStatus.responding)', 'Text(presence.liveStep ?? LiveStatus.responding)', 'UI-PROFILE-01'),
        ('Hermes/ProfileView.swift', 'if activity.showsActivityMotion {', 'if !activity.complete {', 'UI-ACTIVITY-01'),
        ('Hermes/Backend/HermesChat.swift', 'if presence?.liveStep != label { presence?.liveStep = label }', 'if presence?.liveStep != label { presence?.liveStep = label }; presence?.update(UUID()) { $0.liveLabel = label }', 'UI-ACTIVITY-02'),
        (ROOT_SOURCE, '.sheet(item: $modelPresentation)', '.sheet(isPresented: $showModelPicker)', 'UI-MODEL-01'),
        (ROOT_SOURCE, 'ConversationModelPicker(load: presentation.load, select: presentation.select)', 'if catalogLoaded { ConversationModelPicker(load: presentation.load, select: presentation.select) }', 'UI-MODEL-02'),
        ('Hermes/SettingsCore.swift', 'struct SettingsView: View {', 'struct SettingsView: View {\n@AppStorage("revealHaptics") var revealHaptics = true', 'UI-HAPTIC-01'),
        ('Hermes/MessageBody.swift', 'revealed: frame.count', 'revealed: box.clock.count', 'UI-REVEAL-01'),
        (ROOT_SOURCE, '.accessibilityLabel(item.title)', '', 'UI-TAB-01'),
        (ROOT_SOURCE, 'withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {', 'withAnimation(reduceMotion ? nil : .panel) {', 'UI-PAN-05'),
        (ROOT_SOURCE, 'withAnimation(reduceMotion ? nil : .easeOut(duration: duration)) {', 'withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {', 'UI-PAN-05'),
        ('Hermes/Backend/HermesConnection.swift', 'if !offlineFixture { startHeartbeat() }', 'startHeartbeat()', 'FIXTURE-ISO-01'),
        ('Hermes/Backend/HermesConnection.swift', 'guard !offlineFixture else { throw HermesFailure.failure("Offline fixture cannot probe a host.") }', '', 'FIXTURE-ISO-01'),
        ('Hermes/DebugHarness.swift', 'let connection = HermesConnection(loadSavedServer: false, offlineFixture: true)', 'let connection = HermesConnection()', 'FIXTURE-ISO-02'),
        ('Hermes/DebugHarness.swift', '"UITestTranscript-" + UUID().uuidString', '"UITestTranscript"', 'FIXTURE-ISO-02'),
        ('Hermes/Backend/HermesChat.swift', '        storedKey = id\n        runtimeID = id\n        showCached(conversationID ?? id)', '        showCached(conversationID ?? id)\n        storedKey = id\n        runtimeID = id', 'FIXTURE-ISO-03'),
    ]
    for path, old, new, rule in mutations:
        if old not in base[path]:
            raise ValueError(f'Self-test mutation no longer matches {path}: {rule}; review the contract')
        candidate = dict(base)
        candidate[path] = base[path].replace(old, new, 1)
        issues = source_issues(root, read=candidate.__getitem__)
        if not any(issue.startswith(rule + ':') for issue in issues):
            raise ValueError(f'MUTATION SURVIVED: {rule}')
        print(f'MUTATION REJECTED: {rule}')

    contract = {'requiredTests': ['Example/testMustRun', 'Other/verify'], 'allowedSkips': ['SocketTests/optional']}
    def fixture(*nodes):
        return {'testNodes': [{'children': [{'nodeType': 'Test Suite', 'nodeIdentifier': 'Example', 'children': [
            {'nodeType': 'Test Case', 'nodeIdentifier': name, 'result': status} for name, status in nodes
        ]}]}]}
    good = [('Example/testMustRun()', 'Passed'), ('Module.Other/verify()', 'Passed')]
    if result_issues(fixture(*good), contract):
        raise ValueError('Control fixture must pass')
    bad = [
        ('missing', fixture(good[0])),
        ('skipped', fixture(good[0], ('Other/verify()', 'Skipped'))),
        ('failed', fixture(good[0], ('Other/verify()', 'Failed'))),
        ('expected failure', fixture(good[0], ('Other/verify()', 'Expected Failure'))),
        ('empty', fixture()),
        ('unapproved skip', fixture(*good, ('Else/optional', 'Skipped'))),
        ('duplicate with failure', fixture(*good, ('Other/verify()', 'Failed'))),
    ]
    for description, document in bad:
        if not result_issues(document, contract):
            raise ValueError(f'MUTATION SURVIVED: result {description}')
        print(f'MUTATION REJECTED: result {description}')
    if result_issues(fixture(*good, ('SocketTests/optional', 'Skipped')), contract):
        raise ValueError('Documented conditional skip control must pass')

    # Contract-to-source integrity negative controls.
    synth_swift = {
        'HermesTests': {'UnitSuite/testAlpha', 'UnitSuite/testOptional'},
        'HermesUITests': {'HermesUITests/testUI'},
    }
    good_contract = {'requiredTests': ['UnitSuite/testAlpha', 'HermesUITests/testUI'], 'allowedSkips': ['UnitSuite/testOptional']}
    if contract_issues(root, good_contract, swift_tests=synth_swift, ui_gate_tests=['testUI']):
        raise ValueError('Contract control fixture must pass')
    bad_contracts = [
        ('duplicate required', {'requiredTests': ['UnitSuite/testAlpha', 'UnitSuite/testAlpha', 'HermesUITests/testUI'], 'allowedSkips': []}, ['testUI'], 'CONTRACT-01'),
        ('required/skip overlap', {'requiredTests': ['UnitSuite/testAlpha', 'HermesUITests/testUI'], 'allowedSkips': ['UnitSuite/testAlpha']}, ['testUI'], 'CONTRACT-01'),
        ('missing Swift test', {'requiredTests': ['UnitSuite/testGhost', 'HermesUITests/testUI'], 'allowedSkips': []}, ['testUI'], 'CONTRACT-02'),
        ('uncontracted UI test', {'requiredTests': ['UnitSuite/testAlpha'], 'allowedSkips': []}, [], 'CONTRACT-03'),
        ('unbacked UI_TESTS entry', {'requiredTests': ['UnitSuite/testAlpha', 'HermesUITests/testUI'], 'allowedSkips': []}, ['testUI', 'testGhostUI'], 'CONTRACT-04'),
    ]
    for description, bad_doc, bad_ui, rule in bad_contracts:
        found = contract_issues(root, bad_doc, swift_tests=synth_swift, ui_gate_tests=bad_ui)
        if not any(issue.startswith(rule + ':') for issue in found):
            raise ValueError(f'MUTATION SURVIVED: contract {description}')
        print(f'MUTATION REJECTED: contract {description}')

    validate_destination('platform=iOS Simulator,id=1234ABCD-5678-90AB-CDEF-1234567890AB')
    for bad_dest in ('platform=iOS,id=1234', 'platform=iOS Simulator,id=1234abcd-5678-90ab-cdef-1234567890ab'):
        try:
            validate_destination(bad_dest)
        except ValueError:
            pass
        else:
            raise ValueError(f'MUTATION SURVIVED: destination {bad_dest}')
    print('Gate self-tests passed (source-policy, contract-integrity and result-parser simulations only).')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=HERE.parent)
    parser.add_argument('--destination', help='An isolated simulator destination, e.g. platform=iOS Simulator,id=UUID')
    parser.add_argument('--trusted-ref', help='User-approved Git ref containing protected tests and gate')
    parser.add_argument('--static-only', action='store_true', help='Check source and gate self-tests, not an acceptance run')
    parser.add_argument('--self-test', action='store_true', help='Run in-memory negative mutations')
    parser.add_argument('--result-dir', type=Path, help='New directory for result evidence; must not exist')
    args = parser.parse_args()
    root = args.root.resolve()
    contract = json.loads((HERE / 'quality-contract.json').read_text())
    errors = source_issues(root) + contract_issues(root, contract) + protect(root, args.trusted_ref)
    subprocess.run(['git', '-C', str(root), 'diff', '--check'], check=True)
    subprocess.run(['git', '-C', str(root), 'diff', '--cached', '--check'], check=True)
    if errors:
        raise ValueError('\n'.join(errors))
    print('Static source and contract checks passed.')
    if args.self_test or args.static_only:
        mutation_checks(root)
    if args.static_only:
        print('STATIC ONLY — no Xcode, simulator, physical device, or host acceptance.')
        return
    validate_destination(args.destination)
    if sys.platform != 'darwin':
        raise ValueError('Xcode and the iOS SDK are required for simulator verification.')
    before = fingerprint(root)
    result_dir = args.result_dir.resolve() if args.result_dir else Path(tempfile.mkdtemp(prefix='hermes-quality-'))
    if args.result_dir:
        result_dir.mkdir(parents=True, exist_ok=False)
    bundle = result_dir / 'Hermes.xcresult'
    print(f'Evidence directory: {result_dir}', flush=True)
    cmd = ['xcodebuild', '-project', str(root / 'Hermes.xcodeproj'), '-scheme', 'Hermes', '-configuration', 'Debug',
           '-destination', args.destination, '-parallel-testing-enabled', 'NO', '-resultBundlePath', str(bundle),
           *SIMULATOR_SIGNING_ARGS, 'test']
    (result_dir / 'run.json').write_text(json.dumps({'sourceSHA256': before, 'command': cmd, 'trustedRef': args.trusted_ref}, indent=2) + '\n')
    # Preserve the real xcodebuild exit code even while teeing the log.
    with (result_dir / 'xcodebuild.log').open('w') as log:
        process = subprocess.Popen(cmd, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
        for line in process.stdout:
            print(line, end='', flush=True)
            log.write(line)
        status = process.wait()
    if status != 0:
        raise ValueError(f'Xcode build/test failed (exit {status}); inspect {result_dir}/xcodebuild.log and result bundle.')
    if fingerprint(root) != before:
        raise ValueError('TEST-INTEGRITY: project source changed during the verification run')
    raw = subprocess.check_output(['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', str(bundle)], text=True)
    (result_dir / 'tests.json').write_text(raw)
    errors = result_issues(json.loads(raw), contract) + protect(root, args.trusted_ref)
    if errors:
        raise ValueError('\n'.join(errors))
    print('SIMULATOR CONTRACT PASSED' if args.trusted_ref else 'UNPINNED SIMULATOR CANDIDATE PASSED')
    print('Physical motion, desktop compaction delivery, visual parity and measured performance remain separate acceptance checks.')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, AssertionError, subprocess.CalledProcessError) as error:
        print(f'QUALITY GATE FAILED: {error}', file=sys.stderr)
        sys.exit(1)
