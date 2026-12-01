"""Archive the current main commit and upload it to TestFlight with the signed-in Xcode account."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import time

from scripts.ci.main_gate import find_run, green_run
from scripts.devtools.commands import generate
from scripts.devtools.core import canonical_root, dd_lock, derived_data, host_lock, probe
from scripts.devtools.resolve import locked_arguments
from scripts.release.release import Blocked, check_git

OPTIONS = {'method': 'app-store-connect', 'destination': 'upload', 'signingStyle': 'automatic',
           'testFlightInternalTestingOnly': True, 'manageAppVersionAndBuildNumber': False,
           'uploadSymbols': True}


def gh(root, path):
    return probe(['gh', 'api', 'repos/luworks/today/' + path], root, timeout=60)


def require_green_main(root, sha):
    if json.loads(gh(root, 'commits/main'))['sha'] != sha:
        raise ValueError('testflight_head_is_not_current_main')
    run_id = find_run(sha, lambda path: gh(root, path))
    if not run_id:
        raise ValueError('testflight_no_today_ci_push_run_for_head')
    green_run(sha, run_id, lambda path: gh(root, path))
    return run_id


def build_number(root):
    number = int(probe(['git', 'rev-list', '--count', 'HEAD'], root))
    if number <= 2:
        raise ValueError('testflight_build_number_not_above_last_upload')
    return number


def xcodebuild(root, step, argv, log, timeout, env=None):
    with open(log, 'wb') as out:
        code = subprocess.run(argv, cwd=root, env=env, stdout=out, stderr=subprocess.STDOUT, timeout=timeout).returncode
    print(json.dumps({'step': step, 'exit': code, 'log': str(log)}), flush=True)
    return code


def run(root, timeout=3600):
    root = Path(root).resolve()
    sha = probe(['git', 'rev-parse', 'HEAD'], root)
    try:
        check_git(root, sha)
    except Blocked as error:
        raise ValueError('testflight_' + str(error)) from None
    run_id = require_green_main(root, sha)
    build = build_number(root)
    out = canonical_root(root) / 'tests/results' / f"testflight-{time.strftime('%Y%m%d-%H%M%S')}-{build}-{sha[:8]}"
    out.mkdir(parents=True)
    archive = out / 'Today.xcarchive'
    print(json.dumps({'commit': sha, 'ci_run': run_id, 'build': build, 'results': str(out)}), flush=True)
    with host_lock(root), dd_lock(root):
        code = generate(root, timeout, _locked=True)
        if code:
            return code
        code = xcodebuild(root, 'archive', [
            'xcodebuild', 'archive', '-project', 'ios/Today.xcodeproj', '-scheme', 'Today',
            '-configuration', 'Release', '-destination', 'generic/platform=iOS',
            '-derivedDataPath', str(derived_data(root)), '-archivePath', str(archive),
            '-resultBundlePath', str(out / 'archive.xcresult'), '-jobs', '2',
            *locked_arguments(root), 'CURRENT_PROJECT_VERSION=' + str(build)], out / 'archive.log', timeout)
    if code:
        return code
    properties = plistlib.loads((archive / 'Info.plist').read_bytes())['ApplicationProperties']
    if properties.get('CFBundleVersion') != str(build):
        raise ValueError('testflight_archive_build_number_mismatch')
    options = out / 'upload-options.plist'
    options.write_bytes(plistlib.dumps({**OPTIONS, 'teamID': properties['Team']}))
    log = out / 'upload.log'
    code = xcodebuild(root, 'upload', [
        'xcodebuild', '-exportArchive', '-archivePath', str(archive), '-exportOptionsPlist', str(options),
        '-exportPath', str(out / 'export'), '-allowProvisioningUpdates'], log, timeout,
        env=dict(os.environ, PATH='/usr/bin:/bin:/usr/sbin:/sbin'))
    uploaded = code == 0 and b'Upload succeeded' in log.read_bytes()
    summary = {'commit': sha, 'ci_run': run_id, 'version': properties.get('CFBundleShortVersionString'),
               'build': build, 'uploaded': uploaded, 'results': str(out)}
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary), flush=True)
    return 0 if uploaded else (code or 1)
