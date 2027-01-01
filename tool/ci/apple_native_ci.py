"""Publishable, source-only Apple compilation fixture. No app history or secrets.

snapshot copies an explicit allowlist into a NEW directory, without Git objects.
prepare/build verify that snapshot, then generate a disposable Flutter demo whose
only NoNetChat code is the listed native sources. This is NOT a NoNetChat app build.
"""
import argparse
import hashlib
import json
import platform
import posixpath
import stat
import urllib.request
import zipfile
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
SWIFT = (
    'apple/AppleFastLanePlugin.swift',
    'ios/Runner/AppleHotspotPlugin.swift',
    'ios/Runner/AppleAwarePairing.swift',
    'ios/Runner/AppDelegate.swift',
    'ios/Runner/AppleShareApp.swift',
    'ios/SharedContent/AppleShareInbox.swift',
    'ios/Runner/TranslationDownloads.swift',
    'apple/NotificationActions.swift',
    'apple/ArrivalNotifications.swift',
    'apple/AppleTalkiePcmOutput.swift',
    'apple/LocalMediaOwnership.swift',
    'apple/RecordingBackupPolicy.swift',
    'apple/AppStoreLocalReceipt.swift',
    'apple/DeferredPrekeyFiles.swift',
    'apple/RecordingOutputFile.swift',
    'apple/RecordingPcmQueue.swift',
    'apple/RecordingVideoQueue.swift',
    'apple/AppleRecordingRenderer.swift',
    'apple/RecordingAacWorker.swift',
    'apple/RecordingVideoWorker.swift',
    'apple/RecordingCaptureOwner.swift',
    'apple/AppleRecordingCapture.swift',
    'apple/AppleVoiceMemoBridge.swift',
    'apple/AppleVoiceMemoMicrophone.swift',
    'apple/RecordingVoiceMemoProgram.swift',
    'apple/RecordingContainer.swift',
    'apple/AppleAacInspection.swift',
    'apple/AppleVideoInspection.swift',
    'apple/AppleRecordingVideoPreview.swift',
    'apple/AppleRecordingBridge.swift',
    'apple/ReceivedAudioSources.swift',
    'apple/AppleReceivedAudioSources.swift',
    'apple/RegisteredPluginSource.swift',
    'apple/AppleWebRTCRegistration.swift',
    'apple/LocalMediaHost.swift',
    'apple/AppleLocalMediaPlugin.swift',
    'apple/IOSLocalMediaPresentation.swift',
    'apple/MacLocalMediaPresentation.swift',
    'macos/Runner/MainFlutterWindow.swift',
    'macos/Runner/AppDelegate.swift',
)
MEDIA_TEST_FIXTURES = {
    'ownership': 'tool/ci/tests/native/apple_local_media_ownership_test.swift',
    'host': 'tool/ci/tests/native/apple_local_media_host_test.swift',
    'backup': 'tool/ci/tests/native/apple_recording_backup_test.swift',
    'received-audio': 'tool/ci/tests/native/received_audio_sources_test.swift',
    'registered-plugin': 'tool/ci/tests/native/registered_plugin_source_test.swift',
    'recording-file': 'tool/ci/tests/native/recording_output_file_test.swift',
    'recording-pcm': 'tool/ci/tests/native/recording_pcm_queue_test.swift',
    'recording-capture': 'tool/ci/tests/native/recording_capture_owner_test.swift',
    'recording-input': 'tool/ci/tests/native/recording_input_file_test.swift',
    'recording-video-queue': 'tool/ci/tests/native/recording_video_queue_test.swift',
    'voice-memo-program': 'tool/ci/tests/native/recording_voice_memo_program_test.swift',
    'store-receipt': 'tool/ci/tests/native/app_store_local_receipt_test.swift',
}
SELECTED_TEXT_TEST = 'tool/ci/tests/native/apple_selected_text_provider_test.swift'
REGISTRATION_TEST = 'tool/ci/tests/native/apple_registration_fixture.swift'
NATIVE_TESTS = (*MEDIA_TEST_FIXTURES.values(),
                'tool/ci/tests/native/apple_recording_aac_test.swift',
                'tool/ci/tests/native/apple_recording_video_test.swift',
                'tool/ci/tests/native/apple_received_audio_sdk_test.swift',
                REGISTRATION_TEST, SELECTED_TEXT_TEST)
CURVE_ROOT = 'native/private_internet'
CURVE_FILES = (
    'curve.c',
    'secp256k1/COPYING',
    'secp256k1/include/secp256k1.h',
    'secp256k1/include/secp256k1_ecdh.h',
    'secp256k1/include/secp256k1_extrakeys.h',
    'secp256k1/include/secp256k1_preallocated.h',
    'secp256k1/include/secp256k1_schnorrsig.h',
    'secp256k1/src/assumptions.h',
    'secp256k1/src/checkmem.h',
    'secp256k1/src/ecdsa.h',
    'secp256k1/src/ecdsa_impl.h',
    'secp256k1/src/eckey.h',
    'secp256k1/src/eckey_impl.h',
    'secp256k1/src/ecmult.h',
    'secp256k1/src/ecmult_compute_table.h',
    'secp256k1/src/ecmult_compute_table_impl.h',
    'secp256k1/src/ecmult_const.h',
    'secp256k1/src/ecmult_const_impl.h',
    'secp256k1/src/ecmult_gen.h',
    'secp256k1/src/ecmult_gen_compute_table.h',
    'secp256k1/src/ecmult_gen_compute_table_impl.h',
    'secp256k1/src/ecmult_gen_impl.h',
    'secp256k1/src/ecmult_impl.h',
    'secp256k1/src/field.h',
    'secp256k1/src/field_10x26.h',
    'secp256k1/src/field_10x26_impl.h',
    'secp256k1/src/field_5x52.h',
    'secp256k1/src/field_5x52_impl.h',
    'secp256k1/src/field_5x52_int128_impl.h',
    'secp256k1/src/field_impl.h',
    'secp256k1/src/group.h',
    'secp256k1/src/group_impl.h',
    'secp256k1/src/hash.h',
    'secp256k1/src/hash_impl.h',
    'secp256k1/src/hsort.h',
    'secp256k1/src/hsort_impl.h',
    'secp256k1/src/int128.h',
    'secp256k1/src/int128_impl.h',
    'secp256k1/src/int128_native.h',
    'secp256k1/src/int128_native_impl.h',
    'secp256k1/src/int128_struct.h',
    'secp256k1/src/int128_struct_impl.h',
    'secp256k1/src/modinv32.h',
    'secp256k1/src/modinv32_impl.h',
    'secp256k1/src/modinv64.h',
    'secp256k1/src/modinv64_impl.h',
    'secp256k1/src/modules/ecdh/main_impl.h',
    'secp256k1/src/modules/extrakeys/main_impl.h',
    'secp256k1/src/modules/schnorrsig/main_impl.h',
    'secp256k1/src/precomputed_ecmult.c',
    'secp256k1/src/precomputed_ecmult.h',
    'secp256k1/src/precomputed_ecmult_gen.c',
    'secp256k1/src/precomputed_ecmult_gen.h',
    'secp256k1/src/scalar.h',
    'secp256k1/src/scalar_4x64.h',
    'secp256k1/src/scalar_4x64_impl.h',
    'secp256k1/src/scalar_8x32.h',
    'secp256k1/src/scalar_8x32_impl.h',
    'secp256k1/src/scalar_impl.h',
    'secp256k1/src/scalar_low.h',
    'secp256k1/src/scalar_low_impl.h',
    'secp256k1/src/scratch.h',
    'secp256k1/src/scratch_impl.h',
    'secp256k1/src/secp256k1.c',
    'secp256k1/src/selftest.h',
    'secp256k1/src/unit_test.h',
    'secp256k1/src/util.h',
    'secp256k1/src/util_local_visibility.h',
)
CURVE_INPUTS = tuple(f'{CURVE_ROOT}/{name}' for name in CURVE_FILES)
SHARE_PROJECT = 'ios/Runner.xcodeproj/project.pbxproj'
SHARE_PROJECT_OBJECTS = 'ios/ShareExtension/ProjectObjects.json'
SHARE_GROUP_KEY = 'com.apple.security.application-groups'
SHARE_GROUP = 'group.com.nonetchat.app.share'
SHARE_ENTITLEMENTS = 'ios/ShareExtension/ShareExtension.entitlements'
SHARE_LANGUAGES = (
    'ar', 'bn', 'ceb', 'cs', 'de', 'el', 'en', 'es', 'fa', 'fi', 'fil', 'fr',
    'he', 'hi', 'hu', 'id', 'it', 'ja', 'jv', 'ka', 'ko', 'mg', 'mr', 'ms',
    'my', 'nb', 'ne', 'nl', 'pa', 'pa-Arab', 'pl', 'pt', 'pt-BR', 'ro', 'ru',
    'sv', 'sw', 'ta', 'te', 'th', 'tr', 'uk', 'ur', 'vi', 'zh', 'zh-Hans', 'zh-Hant',
)
SHARE_FILES = (
    'ios/ShareExtension/ShareViewController.swift',
    'ios/ShareExtension/Info.plist',
    'ios/ShareExtension/PrivacyInfo.xcprivacy',
    'ios/ShareExtension/Version.xcconfig',
    SHARE_ENTITLEMENTS,
    *(f'ios/ShareExtension/{lang}.lproj/ShareExtension.strings' for lang in SHARE_LANGUAGES),
)


def share_object_id(name):
    return hashlib.sha256(('iosShareExtension:' + name).encode()).hexdigest()[:24].upper()


def share_resource_id(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def share_project_fields(text):
    fields = {}
    for section, body in re.findall(
            r'/\* Begin (\w+) section \*/\n(.*?)/\* End \1 section \*/', text, re.S):
        matches = list(re.finditer(r'^\t\t([0-9A-F]{24})(?: /\* .*? \*/)? = \{', body, re.M))
        for index, match in enumerate(matches):
            last = matches[index + 1].start() if index + 1 < len(matches) else len(body)
            key = match[1]
            if key in fields:
                raise ValueError(f'Duplicate Xcode object {key}')
            fields[key] = (section, body[match.start():last].rstrip())
    return fields


_SHARE_SECTIONS = {
    'PBXBuildFile': ('controller-build', 'extension-inbox-build', 'privacy-build', 'strings-build', 'embed-file'),
    'PBXContainerItemProxy': ('proxy',),
    'PBXCopyFilesBuildPhase': ('embed',),
    'PBXFileReference': ('product', 'version', 'info', 'privacy', 'controller', 'inbox'),
    'PBXGroup': ('group',),
    'PBXNativeTarget': ('target',),
    'PBXResourcesBuildPhase': ('resources',),
    'PBXSourcesBuildPhase': ('sources',),
    'PBXTargetDependency': ('dependency',),
    'XCBuildConfiguration': ('config-Debug', 'config-Release', 'config-Profile'),
    'XCConfigurationList': ('config-list',),
}
_SHARE_PROJECT_ID = '97C146E61CF9000F007C117D'
_SHARE_VERSION_FIELDS = {
    'APPLICATION_EXTENSION_API_ONLY', 'CODE_SIGN_ENTITLEMENTS',
    'CURRENT_PROJECT_VERSION', 'INFOPLIST_FILE',
    'IPHONEOS_DEPLOYMENT_TARGET', 'PRODUCT_BUNDLE_IDENTIFIER', 'PRODUCT_NAME',
    'SKIP_INSTALL', 'SWIFT_VERSION', 'TARGETED_DEVICE_FAMILY',
}
_SHARE_OBJECT_FIELDS = {
    'PBXBuildFile': {'fileRef', 'settings', 'ATTRIBUTES'},
    'PBXContainerItemProxy': {'containerPortal', 'proxyType', 'remoteGlobalIDString', 'remoteInfo'},
    'PBXCopyFilesBuildPhase': {'buildActionMask', 'dstPath', 'dstSubfolderSpec', 'files', 'name',
                               'runOnlyForDeploymentPostprocessing'},
    'PBXFileReference': {'explicitFileType', 'includeInIndex', 'lastKnownFileType', 'name', 'path', 'sourceTree'},
    'PBXGroup': {'children', 'path', 'sourceTree'},
    'PBXNativeTarget': {'buildConfigurationList', 'buildPhases', 'buildRules', 'dependencies', 'name',
                        'productName', 'productReference', 'productType'},
    'PBXResourcesBuildPhase': {'buildActionMask', 'files', 'runOnlyForDeploymentPostprocessing'},
    'PBXSourcesBuildPhase': {'buildActionMask', 'files', 'runOnlyForDeploymentPostprocessing'},
    'PBXTargetDependency': {'target', 'targetProxy'},
    'PBXVariantGroup': {'children', 'name', 'sourceTree'},
    'XCBuildConfiguration': {'baseConfigurationReference', 'buildSettings', 'name'} | _SHARE_VERSION_FIELDS,
    'XCConfigurationList': {'buildConfigurations', 'defaultConfigurationIsVisible', 'defaultConfigurationName'},
}


def share_selected_fields():
    fields = {share_object_id(name): section
              for section, names in _SHARE_SECTIONS.items() for name in names}
    fields[share_resource_id('iosShareExtension.strings')] = 'PBXVariantGroup'
    fields.update({share_resource_id(f'iosShareExtension{lang}.strings'): 'PBXFileReference'
                   for lang in SHARE_LANGUAGES})
    return fields


def share_reference_paths():
    roots = {
        'product': ('ShareExtension.appex', 'BUILT_PRODUCTS_DIR'),
        'version': ('Version.xcconfig', '"<group>"'),
        'info': ('Info.plist', '"<group>"'),
        'privacy': ('PrivacyInfo.xcprivacy', '"<group>"'),
        'controller': ('ShareViewController.swift', '"<group>"'),
        'inbox': ('SharedContent/AppleShareInbox.swift', 'SOURCE_ROOT'),
    }
    paths = {share_object_id(name): value for name, value in roots.items()}
    paths.update({
        share_resource_id(f'iosShareExtension{lang}.strings'):
            (f'{lang}.lproj/ShareExtension.strings', '"<group>"') for lang in SHARE_LANGUAGES
    })
    return paths


def validate_share_project(fields):
    expected = share_selected_fields()
    if set(fields) != set(expected):
        raise ValueError('Unexpected share extension Xcode objects')
    paths = share_reference_paths()
    valid_ids = set(expected) | {_SHARE_PROJECT_ID}
    for key, (section, body) in fields.items():
        ids = set(re.findall(r'\b[0-9A-F]{24}\b', body))
        assignments = set(re.findall(r'\b(\w+)\s*=', body)) - {key, 'isa'}
        if (section != expected[key] or not ids <= valid_ids or
                not re.search(r'\bisa = ' + section + ';', body) or
                not assignments <= _SHARE_OBJECT_FIELDS[section]):
            raise ValueError(f'Unexpected share extension configuration in {key}')
        if key in paths:
            path, tree = paths[key]
            recorded_path = re.search(r'\bpath = ([^;]+);', body)
            recorded_tree = re.search(r'\bsourceTree = ([^;]+);', body)
            if (not recorded_path or recorded_path[1].strip('"') != path or
                    not recorded_tree or recorded_tree[1] != tree):
                raise ValueError(f'Unexpected share extension source reference in {key}')
        if section == 'XCBuildConfiguration':
            settings = re.search(r'buildSettings = \{(.*?)\n\s*\};', body, re.S)
            actual = set(re.findall(r'^\s*(\w+) = ', settings[1], re.M)) if settings else set()
            if actual != _SHARE_VERSION_FIELDS or 'APPLICATION_EXTENSION_API_ONLY = YES;' not in body:
                raise ValueError('Unexpected build settings in share extension')
            if not re.search(r'^\s*CODE_SIGN_ENTITLEMENTS = ShareExtension/ShareExtension\.entitlements;$',
                             settings[1], re.M):
                raise ValueError('The share extension must reference its App Group entitlements')
    return fields


def validate_share_entitlements(contents):
    if plistlib.loads(contents) != {SHARE_GROUP_KEY: [SHARE_GROUP]}:
        raise ValueError('The share extension must declare the NoNetChat App Group')


def extract_share_project(canonical):
    source = share_project_fields(canonical)
    keys = share_selected_fields()
    if not keys.keys() <= source.keys():
        raise ValueError('The actual share extension build target is incomplete')
    return validate_share_project({key: source[key] for key in keys})


def add_to_project_list(project, field, value):
    pattern = rf'(\b{re.escape(field)} = \()(.*?)(\n\s*\);)'
    updated, count = re.subn(pattern, lambda match: match[1] + match[2] + value + match[3],
                             project, count=1, flags=re.S)
    if count != 1:
        raise ValueError(f'Missing Xcode list {field}')
    return updated


def share_runner_bundle(fields, runner):
    config_id = re.search(r'\bbuildConfigurationList = (\w+)', runner)[1]
    config_list = fields[config_id][1]
    config_ids = re.search(r'\bbuildConfigurations = \((.*?)\);', config_list, re.S)[1]
    bundle_ids = set()
    for key in re.findall(r'\b[0-9A-F]{24}\b', config_ids):
        match = re.search(r'\bPRODUCT_BUNDLE_IDENTIFIER = ([^;]+);', fields[key][1])
        if not match:
            raise ValueError('Cannot find the disposable Runner bundle identifier')
        bundle_ids.add(match[1].strip('"'))
    if len(bundle_ids) != 1:
        raise ValueError('The disposable Runner must have one bundle identifier')
    bundle_id = bundle_ids.pop()
    if not re.fullmatch(r'[A-Za-z0-9.-]+', bundle_id):
        raise ValueError('Unsupported disposable Runner bundle identifier')
    return bundle_id


def embed_share_before_thin_binary(fields, runner):
    phases = re.search(r'\bbuildPhases = \((.*?)\n[ \t]*\);', runner, re.S)
    if not phases:
        raise ValueError('Expected exactly one Runner Thin Binary phase')
    thin = []
    for entry in re.finditer(r'^([ \t]*)([0-9A-F]{24})\b', phases[1], re.M):
        section, body = fields.get(entry[2], (None, ''))
        if section == 'PBXShellScriptBuildPhase' and re.search(r'^\s*name = "Thin Binary";', body, re.M):
            thin.append(entry)
    if len(thin) != 1:
        raise ValueError('Expected exactly one Runner Thin Binary phase')
    position = phases.start(1) + thin[0].start()
    embed = f'{thin[0][1]}{share_object_id("embed")} /* Embed App Extensions */,\n'
    return runner[:position] + embed + runner[position:]


def wire_share_extension(root, target):
    ios = target / 'ios'
    manifest = verify_snapshot(root)
    canonical = validate_share_project(json.loads((root / SHARE_PROJECT_OBJECTS).read_text()))
    for name in (*SHARE_FILES, 'ios/SharedContent/AppleShareInbox.swift'):
        source = root / name
        copy = target / name
        copy.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, copy)
        if digest(copy) != manifest['sha256'][name]:
            raise ValueError(f'Share extension source changed while copying: {name}')

    path = ios / 'Runner.xcodeproj/project.pbxproj'
    project = path.read_text()
    fields = share_project_fields(project)
    if set(fields) & set(canonical):
        raise ValueError('Share extension Xcode objects collide with the disposable project')
    main_id = re.search(r'\brootObject = (\w+)', project)[1]
    main = fields[main_id][1]
    main_group = re.search(r'\bmainGroup = (\w+)', main)[1]
    product_group = re.search(r'\bproductRefGroup = (\w+)', main)[1]
    runners = [body for section, body in fields.values()
               if section == 'PBXNativeTarget' and re.search(r'\bname = Runner;', body)]
    if len(runners) != 1:
        raise ValueError('Cannot identify the disposable Runner target')
    runner = runners[0]
    runner_bundle = share_runner_bundle(fields, runner)

    def patched(body, field, key, comment):
        return add_to_project_list(body, field, f'\n\t\t\t\t{key} /* {comment} */,')

    main_with_target = patched(main, 'targets', share_object_id('target'), 'ShareExtension')
    existing = set(re.findall(r'"?([\w-]+)"?\s*,', re.search(
        r'knownRegions = \((.*?)\);', main, re.S)[1]))
    main_with_target = add_to_project_list(main_with_target, 'knownRegions', ''.join(
        f'\n\t\t\t\t"{lang}",' for lang in SHARE_LANGUAGES if lang not in existing))
    project = project.replace(main, main_with_target, 1)
    project = project.replace(fields[main_group][1],
        patched(fields[main_group][1], 'children', share_object_id('group'), 'ShareExtension'), 1)
    project = project.replace(fields[product_group][1],
        patched(fields[product_group][1], 'children', share_object_id('product'), 'ShareExtension.appex'), 1)
    updated_runner = patched(runner, 'dependencies', share_object_id('dependency'), 'Share Extension Dependency')
    updated_runner = embed_share_before_thin_binary(fields, updated_runner)
    project = project.replace(runner, updated_runner, 1)
    for section, body in canonical.values():
        marker = f'/* End {section} section */'
        if project.count(marker) != 1:
            raise ValueError(f'Missing Xcode object section: {section}')
        body = body.replace(_SHARE_PROJECT_ID, main_id).replace(
            'PRODUCT_BUNDLE_IDENTIFIER = com.nonetchat.app.ShareExtension;',
            f'PRODUCT_BUNDLE_IDENTIFIER = {runner_bundle}.ShareExtension;')
        project = project.replace(marker, body + '\n' + marker, 1)
    path.write_text(project)


def check_embedded_share_extension(app):
    extensions = list((app / 'PlugIns').glob('*.appex'))
    if len(extensions) != 1:
        raise ValueError('Expected one embedded share extension in Runner.app')
    runner = plistlib.loads((app / 'Info.plist').read_bytes())
    manifest = plistlib.loads((extensions[0] / 'Info.plist').read_bytes())
    executable = extensions[0] / manifest['CFBundleExecutable']
    if (manifest['NSExtension']['NSExtensionPointIdentifier'] != 'com.apple.share-services' or
            manifest['NSExtension']['NSExtensionPrincipalClass'] != 'ShareExtension.ShareViewController' or
            manifest['CFBundleIdentifier'] != runner['CFBundleIdentifier'] + '.ShareExtension' or
            not executable.is_file()):
        raise ValueError('The embedded share extension has the wrong entry point, identifier or executable')
    for key in ('CFBundleShortVersionString', 'CFBundleVersion'):
        if manifest[key] != runner[key]:
            raise ValueError(f'The embedded share extension does not have the Runner {key}')
    print('Embedded iOS share extension: entry point, executable, identifier and both versions verified')
    return extensions[0]


PUBLIC_INPUTS = SWIFT + NATIVE_TESTS + CURVE_INPUTS + SHARE_FILES + (
    'apple/APPLE-SAMPLE-LICENSE.txt',
    'tool/ci/apple_native_ci.py',
    '.github/workflows/apple-fast-lane.yml',
)
README = '''# NoNetChat Apple native compilation fixture

This source-only repository contains the allowlisted native components and a
disposable Xcode/Flutter compilation harness. It has independent Git history.
It contains no NoNetChat Dart code, user data, signing material or app assets.

CI executes the shared native ownership checks, then compiles the actual Swift
sources against iOS 26+ and macOS SDKs, including
the gated WiFiAware code. It generates a trivial Flutter demo, NOT NoNetChat.
There is no app publication and no Windows build. No secrets are required.
These builds do not validate radios, provisioning, the full NoNetChat app or UX.
The disposable demo resolves flutter_webrtc 1.6.2+hotfix.4 and
local_auth_darwin 2.0.5. It also builds desktop_drop 0.8.4 and app_links 7.2.2.
Native source-identity
checks also link the exact WebRTC 150.7871.01 macOS framework (archive and image
hashes pinned here) and check its runtime bundle. They use receive-only peers
without SDP, a microphone, a renderer, a file or network traffic; this does not
prove received audio or recording. No application pub cache is modified.
Separate synthetic PCM checks exercise the copy-only renderer, bounded queue,
AAC worker and owned temporary files, including 16/44.1/48 kHz conversion and
positive file closure. They do not receive RTP or use a microphone, a camera,
the full NoNetChat UI, or a physical Apple device.
The synthetic audiovisual fixture uses the same hardware-required Mac writer
and pinned reader as the app. Its positive case checks both tracks and their
timestamps. The input without video must never yield a playable recording.
Paired WiFiAware remains disabled pending device and provisioning validation.
The iOS demo embeds the real share extension and checks its entry point, bundle
identifier and versions without signing. App Group provisioning and the share
sheet on an iPhone need separate validation.

SOURCE.json records the source revision and each public file's SHA-256.
The included Apple sample notice applies to the adapted pairing UI.
Both Runner targets compile the original compact libsecp256k1 source under MIT.
The fixture checks its six app entry points in the finished binaries.
'''


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def snapshot(source, destination, revision):
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('A full source revision is required')
    git = ['git', '--no-replace-objects', '-C', str(source)]
    head = subprocess.check_output([*git, 'rev-parse', '--verify', 'HEAD']).strip()
    if head != revision.encode('ascii'):
        raise ValueError('The source checkout HEAD differs from the requested revision')

    checked_inputs = (*PUBLIC_INPUTS, SHARE_PROJECT)
    entries = subprocess.check_output([*git, 'ls-tree', '-rz', '--full-tree', revision, '--', *checked_inputs])
    tracked = {}
    for record in entries.split(b'\0'):
        if record:
            metadata, name = record.split(b'\t', 1)
            mode, kind, object_id = metadata.split()
            if mode in (b'100644', b'100755') and kind == b'blob':
                tracked[name.decode('utf-8')] = object_id.decode('ascii')

    contents = {}
    for name in checked_inputs:
        path = source / name
        if (name not in tracked or path.is_symlink() or not path.is_file()
                or not path.resolve().is_relative_to(source.resolve())):
            raise ValueError(f'Not a regular allowlisted source: {name}')
        committed = subprocess.check_output([*git, 'cat-file', 'blob', tracked[name]])
        if path.read_bytes() != committed:
            raise ValueError(f'Allowlisted source differs from the requested revision: {name}')
        contents[name] = committed

    objects = extract_share_project(contents.pop(SHARE_PROJECT).decode('utf-8'))
    validate_share_entitlements(contents[SHARE_ENTITLEMENTS])
    contents[SHARE_PROJECT_OBJECTS] = (json.dumps(objects, indent=2) + '\n').encode()

    # Never merge into a pre-existing tree: it could contain private files.
    destination.mkdir(parents=True, exist_ok=False)
    for name, content in contents.items():
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
    (destination / 'README.md').write_text(README, encoding='utf-8')
    files = {name: digest(destination / name) for name in (*contents, 'README.md')}
    manifest = {'schema': 1, 'sourceRevision': revision, 'scope': 'Apple native compilation only', 'sha256': files}
    (destination / 'SOURCE.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    verify_snapshot(destination)
    return manifest


def verify_snapshot(root):
    manifest = json.loads((root / 'SOURCE.json').read_text(encoding='utf-8'))
    expected = set(PUBLIC_INPUTS) | {'README.md', SHARE_PROJECT_OBJECTS}
    if set(manifest.get('sha256', {})) != expected:
        raise ValueError('Public manifest differs from the explicit allowlist')
    if manifest.get('schema') != 1 or not re.fullmatch(r'[0-9a-f]{40}', manifest.get('sourceRevision', '')):
        raise ValueError('Invalid public provenance')
    # Ignore only the local Git database and disposable generated build output.
    actual = {p.relative_to(root).as_posix() for p in root.rglob('*')
              if p.is_file() and p.relative_to(root).parts[0] not in ('.git', 'build')}
    if actual != expected | {'SOURCE.json'}:
        raise ValueError('Unexpected files in public snapshot')
    for name, sha in manifest['sha256'].items():
        path = root / name
        if path.is_symlink() or not path.resolve().is_relative_to(root.resolve()) or digest(path) != sha:
            raise ValueError(f'Public source mismatch: {name}')
    validate_share_project(json.loads((root / SHARE_PROJECT_OBJECTS).read_text()))
    validate_share_entitlements((root / SHARE_ENTITLEMENTS).read_bytes())
    return manifest


def wire_sources(project, names):
    path = project / 'Runner.xcodeproj/project.pbxproj'
    text = path.read_text(encoding='utf-8')
    phases = list(re.finditer(r'(\w+) /\* Sources \*/ = \{\s*isa = PBXSourcesBuildPhase;(.*?)\n\s*\};', text, re.S))
    phases = [p for p in phases if 'AppDelegate.swift in Sources' in p[2]]
    if len(phases) != 1:
        raise ValueError('Cannot identify the demo Runner source phase')
    phase_id = phases[0][1]
    for name in names:
        curve = name == 'private_internet/curve.c'
        file_type = 'sourcecode.c.c' if curve else 'sourcecode.swift'
        flags = ' settings = {COMPILER_FLAGS = "-fvisibility=hidden"; };' if curve else ''
        ref = hashlib.sha256(('native-ref:' + name).encode()).hexdigest()[:24].upper()
        build = hashlib.sha256(('native-build:' + name).encode()).hexdigest()[:24].upper()
        if ref in text or build in text:
            raise ValueError('Duplicate native source wiring')
        text = text.replace('/* End PBXBuildFile section */',
                            f'\t\t{build} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */;{flags} }};\n/* End PBXBuildFile section */')
        text = text.replace('/* End PBXFileReference section */',
                            f'\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {file_type}; path = "Runner/{name}"; sourceTree = SOURCE_ROOT; }};\n/* End PBXFileReference section */')
        pattern = r'(' + phase_id + r' /\* Sources \*/ = \{\s*isa = PBXSourcesBuildPhase;.*?files = \(\n)'
        text, count = re.subn(pattern, lambda m: m[1] + f'\t\t\t\t{build} /* {name} in Sources */,\n', text, count=1, flags=re.S)
        if count != 1:
            raise ValueError('Cannot add the native source to Runner')
    # Match the real app's deployment/Swift language settings.
    text = re.sub(r'IPHONEOS_DEPLOYMENT_TARGET = [^;]+;', 'IPHONEOS_DEPLOYMENT_TARGET = 15.0;', text)
    text = re.sub(r'MACOSX_DEPLOYMENT_TARGET = [^;]+;', 'MACOSX_DEPLOYMENT_TARGET = 12.0;', text)
    text = re.sub(r'SWIFT_VERSION = [^;]+;', 'SWIFT_VERSION = 5.0;', text)
    path.write_text(text, encoding='utf-8')


def prepare(root):
    manifest = verify_snapshot(root)
    target = root / 'build/apple-native-ci'
    if target.exists():
        raise ValueError('Use a fresh disposable harness directory')
    subprocess.run(['flutter', 'create', '--platforms=ios,macos', '--no-pub',
                    '--org', 'org.nonetchat.validation', '--project-name', 'nonet_apple_validation', str(target)], check=True)
    copies = {}
    sources_by_platform = {'ios': [], 'macos': []}
    template_sources = {'AppDelegate.swift', 'MainFlutterWindow.swift'}
    for source in SWIFT:
        platforms = ('ios', 'macos') if source.startswith('apple/') else (source.split('/')[0],)
        for platform in platforms:
            destination = target / platform / 'Runner' / Path(source).name
            shutil.copyfile(root / source, destination)
            if digest(destination) != manifest['sha256'][source]:
                raise ValueError('Native source changed while preparing compilation')
            copies[destination.relative_to(target).as_posix()] = manifest['sha256'][source]
            if destination.name not in template_sources:
                sources_by_platform[platform].append(destination.name)
    registration_test = REGISTRATION_TEST
    shutil.copyfile(root / registration_test, target / 'macos/Runner' / Path(registration_test).name)
    sources_by_platform['macos'].append(Path(registration_test).name)
    for platform, names in sources_by_platform.items():
        for relative in CURVE_FILES:
            source = f'{CURVE_ROOT}/{relative}'
            destination = target / platform / 'Runner/private_internet' / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / source, destination)
            if digest(destination) != manifest['sha256'][source]:
                raise ValueError('Curve source changed while preparing compilation')
            copies[destination.relative_to(target).as_posix()] = manifest['sha256'][source]
        names.append('private_internet/curve.c')
        wire_sources(target / platform, names)
        path = target / platform / 'Runner/Info.plist'
        info = plistlib.loads(path.read_bytes())
        info['NSBonjourServices'] = ['_nonet-fast._tcp']
        info['NSLocalNetworkUsageDescription'] = 'Compile-only native validation fixture.'
        if platform == 'ios':
            info['NSFaceIDUsageDescription'] = 'Compile-only native validation fixture.'
            info['NoNetPairedAwareEnabled'] = False
            info['WiFiAwareServices'] = {'_nonet-fast._tcp': {'Publishable': {}, 'Subscribable': {}}}
        path.write_bytes(plistlib.dumps(info))
    # Both real app entrypoints above are compiled unchanged. Only this exact
    # macOS registration block is replaced in the disposable runtime fixture.
    window = target / 'macos/Runner/MainFlutterWindow.swift'
    text = window.read_text()
    registration = '''let receivedAudio = AppleWebRTCRegistration.register(in: flutterViewController) {
      RegisterGeneratedPlugins(registry: $0)
    }'''
    if text.count(registration) != 1:
        raise ValueError('Expected one generated macOS registration call')
    text = text.replace(registration, '''let receivedAudio: AppleRegisteredAudioSource?
    if ProcessInfo.processInfo.arguments.contains("--nonet-registration-fixture") {
      receivedAudio = AppleRegistrationFixture.run(registry: flutterViewController)
      DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    } else {
      receivedAudio = AppleWebRTCRegistration.register(in: flutterViewController) {
        RegisterGeneratedPlugins(registry: $0)
      }
    }''')
    window.write_text(text)
    # Generated public demo only: compile the exact dependency and deferred
    # permission settings, without copying any application Dart source.
    pubspec = target / 'pubspec.yaml'
    text = pubspec.read_text(encoding='utf-8')
    text = text.replace('dependencies:\n', 'dependencies:\n  flutter_local_notifications: 22.3.2\n  flutter_webrtc: 1.6.2+hotfix.4\n  in_app_review: 2.0.12\n  local_auth_darwin: 2.0.5\n  desktop_drop: 0.8.4\n  app_links: 7.2.2\n', 1)
    pubspec.write_text(text, encoding='utf-8')
    (target / 'lib/main.dart').write_text("""import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterLocalNotificationsPlugin().initialize(
    settings: const InitializationSettings(
      iOS: DarwinInitializationSettings(requestAlertPermission: false,
        requestSoundPermission: false, requestBadgePermission: false),
      macOS: DarwinInitializationSettings(requestAlertPermission: false,
        requestSoundPermission: false, requestBadgePermission: false),
    ),
    onDidReceiveNotificationResponse: (_) {},
  );
  runApp(const MaterialApp(home: Scaffold(body: Text('Native compile fixture'))));
}
""", encoding='utf-8')
    wire_share_extension(root, target)
    (target / 'NATIVE-SOURCES.json').write_text(json.dumps(copies, indent=2) + '\n', encoding='utf-8')
    return target


def check_media_ownership(root):
    """Execute the real Foundation-only state machine; no simulated SDK build."""
    verify_snapshot(root)
    directory = root / 'build/native-media-tests'
    directory.mkdir(parents=True, exist_ok=False)
    suites = (
        ('ownership', 'LOCAL_MEDIA_SWIFT', ('apple/LocalMediaOwnership.swift',), ('admission', 'roles', 'recording', 'clocks',
         'scopes', 'exact-account', 'reentrant-reads', 'recording-visibility')),
        ('host', 'LOCAL_MEDIA_HOST', ('apple/LocalMediaOwnership.swift', 'apple/LocalMediaHost.swift'),
         ('admission', 'roles', 'late-presentation', 'failed-presentation', 'recording',
          'late-recording', 'lost-recording-indication', 'scopes', 'late-state-removal',
          'maintenance-during-update', 'cancelled-quit', 'stop-retry', 'recording-admission',
          'typed-recording-admission', 'voice-memo-admission')),
        ('backup', 'RECORDING_BACKUP', ('apple/RecordingBackupPolicy.swift',),
         ('scope', 'levels', 'posix-path', 'failures', 'links', 'replacement', 'native-policy')),
        ('received-audio', 'RECEIVED_AUDIO', ('apple/ReceivedAudioSources.swift',),
         ('fresh-wrappers', 'peer-replacement', 'receiver-replacement', 'track-replacement',
          'ambiguous-or-non-audio', 'terminal-liveness', 'scope-retirement', 'two-engines',
          'reentrant-admission', 'reentrant-validation', 'lookup-and-owner-loss',
          'identifier-boundaries', 'retired-callbacks', 'paired-receivers')),
        ('registered-plugin', 'REGISTERED_PLUGIN', ('apple/RegisteredPluginSource.swift',),
         ('one-instance', 'ambiguous-registration', 'publication-loss', 'registry-loss',
          'sdk-loss', 'independent-retirement', 'retire-before-registration')),
        ('recording-file', 'RECORDING_FILE', ('apple/RecordingOutputFile.swift',),
         ('mandatory-integer-budget', 'atomic-segment-budget', 'exact-budget-and-no-prefix',
          'quota-prefix-and-reentrant-stop', 'quota-without-media',
          'segment-order-and-foreign-rejection', 'segment-io-is-not-quota',
          'owned-output', 'never-overwrite', 'file-link', 'backup-refusal',
          'marker-and-account', 'directory-replacement', 'hard-link',
          'partial-write-and-interruption', 'write-failure', 'sync-failure',
          'uncertain-close-never-retried', 'retired-during-backup', 'typed-video-name',
          'marker-tampering', 'output-truncation', 'foreign-fd-reuse-survives',
          'directory-link', 'marker-link', 'concurrent-close-drains-write')),
        ('recording-pcm', 'RECORDING_PCM', ('apple/RecordingPcmQueue.swift',),
         ('owned-copy', 'immutable-format', 'invalid-input', 'one-second-bound-and-tail',
          'block-bound', 'byte-bound', 'overflow-before-copy', 'copy-failure',
          'ring-wrap-and-retirement', 'seal-wakes-worker', 'concurrent-drain',
          'independent-owners', 'invalid-format-after-retirement')),
        ('recording-capture', 'RECORDING_CAPTURE', ('apple/RecordingOutputFile.swift', 'apple/RecordingCaptureOwner.swift'),
         ('ordered-capture-and-drain', 'ineligible-before-borrow', 'missing-selected-source',
          'revoked-during-borrow', 'retired-during-construction', 'writer-rejects-admission',
          'stop-before-preparation', 'source-replaced-during-preparation', 'duplicate-preparation',
          'stop-inside-attachment', 'terminal-source-loss', 'retry-original-detachment',
          'uncertain-close-is-terminal', 'completion-before-preparation', 'independent-engine-scopes',
          'retired-before-start', 'normal-byte-limit', 'invalid-byte-limit-remains-failed')),
        ('recording-input', 'RECORDING_INPUT', ('apple/RecordingOutputFile.swift', 'apple/RecordingContainer.swift'),
         ('owned-read-without-write', 'external-reference-rejected', 'missing-reference-rejected',
          'oversized-atom-rejected', 'read-only-close', 'retire-before-open', 'retire-before-close',
          'replaced-file-rejected', 'changed-file-rejected', 'ranges-and-late-read',
          'two-local-tracks', 'each-video-track-requires-one-local-reference',
          'truncated-video-refused',
          'memo-profile-keeps-the-original-storage-lock',
          'memo-rejects-other-purpose-binding-and-budget',
          'memo-rejects-replacement-account-lock',
          'cmaf-memo-truncated-large-final-packet',
          'cmaf-memo-rejects-malformed-complete-fragments')),
        ('recording-video-queue', 'RECORDING_VIDEO_QUEUE', ('apple/RecordingPcmQueue.swift', 'apple/RecordingVideoQueue.swift'),
         ('owned-planar-copy', 'invalid-plane-refused', 'continuous-window', 'bounded-tail-after-seal')),
        ('voice-memo-program', 'VOICE_MEMO_PROGRAM',
         ('apple/RecordingOutputFile.swift', 'apple/RecordingCaptureOwner.swift', 'apple/RecordingVoiceMemoProgram.swift'),
         ('original-input-drains-before-explicit-resume', 'finish-joins-the-original-pause',
          'failed-detach-keeps-the-original-microphone', 'retirement-before-preparation-admits-no-input',
          'unexpected-writer-end-drains-input-before-reporting', 'unstarted-file-is-released')),
        ('store-receipt', 'APP_STORE_LOCAL_RECEIPT', ('apple/AppStoreLocalReceipt.swift',),
         ('missing-file', 'direct-distribution', 'receipt', 'simulator', 'sandbox', 'directory')),
    )
    for name, marker, extra, cases in suites:
        executable = directory / name
        sources = extra + (MEDIA_TEST_FIXTURES[name],)
        subprocess.run(['swiftc', '-swift-version', '5', '-warnings-as-errors',
                        '-strict-concurrency=complete', '-parse-as-library',
                        *(str(root / source) for source in sources), '-o', str(executable)], check=True)
        result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=30)
        if result.returncode:
            print(result.stdout, end='', flush=True)
            print(result.stderr, end='', file=sys.stderr, flush=True)
            result.check_returncode()
        lines = result.stdout.splitlines()
        if (lines[:-1] != [marker + '_CASE_OK:' + case for case in cases]
                or not re.fullmatch(marker + r'_OK:[1-9][0-9]*', lines[-1])):
            raise ValueError('Native media tests did not execute every required case')
        print(result.stdout, end='')



# Same byte-exact artifact as flutter_webrtc 1.6.2+hotfix.4's Apple binary target.
APPLE_RTC_SDK_URL = 'https://github.com/webrtc-sdk/Specs/releases/download/150.7871.01/WebRTC.xcframework.zip'
APPLE_RTC_SDK_SHA256 = '03815cdf2f6a0ed328c94d74cce8fd1b8d2b6e95e2b37eab66795012fcecfdfa'
APPLE_RTC_SDK_BYTES = 69079305
APPLE_RTC_MAC_BINARY_SHA256 = 'c33685c8d823266071a4001def1cfe38a69ce9189e78625c337525220f70a47f'


def verify_sdk_members(archive):
    """Only the reviewed framework root and in-root relative links may extract."""
    from pathlib import PurePosixPath
    with zipfile.ZipFile(archive) as zipped:
        names = set()
        for member in zipped.infolist():
            path = PurePosixPath(member.filename)
            if (not path.parts or path.parts[0] != 'WebRTC.xcframework' or
                    path.is_absolute() or '..' in path.parts or '\\' in member.filename or
                    '\x00' in member.filename or member.filename in names):
                raise ValueError('Unexpected SDK archive path')
            names.add(member.filename)
            mode = member.external_attr >> 16
            if stat.S_ISLNK(mode):
                target = zipped.read(member).decode('utf-8')
                resolved = posixpath.normpath(str(path.parent / target))
                if (not target or '\x00' in target or '\\' in target or target.startswith('/') or
                        not resolved.startswith('WebRTC.xcframework/')):
                    raise ValueError('External SDK archive link')
            elif mode and not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
                raise ValueError('Unexpected SDK archive entry')


def check_received_audio_sdk(root):
    """Execute source identity against the actual SDK; never start real media."""
    verify_snapshot(root)
    directory = root / 'build/native-received-sdk'
    directory.mkdir(parents=True, exist_ok=False)
    archive = directory / 'WebRTC.xcframework.zip'
    sha = hashlib.sha256()
    count = 0
    with urllib.request.urlopen(APPLE_RTC_SDK_URL, timeout=60) as source, archive.open('xb') as output:
        while block := source.read(64 * 1024):
            count += len(block)
            if count > APPLE_RTC_SDK_BYTES:
                raise ValueError('Unexpected SDK artifact size')
            output.write(block)
            sha.update(block)
    if count != APPLE_RTC_SDK_BYTES or sha.hexdigest() != APPLE_RTC_SDK_SHA256:
        raise ValueError('SDK artifact does not match the pinned binary target')
    verify_sdk_members(archive)
    extracted = directory / 'sdk'
    extracted.mkdir()
    # macOS ditto preserves the reviewed framework's internal version links.
    subprocess.run(['ditto', '-x', '-k', str(archive), str(extracted)], check=True)
    frameworks = extracted / 'WebRTC.xcframework/macos-arm64_x86_64'
    framework = frameworks / 'WebRTC.framework'
    if not framework.is_dir():
        raise ValueError('Pinned macOS framework absent')
    binary = framework / 'Versions/A/WebRTC'
    if digest(binary) != APPLE_RTC_MAC_BINARY_SHA256:
        raise ValueError('Extracted macOS SDK image changed')
    executable = directory / 'received-sdk'
    sources = ('apple/ReceivedAudioSources.swift', 'apple/AppleReceivedAudioSources.swift',
               'tool/ci/tests/native/apple_received_audio_sdk_test.swift')
    architecture = platform.machine()
    if architecture not in ('arm64', 'x86_64'):
        raise ValueError('Unsupported native SDK fixture architecture')
    subprocess.run(['swiftc', '-swift-version', '5', '-warnings-as-errors',
                    '-strict-concurrency=complete', '-parse-as-library',
                    '-target', architecture + '-apple-macos12.0',
                    *(str(root / name) for name in sources), '-F', str(frameworks),
                    '-framework', 'WebRTC', '-Xlinker', '-rpath', '-Xlinker', str(frameworks),
                    '-o', str(executable)], check=True)
    result = subprocess.run([str(executable), str(binary)], capture_output=True, text=True, check=True, timeout=180)
    cases = ('pinned-runtime', 'fresh-native-wrappers', 'original-track-retained', 'peer-scope', 'retirement')
    lines = result.stdout.splitlines()
    if (lines[:-1] != ['APPLE_RECEIVED_SDK_CASE_OK:' + case for case in cases] or
            not re.fullmatch(r'APPLE_RECEIVED_SDK_OK:[1-9][0-9]*', lines[-1])):
        raise ValueError('Pinned SDK source identity checks did not execute')
    print(result.stdout, end='')
    print('Pinned SDK identity passed; RTP, microphone, renderer and output NOT tested')
    return frameworks


def check_recording_aac(root, frameworks):
    """Real owned files and synthetic PCM through the actual Apple encoder/renderer."""
    directory = root / 'build/native-recording-aac'
    directory.mkdir(parents=True, exist_ok=False)
    executable = directory / 'recording-aac'
    sources = ('apple/RecordingOutputFile.swift', 'apple/RecordingPcmQueue.swift', 'apple/RecordingVideoQueue.swift',
               'apple/AppleRecordingRenderer.swift', 'apple/RecordingAacWorker.swift',
               'apple/RecordingContainer.swift', 'apple/AppleAacInspection.swift',
               'apple/RecordingCaptureOwner.swift', 'apple/RecordingVoiceMemoProgram.swift',
               'apple/AppleVoiceMemoMicrophone.swift', 'tool/ci/tests/native/apple_recording_aac_test.swift')
    subprocess.run(['swiftc', '-swift-version', '5', '-warnings-as-errors',
                    '-strict-concurrency=complete', '-parse-as-library',
                    '-target', platform.machine() + '-apple-macos12.0',
                    *(str(root / name) for name in sources), '-F', str(frameworks),
                    '-framework', 'WebRTC', '-Xlinker', '-rpath', '-Xlinker', str(frameworks),
                    '-o', str(executable)], check=True)
    try:
        result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired as error:
        for output in (error.stdout, error.stderr):
            if output:
                print(output.decode('utf-8', errors='replace') if isinstance(output, bytes) else output, end='')
        raise
    print(result.stdout, end='')
    print(result.stderr, end='')
    cases = ('mono-16k', 'mono-48k-blocks', 'stereo-48k-blocks', 'stereo-44100-blocks',
             'no-input', 'stop-before-start', 'wrong-media-type', 'sync-failure', 'write-failure',
             'invalid-renderer-format', 'queue-overrun', 'existing-output', 'independent-workers',
             'repeated-finalization', 'live-multiple-segments', 'voice-memo-original-loan',
             'voice-memo-cmaf-prefix-after-cut',
             'voice-memo-input-converts-and-drains-each-route',
             'voice-memo-input-trims-partial-block')
    lines = result.stdout.splitlines()
    if (result.returncode != 0 or
            [line for line in lines if line.startswith('APPLE_RECORDING_AAC_CASE_OK:')] !=
            ['APPLE_RECORDING_AAC_CASE_OK:' + case for case in cases] or
            sum(line.startswith('APPLE_RECORDING_AAC_MEDIA:') for line in lines) != 197 or
            sum(line.startswith('APPLE_RECORDING_INSPECTION_OK:') for line in lines) != 5 or
            not re.fullmatch(r'APPLE_RECORDING_AAC_OK:[1-9][0-9]*', lines[-1] if lines else '')):
        raise ValueError('Actual Apple recording codec cases did not all execute')
    print('Synthetic renderer/codec/file checks passed; no RTP, microphone or physical device tested')

def check_recording_video(root):
    directory = root / 'build/native-recording-video'
    directory.mkdir(parents=True, exist_ok=False)
    executable = directory / 'recording-video'
    sources = ('apple/RecordingOutputFile.swift', 'apple/RecordingContainer.swift',
               'apple/RecordingPcmQueue.swift', 'apple/RecordingVideoQueue.swift',
               'apple/RecordingAacWorker.swift', 'apple/RecordingVideoWorker.swift',
               'apple/AppleAacInspection.swift', 'apple/AppleVideoInspection.swift',
               'tool/ci/tests/native/apple_recording_video_test.swift')
    subprocess.run(['swiftc', '-swift-version', '5', '-warnings-as-errors',
                    '-strict-concurrency=complete', '-parse-as-library',
                    '-target', platform.machine() + '-apple-macos12.0',
                    *(str(root / name) for name in sources),
                    '-framework', 'AVFoundation', '-framework', 'VideoToolbox',
                    '-o', str(executable)], check=True)
    result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=90)
    print(result.stdout, end='')
    print(result.stderr, end='')
    lines = result.stdout.splitlines()
    if (result.returncode != 0 or len(lines) != 4 or
            lines[0] != 'APPLE_RECORDING_VIDEO_CASE_OK:multiplexed-h264-aac-owner' or
            not re.fullmatch(r'APPLE_RECORDING_VIDEO_TIMELINE:-?\d+,\d+,-?\d+,\d+,\d+,\d+', lines[1]) or
            lines[2] != 'APPLE_RECORDING_VIDEO_CASE_OK:missing-received-video-refused' or
            lines[3] != 'APPLE_RECORDING_VIDEO_OK:2'):
        raise ValueError('Actual Apple audiovisual recording cases did not all execute')


def check_private_internet_curve(binary):
    symbols = subprocess.run(['xcrun', 'nm', '-gjU', str(binary)], check=True,
                             capture_output=True, text=True).stdout.splitlines()
    prefix = '_nonet_internet_curve_'
    names = {name.removeprefix(prefix) for name in symbols if name.startswith(prefix)}
    if names != {'open', 'close', 'public', 'shared_x', 'sign', 'verify'}:
        raise ValueError('The linked Apple build lacks the exact curve entry points')
    if any(name.startswith('_secp256k1_') for name in symbols):
        raise ValueError('Unexpected public libsecp256k1 symbol')


def check_selected_share_text(root):
    directory = root / 'build/native-selected-share-text'
    directory.mkdir(parents=True, exist_ok=False)
    executable = directory / 'selected-share-text'
    sources = ('ios/ShareExtension/ShareViewController.swift', 'ios/SharedContent/AppleShareInbox.swift',
               SELECTED_TEXT_TEST)
    sdk = ['xcrun', '--sdk', 'iphonesimulator']
    sdk_path = subprocess.check_output([*sdk, '--show-sdk-path'], text=True).strip()
    subprocess.run([*sdk, 'swiftc', '-sdk', sdk_path, '-swift-version', '5',
                    '-warnings-as-errors', '-parse-as-library',
                    '-target', platform.machine() + '-apple-ios15.0-simulator',
                    *(str(root / name) for name in sources), '-o', str(executable)], check=True)
    simctl = ['xcrun', 'simctl']
    devices = json.loads(subprocess.check_output([*simctl, 'list', '-j', 'devices', 'available'],
                                                 text=True))['devices']
    candidates = []
    for runtime, entries in devices.items():
        version = re.fullmatch(r'com\.apple\.CoreSimulator\.SimRuntime\.iOS-([0-9]+(?:-[0-9]+)*)', runtime)
        if version:
            for device in entries:
                device_type = device.get('deviceTypeIdentifier', '')
                if device_type.startswith('com.apple.CoreSimulator.SimDeviceType.iPhone-'):
                    candidates.append((tuple(map(int, version[1].split('-'))), runtime, device_type))
    if not candidates:
        raise ValueError('An installed iPhone simulator is required for the selected-text provider fixture')
    _, runtime, device_type = max(candidates)
    simulator = subprocess.check_output([*simctl, 'create', 'NoNetChat selected text', device_type, runtime],
                                         text=True, timeout=60).strip()
    try:
        subprocess.run([*simctl, 'bootstatus', simulator, '-b'], check=True, timeout=300)
        try:
            result = subprocess.run([*simctl, 'spawn', simulator, str(executable)],
                                    capture_output=True, text=True, timeout=180, check=True)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            for output, stream in ((error.stdout, sys.stdout), (error.stderr, sys.stderr)):
                if output:
                    partial = output.decode('utf-8', errors='replace') if isinstance(output, bytes) else output
                    print(partial, end='', file=stream, flush=True)
            raise
    finally:
        subprocess.run([*simctl, 'shutdown', simulator], capture_output=True, timeout=60)
        subprocess.run([*simctl, 'delete', simulator], timeout=60)
    if result.stdout.strip() != 'NATIVE_SELECTED_TEXT_PROVIDER_OK':
        raise ValueError('The actual Apple selected-text provider fixture did not pass')
    print(result.stdout, end='')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    snap = sub.add_parser('snapshot')
    snap.add_argument('destination', type=Path)
    snap.add_argument('--revision', required=True)
    sub.add_parser('verify')
    sub.add_parser('prepare')
    sub.add_parser('build')
    args = parser.parse_args()
    if args.command == 'snapshot':
        snapshot(ROOT, args.destination, args.revision)
        print('Created an allowlisted snapshot without Git history')
    elif args.command == 'verify':
        verify_snapshot(ROOT)
        print('Public snapshot contains only allowlisted Apple compilation files')
    else:
        if args.command == 'build':
            check_media_ownership(ROOT)
            check_selected_share_text(ROOT)
            frameworks = check_received_audio_sdk(ROOT)
            check_recording_aac(ROOT, frameworks)
            check_recording_video(ROOT)
        target = prepare(ROOT)
        if args.command == 'build':
            subprocess.run(['flutter', 'pub', 'get'], cwd=target, check=True)
            subprocess.run(['flutter', 'build', 'ios', '--release', '--no-codesign'], cwd=target, check=True)
            subprocess.run(['flutter', 'build', 'macos', '--release'], cwd=target, check=True)
            binary = target / 'build/macos/Build/Products/Release/nonet_apple_validation.app/Contents/MacOS/nonet_apple_validation'
            runner = target / 'build/ios/iphoneos/Runner.app'
            check_embedded_share_extension(runner)
            check_private_internet_curve(runner / 'Runner')
            check_private_internet_curve(binary)
            try:
                result = subprocess.run([str(binary), '--nonet-registration-fixture'],
                                        capture_output=True, text=True, timeout=120)
            except subprocess.TimeoutExpired as error:
                # run() already stopped and joined this disposable test process.
                # Keep its exact partial trace instead of hiding the wait stage.
                for output in (error.stdout, error.stderr):
                    if output:
                        print(output.decode('utf-8', errors='replace') if isinstance(output, bytes) else output, end='')
                raise
            print(result.stdout, end='')
            print(result.stderr, end='')
            cases = ('actual-generated-registration', 'public-forwarding', 'publication-retirement',
                     'two-real-engines', 'explicit-retirement')
            lines = result.stdout.splitlines()
            if (result.returncode != 0 or
                    any('APPLE_REGISTRATION_CASE_OK:' + case not in lines for case in cases) or
                    not any(re.fullmatch(r'APPLE_REGISTRATION_OK:[1-9][0-9]*', line) for line in lines)):
                raise ValueError('Actual Apple registration runtime did not pass')
            print('Actual Flutter registration passed; no RTP, microphone, renderer or output tested')
            print('Native compilation passed; full NoNetChat app and radios are NOT validated')


if __name__ == '__main__':
    main()
