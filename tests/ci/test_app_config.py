"""App configuration a Debug simulator build cannot catch. No network."""
from pathlib import Path
import plistlib
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'ios'
GROUP = 'group.com.luworks.today'
ENTITLEMENTS = ('One', 'TodayWidgets', 'ShareExtension')
USAGE_KEYS = ('NSCalendarsFullAccessUsageDescription', 'NSRemindersFullAccessUsageDescription',
              'NSHealthShareUsageDescription', 'NSHealthUpdateUsageDescription', 'NSMicrophoneUsageDescription')


def settings(name):
    text = (IOS / 'Config' / f'{name}.xcconfig').read_text()
    return dict(re.findall(r'^\s*([A-Z_a-z]+)\s*=\s*(.+?)\s*$', text, re.M))


def entitlements(name):
    return plistlib.loads((IOS / f'{name}.entitlements').read_bytes())


class ConfigTests(unittest.TestCase):
    def test_app_and_extensions_share_the_app_group_the_code_uses(self):
        for name in ENTITLEMENTS:
            with self.subTest(name=name):
                self.assertEqual(entitlements(name)['com.apple.security.application-groups'], [GROUP])
        self.assertIn(f'appGroup = "{GROUP}"', (IOS / 'Sources/TodayShared/WidgetSnapshot.swift').read_text())

    def test_the_app_keeps_healthkit(self):
        self.assertIs(entitlements('One')['com.apple.developer.healthkit'], True)

    def test_every_configuration_signs_with_an_existing_entitlements_file(self):
        for target, name in (('Today', 'One'), ('TodayWidgets', 'TodayWidgets'), ('TodayShare', 'ShareExtension')):
            for configuration in ('Debug', 'Release'):
                with self.subTest(target=target, configuration=configuration):
                    entry = settings(f'{target}-{configuration}')['CODE_SIGN_ENTITLEMENTS']
                    self.assertEqual(entry, f'{name}.entitlements')
                    self.assertTrue((IOS / entry).is_file())

    def test_release_app_declares_every_permission_prompt(self):
        release = settings('Today-Release')
        for key in USAGE_KEYS:
            with self.subTest(key=key):
                self.assertTrue(release.get('INFOPLIST_KEY_' + key), 'Missing required permission purpose string')

    def test_dictation_requires_only_microphone_access(self):
        for target in ('Today', 'TodayMock'):
            for configuration in ('Debug', 'Release'):
                with self.subTest(target=target, configuration=configuration):
                    info = settings(f'{target}-{configuration}')
                    self.assertTrue(info.get('INFOPLIST_KEY_NSMicrophoneUsageDescription'))
                    self.assertNotIn('INFOPLIST_KEY_NSSpeechRecognitionUsageDescription', info)

    def test_release_app_declares_exempt_encryption_so_testflight_skips_compliance(self):
        self.assertEqual(settings('Today-Release').get('INFOPLIST_KEY_ITSAppUsesNonExemptEncryption'), 'NO')

    def test_release_app_strips_every_symbol_the_dsym_already_keeps(self):
        release = settings('Today-Release')
        self.assertEqual((release['STRIP_STYLE'], release['STRIP_SWIFT_SYMBOLS']), ('all', 'YES'))
        self.assertNotIn('STRIPFLAGS', release, 'Extra strip flags turn the full strip into a debug-only strip')

    def test_release_app_cannot_write_health_data(self):
        source = (IOS / 'Sources/TodayPlatform/HealthKitSource.swift').read_text()
        write_sets = re.findall(r'\brequestAuthorization\s*\(\s*toShare:\s*([^,]+),', source)
        self.assertEqual({write_set.strip() for write_set in write_sets}, {'[]'})
        self.assertIn('HealthDebugSeed.swift', settings('Today-Release')['EXCLUDED_SOURCE_FILE_NAMES'].split())


if __name__ == '__main__':
    unittest.main()
