#!/usr/bin/env python3
from pathlib import Path

root = Path(__file__).resolve().parents[1] / 'android'
settings_path = root / 'settings.gradle'
settings_lines = settings_path.read_text(encoding='utf-8').splitlines()
if not any('id "com.android.library"' in line for line in settings_lines):
    app_index = next((i for i, line in enumerate(settings_lines) if 'id "com.android.application"' in line), None)
    if app_index is None:
        raise SystemExit('Could not locate the Android application plugin in settings.gradle.')
    app_line = settings_lines[app_index]
    version = app_line.split('version "', 1)[1].split('"', 1)[0]
    settings_lines.insert(app_index + 1, '    id "com.android.library" version "' + version + '" apply false')
if not any(':engine-api' in line for line in settings_lines):
    settings_lines.append('include ":engine-api", ":engine-dnstt", ":engine-slipstream"')
settings_path.write_text(chr(10).join(settings_lines) + chr(10), encoding='utf-8')

build_path = root / 'build.gradle'
build_lines = build_path.read_text(encoding='utf-8').splitlines()
if not any('project.name in ["engine-api"' in line for line in build_lines):
    updated = []
    for line in build_lines:
        if 'project.evaluationDependsOn' in line and ':app' in line:
            indent = line[:len(line) - len(line.lstrip())]
            updated.append(indent + 'if (!(project.name in ["engine-api", "engine-dnstt", "engine-slipstream"])) {')
            updated.append(indent + '    ' + line.strip())
            updated.append(indent + '}')
        else:
            updated.append(line)
    build_lines = updated
build_path.write_text(chr(10).join(build_lines) + chr(10), encoding='utf-8')

print('Configured Android Gradle settings for signed modular ETUZA engines.')