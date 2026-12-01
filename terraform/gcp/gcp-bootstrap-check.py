"""Smoke-check startup.sh with mocked packages and temporary filesystem paths."""

import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

source = Path(__file__).resolve().with_name('startup.sh').read_text()
with tempfile.TemporaryDirectory(prefix='gcp-bootstrap-test-') as tmp:
    root = Path(tmp)
    bins = root / 'bin'
    bins.mkdir()
    for name, body in {
        'dnf': '#!/bin/bash\nprintf "called\\n" >> "$MOCK_DNF_CALLS"\nexit "${MOCK_DNF_EXIT:-0}"\n',
        'flock': '#!/bin/bash\nexit 0\n',
        'sha256sum': '#!/bin/bash\nexec /usr/bin/shasum -a 256 "$@"\n',
    }.items():
        path = bins / name
        path.write_text(body)
        path.chmod(0o755)
    script = root / 'startup.sh'
    for old, new in {
        '/var/log/cloud-sandbox-bootstrap.log': str(root / 'bootstrap.log'),
        '/run/cloud-sandbox-bootstrap.lock': str(root / 'bootstrap.lock'),
        '/var/lib/cloud-sandbox': str(root / 'state'),
        '0755 /save': '0755 ' + str(root / 'save'),
    }.items():
        assert old in source
        source = source.replace(old, new)
    script.write_text(source)
    calls = root / 'dnf-calls'
    env = dict(os.environ, PATH=str(bins) + os.pathsep + os.environ['PATH'], MOCK_DNF_CALLS=str(calls))
    def run(fail=False):
        return subprocess.run(['/bin/bash', str(script)], env=dict(env, MOCK_DNF_EXIT='45' if fail else '0'), capture_output=True, text=True)
    marker = root / 'state/bootstrap.sha256'
    first = run()
    assert first.returncode == 0, first.stdout + first.stderr
    assert marker.read_text().strip() == hashlib.sha256(script.read_bytes()).hexdigest()
    assert (root / 'save').stat().st_mode & 0o777 == 0o755
    second = run()
    assert second.returncode == 0 and 'already complete' in second.stdout
    assert len(calls.read_text().splitlines()) == 1
    old_marker = marker.read_text()
    script.write_text(source + '\n# New bootstrap revision\n')
    failed = run(fail=True)
    assert failed.returncode == 45 and 'Bootstrap failed' in failed.stdout
    assert marker.read_text() == old_marker
    assert run().returncode == 0
    assert marker.read_text().strip() == hashlib.sha256(script.read_bytes()).hexdigest()
    assert len(calls.read_text().splitlines()) == 3
    assert run().returncode == 0
    assert len(calls.read_text().splitlines()) == 3
    print('PASS: initial setup, completion hash, directory permissions, unchanged reboot, failed revision, successful retry, subsequent skip.')
    print('dnf and flock mocked; filesystem writes redirected to a temporary directory.')
