#!/usr/bin/env python3
"""Bootstrap inventory; source-public declarations are not reachable API proofs."""
import argparse
from collections import Counter
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


class Headings(HTMLParser):
    def __init__(self):
        super().__init__()
        self.rows = []
        self.current = None

    def handle_starttag(self, tag, attrs):
        if re.fullmatch(r'h[1-6]', tag):
            self.current = {'level': int(tag[1]), 'id': dict(attrs).get('id'), 'text': ''}

    def handle_data(self, data):
        if self.current is not None:
            self.current['text'] += data

    def handle_endtag(self, tag):
        if self.current is not None and tag == f"h{self.current['level']}":
            self.current['text'] = ' '.join(self.current['text'].split())
            self.rows.append(self.current)
            self.current = None


def digest(data):
    return hashlib.sha256(data).hexdigest()


def run(*args):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(f"{args[0]} {args[1]} exited {result.returncode}: {result.stderr.decode(errors='replace')[:4000]}")
    return result.stdout


def env_field(text, name):
    match = re.search(r'\.' + re.escape(name) + r'\s*=\s*("(?:[^"\\]|\\.)*")', text)
    if not match:
        raise ValueError(f'zig env omitted {name}')
    return json.loads(match[1])


def commands(text):
    if 'Commands:' not in text or 'General Options:' not in text:
        raise ValueError('zig help omitted the commands section')
    section = text.split('Commands:', 1)[1].split('General Options:', 1)[0]
    entries = []
    for line in section.splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r'\s{2}(\S+)\s{2,}(.+)', line)
        if not match:
            raise ValueError(f'unrecognized zig help command: {line!r}')
        entries.append({'name': match[1], 'description': match[2]})
    if not entries:
        raise ValueError('zig help contained no commands')
    return entries


def inventory(zig, expected_version=None):
    version = run(zig, 'version').decode().strip()
    if expected_version is not None and version != expected_version:
        raise ValueError(f'build.zig.zon requires Zig {expected_version}, found {version}. Select it with --zig.')
    env = run(zig, 'env').decode()
    std_dir = Path(env_field(env, 'std_dir'))
    lib_dir = Path(env_field(env, 'lib_dir'))
    executable = Path(env_field(env, 'zig_exe'))
    langref = lib_dir.parent / 'doc' / 'langref.html'
    help_bytes = run(zig, '--help')
    targets = run(zig, 'targets')
    source_files = sorted(std_dir.rglob('*.zig'))
    helper = Path(__file__).with_name('zig-stdlib-inventory.zig')
    with tempfile.TemporaryDirectory(prefix='cell-zig-parity-') as scratch:
        binary = str(Path(scratch) / 'inventory')
        run(zig, 'build-exe', str(helper), '-j1', '-O', 'ReleaseSafe', '-femit-bin=' + binary)
        root_names = sorted(json.loads(run(binary, '--std-root')))
        rows = []
        # Keep each argv bounded while preserving source order.
        for start in range(0, len(source_files), 100):
            raw = run(binary, *(str(p) for p in source_files[start:start + 100]))
            rows.extend(json.loads(line) for line in raw.splitlines())
    if not rows or [Path(row['path']) for row in rows] != source_files:
        raise ValueError('stdlib extractor returned an incomplete or reordered file list')
    for row in rows:
        path = Path(row['path'])
        row['path'] = path.relative_to(std_dir).as_posix()
        row['sha256'] = digest(path.read_bytes())
    parser = Headings()
    langref_bytes = langref.read_bytes()
    parser.feed(langref_bytes.decode())
    manifest = [{'path': row['path'], 'sha256': row['sha256']} for row in rows]
    return {
        'schema_version': 1,
        'purpose': 'bootstrap development tooling; not Cell self-hosting',
        'coverage': {
            'stdlib': 'AST public function/constant/variable declarations in all std .zig files, including nested and unreachable declarations',
            'reachable_api': 'std root names reflected only; aliases, comptime branches and generated types require semantic analysis',
            'language': 'local language-reference headings, not a complete capability or builtin inventory',
            'targets': 'verbatim zig targets ZON; availability does not prove target execution',
        },
        'zig': {'version': version, 'executable_sha256': digest(executable.read_bytes())},
        'stdlib': {'manifest_sha256': digest(json.dumps(manifest, sort_keys=True, separators=(',', ':')).encode()),
                   'root_names': root_names,
                   'file_count': len(rows), 'declaration_count': sum(len(r['declarations']) for r in rows), 'files': rows},
        'language_reference': {'sha256': digest(langref_bytes), 'headings': parser.rows},
        'commands': {'help_sha256': digest(help_bytes), 'entries': commands(help_bytes.decode())},
        'targets': {'sha256': digest(targets), 'zon': targets.decode()},
        'extractor_sha256': digest(helper.read_bytes()),
        'driver_sha256': digest(Path(__file__).read_bytes()),
    }


def serialize(data):
    return (json.dumps(data, sort_keys=True, indent=2, ensure_ascii=False) + '\n').encode()


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate contract key {key!r}')
        result[key] = value
    return result


def check_contracts(data, contracts):
    """Check coverage against fresh inputs without revising any of the pins."""
    failures = []
    for field, actual in {
        'schema_version': data['schema_version'],
        'zig_version': data['zig']['version'],
        'inventory_sha256': digest(serialize(data)),
        'language_reference_sha256': data['language_reference']['sha256'],
        'stdlib_manifest_sha256': data['stdlib']['manifest_sha256'],
        'targets_sha256': data['targets']['sha256'],
    }.items():
        if contracts[field] != actual:
            failures.append(f'{field}: expected {contracts[field]}, found {actual}')

    def group_entries(label):
        for group, entries in contracts[label].items():
            if not isinstance(entries, list) or not entries:
                raise ValueError(f'{label}.{group}: expected a nonempty list')
            yield from entries

    def compare(label, expected, entries):
        counts = Counter(entries)
        if not expected or len(expected) != len(set(expected)):
            raise ValueError(f'{label}: empty or duplicate inventory entries')
        for problem, values in (
            ('missing', set(expected) - counts.keys()),
            ('extra', counts.keys() - set(expected)),
            ('duplicate', {name for name, count in counts.items() if count > 1}),
        ):
            if values:
                failures.append(f'{label}: {problem} {sorted(values)}')

    headings = data['language_reference']['headings']
    indices = []
    for first, last in group_entries('heading_groups'):
        if type(first) is not int or type(last) is not int or not 0 <= first <= last < len(headings):
            raise ValueError(f'heading_groups: invalid range {first}..{last}')
        indices.extend(range(first, last + 1))
    compare('heading_groups', range(len(headings)), indices)
    files = data['stdlib']['files']
    roots = data['stdlib']['root_names']
    compare('std.zig declarations vs reflected names', roots,
            (d['name'] for f in files if f['path'] == 'std.zig' for d in f['declarations'] if d['root']))
    for label, expected in {
        'builtin_groups': [h['id'] for h in headings if h['text'].startswith('@')],
        'stdlib_root_groups': roots,
        'stdlib_file_groups': {f['path'].split('/')[0] if '/' in f['path'] else '' for f in files},
        'command_groups': [entry['name'] for entry in data['commands']['entries']],
    }.items():
        compare(label, expected, group_entries(label))
    if failures:
        raise ValueError('\n'.join(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zig', default='zig')
    parser.add_argument('--check-contracts', action='store_true',
                        help='verify the pinned inventory and curated coverage map instead of writing JSON')
    args = parser.parse_args()
    try:
        if not args.check_contracts:
            sys.stdout.buffer.write(serialize(inventory(args.zig)))
            return
        repo = Path(__file__).resolve().parents[1]
        pin = env_field((repo / 'build.zig.zon').read_text(), 'minimum_zig_version')
        data = inventory(args.zig, pin)
        contracts = json.loads((repo / 'docs/zig-parity-contracts.json').read_bytes(),
                               object_pairs_hook=unique_keys)
        check_contracts(data, contracts)
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, AttributeError) as error:
        parser.exit(1, f'zig-parity: {error}\n')
    print(f"Zig {pin}: inventory and coverage partitions verified ({len(data['stdlib']['root_names'])} reflected std root names)")


if __name__ == '__main__':
    main()
