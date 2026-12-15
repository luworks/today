#!/usr/bin/env python3
"""One bounded real HTTPS account→Luna agent step→revocation smoke; synthetic data only.
The server enforces the cumulative evaluation cap. Never prints tokens/passwords.
"""
import argparse
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import time
import urllib.error
import urllib.request


# One first-step tool call per synthetic utterance. No device tool is executed.
CASES = [
    ('明早七点半叫我起床', ['alarm']),
    ('明天下午三点提醒我交报告', ['reminder']),
    ('帮我添加日程，明天上午九点十五分到十点四十五分开会', ['event']),
    ('明早七点叫我起床，上午九点到十点开会，下午三点提醒我交报告', ['alarm', 'event', 'reminder']),
    ('给我设个起床闹钟', []),
]


def synthesize(phrase):
    with tempfile.TemporaryDirectory() as directory:
        raw, clip = (Path(directory) / name for name in ('speech.aiff', 'speech.m4a'))
        subprocess.run(['say', '-v', 'Tingting', '-o', raw, phrase], check=True)
        subprocess.run(['afconvert', '-f', 'm4af', '-d', 'aac', raw, clip], check=True)
        return clip.read_bytes()


def capture_cases(request, token, results, voice, first_text):
    context = '\n[Context from the app, not the user]\nnow: Tue 2026-12-15 08:30 (America/Los_Angeles)\nlanguage: zh\nscreen: Ask chat'
    for phrase, expected in CASES:
        text = phrase
        if voice and not results:
            text = first_text
        elif voice:
            status, transcript = request('/v1/transcriptions', synthesize(phrase), token)
            assert status == 200, (status, transcript.get('error'))
            text = transcript['text']
        payload = {'tools_version': 'v1', 'run_id': 'qa-capture-' + secrets.token_hex(8),
                   'input': [{'role': 'user', 'content': text + context}]}
        status, reply = request('/v1/responses', payload, token)
        assert status == 200, (status, reply.get('error'))
        calls = [item for item in reply['output'] if item['type'] == 'function_call']
        items = [item for call in calls if call['name'] == 'propose_create'
                 for item in json.loads(call['arguments'])['items']]
        kinds = [item['kind'] for item in items]
        passed = (reply['status'] == 'completed' and kinds == expected
                  and all(call['name'] == 'propose_create' for call in calls)
                  and (bool(expected) or (not calls and any(i['type'] == 'message' for i in reply['output']))))
        # A correct list of kinds can still hide a contradictory "tomorrow morning afternoon".
        day_match = None
        if expected == ['alarm', 'event', 'reminder']:
            times = [item.get('when_text') or '' for item in items]
            day_match = (len(times) == 3 and times[0].startswith(('明早', '明天早上', '明天上午'))
                         and times[1].startswith(('明天上午', '明早', '明天早上'))
                         and not times[1].startswith(('明早上午', '明早早上'))
                         and times[2].startswith(('明天下午', '明日下午')))
        results.append(dict(phrase=phrase, transcript=text, expected=expected, items=items,
                            kinds_match=passed, shared_day_match=day_match))
    assert all(case['kinds_match'] and case['shared_day_match'] is not False
               for case in results), 'Inspect capture mismatches in receipt'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', default='https://today-luna-api.1031luy.workers.dev')
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--capture', choices=['text', 'voice'], help='Also evaluate five synthetic first-turn cases')
    args = parser.parse_args()
    if args.output.exists():
        raise SystemExit('Existing smoke receipt; refusing a duplicate paid run')
    events = []

    def request(path, body=None, token=None, method='POST'):
        headers = {'Content-Type': 'application/json', 'User-Agent': 'TodayAPISmoke/1.0'}
        if token:
            headers['Authorization'] = 'Bearer ' + token
        if isinstance(body, bytes):
            headers['Content-Type'] = 'audio/mp4'
            data = body
        else:
            data = json.dumps(body).encode() if body else None
        req = urllib.request.Request(args.base + path, data=data,
                                     headers=headers, method=method)
        start = time.monotonic()
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                status, raw = response.status, response.read()
        except urllib.error.HTTPError as error:
            status, raw = error.code, error.read()
        events.append({'path': path, 'method': method, 'status': status, 'seconds': time.monotonic()-start})
        try:
            result = json.loads(raw)
        except ValueError:
            result = {'error': 'non_json_response'}
        if status >= 400:
            events[-1].update(error=result.get('error'), upstream_status=result.get('upstream_status'))
        return status, result

    result, cleanup_token = {}, None
    try:
        assert request('/health', method='GET')[0] == 200
        assert request('/v1/responses', {})[0] == 401
        username, password = 'qa-' + secrets.token_hex(8), secrets.token_urlsafe(32)
        status, session = request('/auth/register', {'username': username, 'password': password})
        assert status == 200, (status, session.get('error'))
        cleanup_token = session['token']
        status, login = request('/auth/login', {'username': username, 'password': password})
        assert status == 200, (status, login.get('error'))
        second = login['token']
        assert second != cleanup_token and len(second) == 64
        if args.capture == 'voice':
            status, transcript = request('/v1/transcriptions', synthesize(CASES[0][0]), cleanup_token)
            result['voice_probe'] = {'status': status, 'text': transcript.get('text')}
        # One agent step (agent mode is the only mode): one new run, plain-text reply, no tools.
        payload = {'tools_version': 'v1', 'run_id': 'qa-smoke-' + secrets.token_hex(8),
                   'input': [{'role': 'user', 'content': '[QA] smoke test: reply with the single word OK. Do not call any tools.'}]}
        status, response = request('/v1/responses', payload, cleanup_token)
        assert status == 200, (status, response.get('error'))
        assert response['status'] == 'completed' and response['model'] == 'gpt-6-luna'
        assert request('/auth/session', token=cleanup_token, method='GET')[1]['runsUsed'] == 1
        if args.capture:
            result['cases'] = []
            first_text = result.get('voice_probe', {}).get('text')
            assert args.capture != 'voice' or first_text, 'Voice probe failed; see receipt'
            capture_cases(request, cleanup_token, result['cases'], args.capture == 'voice', first_text)
        assert request('/auth/logout', token=cleanup_token)[0] == 200
        assert request('/auth/session', token=cleanup_token, method='GET')[0] == 401
        cleanup_token = second
        result.update(response=response, distinct_sessions=True, model='gpt-6-luna', effort='low')
    finally:
        if cleanup_token:
            status, _ = request('/auth/account', token=cleanup_token, method='DELETE')
            result['test_account_deleted'] = status == 200
            result['deleted_session_rejected'] = request('/auth/session', token=cleanup_token, method='GET')[0] == 401
        result['events'] = events
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2)+'\n')
    print(json.dumps({'events': events, 'model': result.get('model'),
                      'usage': result.get('response', {}).get('usage'),
                      'test_account_deleted': result.get('test_account_deleted')}))


if __name__ == '__main__':
    main()
