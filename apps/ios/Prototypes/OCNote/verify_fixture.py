"""Check pins and standalone wiring, then exercise the bridge with a synthetic local peer."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET

FIXTURE = Path(__file__).resolve().parent
manifest = FIXTURE / "SOURCE-MANIFEST.json"
if not manifest.is_file():
    manifest = FIXTURE.parent / "SOURCE-MANIFEST.json"
PROVENANCE = json.loads(manifest.read_text())
RESOURCES = FIXTURE / "Resources/OCNote"
EXPECTED_FILES = {"NOTICE.txt", "editor.css", "editor.js", "index.html"}
assert {path.name for path in RESOURCES.iterdir()} == EXPECTED_FILES

pins = {}
for source, entry in PROVENANCE["files"].items():
    if not entry["role"].startswith("runtime"):
        continue
    name = Path(source).name
    content = (RESOURCES / name).read_bytes()
    assert len(content) == entry["bytes"], name
    assert hashlib.sha256(content).hexdigest() == entry["sha256"], name
    pins[name] = entry["sha256"]
assert set(pins) == EXPECTED_FILES

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--app", type=Path, help="Verify a built Simulator app's identity and resources")
args = parser.parse_args()
if args.app is not None:
    built_resources = args.app / "OCNote"
    assert {path.name for path in built_resources.iterdir()} == EXPECTED_FILES
    for name, digest in pins.items():
        assert hashlib.sha256((built_resources / name).read_bytes()).hexdigest() == digest, name
    with (args.app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    assert info["CFBundleIdentifier"] == "app.raiun.ocnote.synthetic-rehearsal"
    assert info["CFBundleExecutable"] == "Fixture" and (args.app / "Fixture").is_file()
    assert info["CFBundleSupportedPlatforms"] == ["iPhoneSimulator"]
    assert "CFBundleDocumentTypes" not in info and "NSAppTransportSecurity" not in info
    print("Built Simulator bundle identity and all four asset hashes verified")

swift = (FIXTURE / "FixtureApp.swift").read_text()
pbxproj = (FIXTURE / "Fixture.xcodeproj/project.pbxproj").read_text()
scheme = ET.parse(FIXTURE / "Fixture.xcodeproj/xcshareddata/xcschemes/Fixture.xcscheme")
defined_ids = set(re.findall(r"^\s*([A-F0-9]{24})\s*=\s*\{", pbxproj, flags=re.MULTILINE))
referenced_ids = set(re.findall(r"\b[A-F0-9]{24}\b", pbxproj))
assert referenced_ids == defined_ids
scheme_target = {item.attrib["BlueprintIdentifier"] for item in scheme.findall(".//BuildableReference")}
assert scheme_target == {"A10000000000000000000008"}
assert "path = FixtureApp.swift" in pbxproj and "PBXSourcesBuildPhase" in pbxproj
assert "lastKnownFileType = folder; name = OCNote; path = Resources/OCNote" in pbxproj
assert "PBXResourcesBuildPhase" in pbxproj and pbxproj.count("CODE_SIGNING_ALLOWED = NO") == 2
assert pbxproj.count("SUPPORTED_PLATFORMS = iphonesimulator") == 2
assert "PBXShellScriptBuildPhase" not in pbxproj and "XCRemoteSwiftPackageReference" not in pbxproj
for digest in pins.values():
    assert digest in swift

for policy in [
    "default-src 'none'", "script-src 'self'", "connect-src 'none'", "frame-src 'none'",
    "object-src 'none'", "img-src 'none'", "worker-src 'none'",
]:
    assert policy in swift
for disallowed in [
    "URLSession", "loadHTMLString", "loadFileURL", "addScriptMessageHandler", "window.postMessage",
    "WKWebsiteDataStore.default", "UserDefaults", "documentPicker",
]:
    assert disallowed not in swift
assert 'document.body' not in swift
assert "configuration.websiteDataStore = .nonPersistent()" in swift
assert "action.targetFrame?.isMainFrame == true" in swift
assert "browser === webView" in swift and "location.href !== page" in swift
assert swift.count("callAsyncJavaScript(") == 1
assert "webView.isUserInteractionEnabled = false" in swift

bridge_match = re.search(r'private static let bridge = #"""\n(.*?)\n\s*"""#', swift, flags=re.DOTALL)
source_match = re.search(r'private static let original =\s*#"(.*?)"#', swift)
assert bridge_match is not None and source_match is not None

harness = r"""
const { MessageChannel } = require('node:worker_threads');
const vm = require('node:vm');
const fs = require('node:fs');
const assert = require('node:assert/strict');
const pinned = JSON.parse(fs.readFileSync(0, 'utf8'));
const localPage = 'raiun-ocnote://editor/ocnote/index.html';
const expectedOrder = [
  'load', 'command', 'snapshot', 'editability', 'snapshot', 'command', 'snapshot',
  'editability', 'snapshot',
];
class LocalMessageEvent {
  constructor(type, detail) {
    this.type = type;
    Object.assign(this, detail);
  }
}
async function run(mode) {
  let bootstraps = 0;
  let received = [];
  let peer;
  let documentBytes;
  let editable = false;
  const view = {
    dispatchEvent(event) {
      assert.equal(event.type, 'message');
      assert.equal(event.data, 'raiun-ocnote');
      assert.equal(event.ports.length, 1);
      assert.equal(++bootstraps, 1);
      peer = event.ports[0];
      const post = value => peer.postMessage(JSON.stringify(value));
      peer.on('message', wire => {
        const request = JSON.parse(wire);
        received.push(request.type);
        switch (request.type) {
          case 'load':
            assert.equal(request.readOnly, true);
            assert.equal(request.document, pinned.source);
            documentBytes = request.document;
            post({ type: 'ready' });
            break;
          case 'command':
            assert.equal(request.command, 'heading');
            if (editable) {
              const doc = JSON.parse(documentBytes);
              doc.content[0].type = 'heading';
              doc.content[0].attrs = { level: 2 };
              documentBytes = JSON.stringify(doc);
              post({ type: 'change', document: documentBytes });
            }
            break;
          case 'editability':
            editable = !request.readOnly;
            // Published Tiptap emits an update when enabling an editor.
            if (editable) post({ type: 'change', document: documentBytes });
            break;
          case 'snapshot':
            if (mode === 'oversized') {
              peer.postMessage('x'.repeat(4097));
              break;
            }
            post({
              type: 'snapshot', id: mode === 'stale' ? request.id + 1 : request.id,
              document: editable ? documentBytes : null,
            });
            break;
          default: assert.fail('unexpected request');
        }
      });
    },
  };
  const element = { get isContentEditable() { return editable; } };
  const context = {
    window: view, top: mode === 'subframe' ? {} : view,
    location: { href: mode === 'wrongOrigin' ? 'raiun-ocnote://other/ocnote/index.html' : localPage },
    document: { querySelector: () => element },
    getComputedStyle: () => ({ whiteSpace: 'pre-wrap' }),
    MessageEvent: LocalMessageEvent, MessageChannel, setTimeout, clearTimeout,
  };
  const exercise = vm.runInNewContext('(async function(page, source) {' + pinned.bridge + '})', context);
  try {
    if (mode === 'normal') {
      const result = await exercise(localPage, pinned.source);
      assert.equal(result.echo, pinned.source);
      assert.equal(JSON.parse(result.edit).content[0].type, 'heading');
      assert.equal(editable, false);
      assert.deepEqual(received, expectedOrder);
    } else {
      await assert.rejects(exercise(localPage, pinned.source),
        mode === 'stale' ? /Invalid snapshot ticket/ :
        mode === 'oversized' ? /Unexpected response/ : /Unexpected document/);
      if (mode === 'subframe' || mode === 'wrongOrigin') assert.equal(bootstraps, 0);
    }
  } finally {
    if (peer) peer.close();
  }
}
(async () => {
  for (const mode of ['normal', 'stale', 'oversized', 'subframe', 'wrongOrigin']) await run(mode);
  console.log('5 local adapter cases passed with a synthetic peer');
})().catch(error => { console.error(error); process.exitCode = 1; });
"""
subprocess.run(["node", "--check", str(RESOURCES / "editor.js")], check=True)
subprocess.run(
    ["node", "-e", harness],
    input=json.dumps({"bridge": bridge_match.group(1), "source": source_match.group(1)}),
    text=True,
    check=True,
    timeout=15,
)
print("Pinned assets, standalone project wiring and static isolation checks passed")
