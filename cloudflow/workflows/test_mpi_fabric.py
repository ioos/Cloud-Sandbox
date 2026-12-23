"""Offline launcher checks. No MPI installation, cloud access or model inputs required."""

import subprocess
import tempfile
import unittest
from pathlib import Path


WORKFLOWS = Path(__file__).resolve().parent
HOSTS = '10.0.0.3,10.0.0.4'
OPTIONS = f'-launcher ssh -hosts {HOSTS} -np 4 -ppn 2'


class LauncherTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = self.root / 'bash_env'
        # Simulate a module that overwrites the provider. Keep UFS away from /com.
        self.env.write_text("""
module() {
    if [[ $1 == load ]]; then
        export BEFORE_LOAD=$I_MPI_OFI_LIBRARY_INTERNAL
        export FI_PROVIDER=efa I_MPI_OFI_PROVIDER=efa I_MPI_OFI_LIBRARY_INTERNAL=0
        export FI_PROVIDER_PATH=/opt/amazon/efa/lib64/libfabric
        export LD_LIBRARY_PATH=/model/lib:/opt/amazon/efa/lib64:/intel/lib
    fi
}
nproc() { echo 8; }
# Workstations can prohibit the unlimited stack requested on Linux workers.
ulimit() { return 0; }
mkdir() {
    if [[ $* != '-p /com/ufs-weather-model/RT' ]]; then
        command mkdir "$@"
    fi
}
""")
        # Record the actual arguments and exported settings at the process boundary.
        self.stub = self.root / 'mpirun'
        self.stub.write_text('''#!/bin/bash
echo "ARGS=$*" > "$REPORT"
env >> "$REPORT"
''')
        self.stub.chmod(0o755)

    def launch(self, provider, script, *args):
        report = self.root / 'report'
        report.write_text('')
        env = dict(PATH=f'{self.root}:/usr/bin:/bin', BASH_ENV=str(self.env),
                   CLOUD_PROVIDER=provider, REPORT=str(report), FI_PROVIDER='site')
        run = subprocess.run(['bash', WORKFLOWS / script, *args], env=env,
                             cwd=self.root, capture_output=True, text=True, timeout=10)
        self.assertEqual(run.returncode, 0, run.stderr)
        return dict(line.split('=', 1) for line in report.read_text().splitlines() if '=' in line)

    def forecast(self, provider, app):
        return self.launch(provider, 'fcst_launcher.sh', '20260101', '00', self.root,
                           self.root, self.root, '4', '2', HOSTS, app, 'model', '1')

    def test_gcp_after_module_load(self):
        for app, args in [('secofs', '1'), ('necofs', '--casename=necofs --LOGFILE=necofs.out')]:
            with self.subTest(app=app):
                env = self.forecast('gcp', app)
                self.assertEqual(env['ARGS'], f'{OPTIONS} model {args}')
                self.assertEqual(env['BEFORE_LOAD'], '1')
                self.assertEqual(env['I_MPI_OFI_LIBRARY_INTERNAL'], '1')
                self.assertEqual(env['I_MPI_FABRICS'], 'shm:ofi')
                self.assertEqual(env['I_MPI_OFI_PROVIDER'], 'tcp')
                self.assertEqual(env['FI_PROVIDER'], 'tcp')
                self.assertEqual(env['LD_LIBRARY_PATH'], '/model/lib:/intel/lib')
                self.assertNotIn('FI_PROVIDER_PATH', env)
                self.assertEqual(env['I_MPI_PORT_RANGE'], '20000:20999')
                self.assertEqual(env['FI_TCP_PORT_LOW_RANGE'], '21000')
                self.assertEqual(env['FI_TCP_PORT_HIGH_RANGE'], '21999')

    def test_aws_efa(self):
        env = self.forecast('aws', 'secofs')
        self.assertEqual(env['BEFORE_LOAD'], '0')
        self.assertEqual(env['I_MPI_OFI_PROVIDER'], 'efa')
        self.assertEqual(env['I_MPI_FABRICS'], 'ofi')
        self.assertEqual(env['FI_PROVIDER_PATH'], '/opt/amazon/efa/lib64/libfabric')
        self.assertNotIn('I_MPI_PORT_RANGE', env)

    def test_eccofs_handoff(self):
        jobs = self.root / 'jobs'
        jobs.mkdir()
        (jobs / 'fcstrun.sh').symlink_to(self.stub)
        for provider, expected in [('local', 'site'), ('unknown', 'site'), ('gcp', 'tcp'), ('aws', 'efa')]:
            with self.subTest(provider=provider):
                env = self.forecast(provider, 'eccofs')
                self.assertEqual(env['FI_PROVIDER'], expected)
                self.assertEqual(env['MPIOPTS'], OPTIONS)
                self.assertEqual(env['ARGS'], '20260101 00')

    def test_roms_and_fvcom_experiments(self):
        (self.root / 'workflows').symlink_to(WORKFLOWS)
        (self.root / 'ocean.in').touch()
        for model, input_arg, suffix in [('roms', 'ocean.in', ''), ('fvcom', 'bay', ' --casename=bay')]:
            with self.subTest(model=model):
                env = self.launch('gcp', 'experiment_launcher.sh', model + '_experiment',
                                  'basic', '4', '2', HOSTS, self.root, 'model', input_arg)
                self.assertEqual(env['I_MPI_OFI_PROVIDER'], 'tcp')
                self.assertEqual(env['ARGS'], f'{OPTIONS} model{suffix}')

    def test_ufs_handoff(self):
        tests = self.root / 'ufs-weather-model' / 'tests'
        tests.mkdir(parents=True)
        (tests / 'rt.sh').symlink_to(self.stub)
        for provider, hosts, ppn, prefix in [('gcp', HOSTS, '2', '/mnt/nfs/fs1'),
                                             ('aws', HOSTS, '24', '/mnt/efs/fs1'),
                                             ('local', 'localhost', '4', '/mnt/efs/fs1')]:
            with self.subTest(provider=provider):
                env = self.launch(provider, 'ufs_launcher.sh', self.root, self.root,
                                  'irene', 'YES', hosts, '4', '2')
                self.assertEqual(env['CFPPN'], ppn)
                self.assertEqual(env['dprefix'], prefix)
                self.assertEqual(env['FI_PROVIDER'], 'tcp' if provider == 'gcp' else 'site')
                self.assertIn('-x -a IOOS', env['ARGS'])


if __name__ == '__main__':
    unittest.main()
