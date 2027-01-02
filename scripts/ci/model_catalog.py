#!/usr/bin/env python3
"""Compare the on-device model catalogs with Hugging Face: file names, byte counts and SHA-256.

A mismatch fails. An unreachable Hugging Face only warns, so offline work is not blocked.
Standard library only.
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import sys
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
CATALOGS = (
    ('ios/Sources/TodayCore/OfflineModelCatalog.swift', 'mlx-community/Qwen3.5-2B-4bit'),
    ('ios/Sources/TodayCore/TinyASRModelCatalog.swift', 'TelegramMessenger/TinyASR'),
)
ENTRY = re.compile(r'(?:filename|remotePath):\s*"([^"]+)",\s*'
                   r'(?:expected|compressed)ByteCount:\s*([\d_]+),\s*'
                   r'(?:sha256|compressedSHA256):\s*"([0-9a-f]+)"')
REVISION = re.compile(r'static let revision = "([0-9a-f]{40})"')


def parse(source, repo):
    revision = REVISION.search(source)
    entries = [(path, int(size.replace('_', '')), sha) for path, size, sha in ENTRY.findall(source)]
    if not revision or not entries or repo not in source:
        raise ValueError(f'{repo}: cannot read the catalog')
    return revision.group(1), entries


def mismatches(entries, tree):
    remote = {item['path']: item for item in tree}
    problems = []
    for path, size, sha in entries:
        item = remote.get(path)
        if item is None:
            problems.append(f'{path}: not in the pinned revision')
            continue
        if item['size'] != size:
            problems.append(f'{path}: catalog has {size} bytes, Hugging Face has {item["size"]}')
        expected = (item.get('lfs') or {}).get('oid')
        if expected and expected != sha:
            problems.append(f'{path}: catalog has SHA-256 {sha}, Hugging Face has {expected}')
    return problems


def fetch(repo, revision):
    url = f'https://huggingface.co/api/models/{repo}/tree/{revision}?recursive=true'
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=10) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise ValueError(f'{repo}: revision {revision} does not exist') from error
            if attempt == 2:
                raise
        except OSError:
            if attempt == 2:
                raise


def check(catalog):
    path, repo = catalog
    try:
        revision, entries = parse((ROOT / path).read_text(), repo)
        return [f'{path}: {problem}' for problem in mismatches(entries, fetch(repo, revision))]
    except ValueError as error:
        return [str(error)]
    except OSError as error:
        print(f'warning: model catalog not checked, {repo} unreachable: {error}', file=sys.stderr)
        return []


def main():
    with ThreadPoolExecutor() as pool:
        problems = [problem for found in pool.map(check, CATALOGS) for problem in found]
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
