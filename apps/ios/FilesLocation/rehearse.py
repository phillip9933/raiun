"""Generate a separate simulator checkout. Never edit or sign the normal targets."""
import argparse
from pathlib import Path
import plistlib
import re
import shutil


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError("Review the Xcode project before staging Files")
    return text.replace(old, new)


def add_provider(text):
    # Mirror this repo's extension embedding, proxy, dependency and configuration
    # conventions. Refuse changed build phase shapes rather than guessing a target.
    widget = 'A800000000000000000000'
    files = 'A900000000000000000000'
    if files in text:
        raise ValueError("Files IDs already used")
    result = []
    for block in re.findall(r'^\t\t[A-Z0-9]{24} .*?\};\n(?=(?:\t\t[A-Z0-9]{24} |/\*))',
                            text, re.MULTILINE | re.DOTALL):
        if not block.startswith('\t\t' + widget):
            continue
        if block.startswith(('\t\t' + widget + '1B ', '\t\t' + widget + '1C ')):
            continue
        new = (block.replace(widget, files)
               .replace('RaiunQuickActions', 'RaiunFiles')
               .replace('Widget privacy', 'Provider privacy')
               .replace('QuickActionsWidget.xcconfig', 'FilesLocation.xcconfig')
               .replace('QuickActionsWidget', 'FilesLocation/Provider')
               .replace('QuickActions.swift', 'FilesProvider.swift')
               .replace('App/NavigationAppIntents.swift', 'App/FilesProjectionShared.swift')
               .replace('NavigationAppIntents.swift', 'FilesProjectionShared.swift')
               .replace(files + '1B,', '').replace(files + '1C,', ''))
        result.append((block, new))
    if len(result) != 20:
        raise ValueError(f"Unexpected extension object count: {len(result)}")
    for original, extra in result:
        text = replace_once(text, original, original + extra)
    for suffix in ('04','09','0A','0C','12','16'):
        # These six references belong to existing app or project objects.
        m = [line for line in text.splitlines() if widget + suffix in line
             and not line.lstrip().startswith(widget) and not line.lstrip().startswith(files)
             and widget + suffix + ',' in line]
        if suffix == '16':
            m = [line for line in text.splitlines() if widget + suffix + ' /* QuickActionsWidget */,' in line]
        if len(m) != 1:
            raise ValueError(f"Check extension reference {suffix}")
        key = widget + suffix
        text = replace_once(text, m[0], m[0].replace(key, files + suffix + ', ' + key))
    return text


def stage(source, output):
    if output.resolve().is_relative_to(source.resolve()):
        raise ValueError("Stage outside the source tree")
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    for name in ['App','AppTests','Config','QuickActionsWidget','Raiun.xcodeproj',
                 'Resources','ShareExtension','Sources','Tests','UITests','VaultBridge']:
        shutil.copytree(source / name, output / name,
                        ignore=shutil.ignore_patterns('xcuserdata', 'Generated', 'target', '.build'))
    for file in ['Package.swift','THIRD_PARTY_NOTICES.md']:
        shutil.copyfile(source / file, output / file)
    here = source / 'FilesLocation'
    provider = output / 'FilesLocation/Provider'
    shutil.copytree(here / 'Provider', provider)
    shutil.copyfile(provider / 'FilesLocation.xcconfig', output / 'Config/FilesLocation.xcconfig')
    shared = [here / 'Shared' / name for name in ('FilesSnapshot.swift', 'FilesDomain.swift')]
    (output / 'App/FilesProjectionShared.swift').write_text('\n'.join(p.read_text() for p in shared))
    shutil.copyfile(here / 'Host/FilesLocationPanel.swift', output / 'App/FilesLocationPanel.swift')
    shutil.copyfile(here / 'Host/FilesLocationFixture.swift', output / 'App/FilesLocationFixture.swift')
    host = output / 'App/RaiunApp.swift'
    first_fixture = '      if ProjectSpaceCreationUITestFixture.enabled {'
    host.write_text(replace_once(host.read_text(), first_fixture, """
      if FilesLocationFixture.enabled {
        FilesLocationFixture()
      } else if ProjectSpaceCreationUITestFixture.enabled {"""))
    entitlements = output / 'Config/App.entitlements'
    app = plistlib.loads(entitlements.read_bytes())
    app['com.apple.security.application-groups'].append('group.app.raiun.ios.files')
    entitlements.write_bytes(plistlib.dumps(app))
    project = output / 'Raiun.xcodeproj/project.pbxproj'
    project.write_text(add_provider(project.read_text()))
    copies = output / 'App/BulkFilesCopyView.swift'
    marker = '          Section("Source") {'
    copies.write_text(replace_once(copies.read_text(), marker, '''
          if ready && destination == nil {
            Section("Raiun Copies") {
              FilesLocationPanel(review: review, finished: close)
            }
          }
''' + marker))
    offline = output / 'App/LibraryViews.swift'
    marker = '      Text("Saved downloads").font(.headline)'
    offline.write_text(replace_once(offline.read_text(), marker, marker + '''
      FilesLocationPanel(review: nil)'''))


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('output', type=Path, help='Nonexistent directory outside the iOS source')
    stage(Path(__file__).resolve().parents[1], cli.parse_args().output)
