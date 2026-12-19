import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch
import subprocess

spec = importlib.util.spec_from_file_location('zig_parity', Path(__file__).parents[1] / 'zig-parity.py')
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


class InventoryTests(unittest.TestCase):
    def test_headings_keep_nested_text_and_order(self):
        parser = parity.Headings()
        parser.feed('<h1 id="a"> Language <code>Types</code> </h1><p>no</p><h2>Next &amp; Last</h2>')
        self.assertEqual(parser.rows, [{'level': 1, 'id': 'a', 'text': 'Language Types'}, {'level': 2, 'id': None, 'text': 'Next & Last'}])

    def test_env_field_uses_named_zon_string(self):
        self.assertEqual(parity.env_field('.{ .std_dir = "/a/std", .version = "v" }', 'std_dir'), '/a/std')
        with self.assertRaises(ValueError):
            parity.env_field('.{ .std_dir = null }', 'std_dir')

    def test_commands_excludes_options_and_supports_punctuation(self):
        self.assertEqual(parity.commands('Commands:\n\n  c++              C compiler\n  test-obj         Object tests\n\nGeneral Options:\n  -h   Help'), [{'name': 'c++', 'description': 'C compiler'}, {'name': 'test-obj', 'description': 'Object tests'}])

    def test_commands_rejects_missing_or_truncated_lists(self):
        for text in ('', 'Commands:\nGeneral Options:',
                     'Commands:\n  fmt    Format\n  broken\nGeneral Options:'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                parity.commands(text)

    def test_wrong_compiler_fails_before_extraction(self):
        with patch.object(parity, 'run', return_value=b'old\n') as run:
            with self.assertRaisesRegex(ValueError, 'requires Zig current, found old'):
                parity.inventory('zig', 'current')
            run.assert_called_once_with('zig', 'version')

    def test_command_failure_keeps_diagnostic_and_aborts(self):
        failure = subprocess.CompletedProcess(['zig', 'version'], 1, b'', b'broken installation')
        with patch.object(parity.subprocess, 'run', return_value=failure):
            with self.assertRaisesRegex(RuntimeError, 'exited 1: broken installation'):
                parity.run('zig', 'version')

    def test_hash_is_content_sensitive(self):
        self.assertEqual(parity.digest(b'abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
        self.assertNotEqual(parity.digest(b'abc'), parity.digest(b'abd'))


class CoverageTests(unittest.TestCase):
    def setUp(self):
        self.data = {
            'schema_version': 1,
            'zig': {'version': 'current'},
            'language_reference': {'sha256': 'language', 'headings': [
                {'id': 'intro', 'text': 'Introduction'},
                {'id': 'Int', 'text': '@Int §'},
            ]},
            'commands': {'entries': [{'name': 'c++'}]},
            'stdlib': {'manifest_sha256': 'files', 'root_names': ['Io'], 'files': [
                {'path': 'std.zig', 'declarations': [
                    {'name': 'Io', 'root': True}, {'name': 'nested', 'root': False}]},
                {'path': 'Io/Reader.zig', 'declarations': [{'name': 'read', 'root': True}]},
                {'path': 'Io/net/Server.zig', 'declarations': []},
            ]},
            'targets': {'sha256': 'targets'},
        }
        self.contracts = {
            'schema_version': 1, 'zig_version': 'current',
            'inventory_sha256': parity.digest(parity.serialize(self.data)),
            'language_reference_sha256': 'language', 'stdlib_manifest_sha256': 'files',
            'targets_sha256': 'targets',
            'heading_groups': {'intro': [[0, 0]], 'builtins': [[1, 1]]},
            'builtin_groups': {'types': ['Int']}, 'command_groups': {'foreign': ['c++']},
            'stdlib_root_groups': {'io': ['Io']}, 'stdlib_file_groups': {'root': [''], 'io': ['Io']},
        }

    def test_complete_partitions_and_canonical_json(self):
        self.assertEqual(parity.serialize({'b': 1, 'a': '§'}), '{\n  "a": "§",\n  "b": 1\n}\n'.encode())
        parity.check_contracts(self.data, self.contracts)

    def test_each_binding_is_checked(self):
        for key in ('schema_version', 'zig_version', 'inventory_sha256', 'language_reference_sha256',
                    'stdlib_manifest_sha256', 'targets_sha256'):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                parity.check_contracts(self.data, {**self.contracts, key: 'stale'})

    def test_heading_ranges_are_inclusive_bounded_and_disjoint(self):
        for spans, error in (([[0, 0]], 'missing'), ([[0, 1], [1, 1]], 'duplicate'),
                             ([[1, 0]], 'invalid range'), ([[0, 2]], 'invalid range'),
                             ([[-1, 1]], 'invalid range'), ([[False, 1]], 'invalid range')):
            self.contracts['heading_groups'] = {'all': spans}
            with self.subTest(spans=spans), self.assertRaisesRegex(ValueError, error):
                parity.check_contracts(self.data, self.contracts)

    def test_coverage_reports_each_partition_error(self):
        self.contracts['builtin_groups']['second'] = ['Int']
        self.contracts['command_groups']['foreign'] = ['cc']
        self.contracts['stdlib_root_groups']['io'] = ['OldName']
        self.contracts['stdlib_file_groups']['io'] = ['Io', 'Io']
        with self.assertRaises(ValueError) as raised:
            parity.check_contracts(self.data, self.contracts)
        for message in ("builtin_groups: duplicate ['Int']", "command_groups: missing ['c++']",
                        "command_groups: extra ['cc']", "stdlib_root_groups: missing ['Io']",
                        "stdlib_file_groups: duplicate ['Io']"):
            self.assertIn(message, str(raised.exception))

    def test_source_and_compiler_must_agree_even_with_fresh_digest(self):
        self.data['stdlib']['files'][0]['declarations'][0]['root'] = False
        self.contracts['inventory_sha256'] = parity.digest(parity.serialize(self.data))
        with self.assertRaisesRegex(ValueError, 'std.zig declarations vs reflected names: missing'):
            parity.check_contracts(self.data, self.contracts)

    def test_duplicate_json_keys_cannot_hide_a_group(self):
        with self.assertRaisesRegex(ValueError, 'duplicate contract key'):
            json.loads('{"groups":{"one":["A"],"one":["B"]}}', object_pairs_hook=parity.unique_keys)


if __name__ == '__main__':
    unittest.main()
