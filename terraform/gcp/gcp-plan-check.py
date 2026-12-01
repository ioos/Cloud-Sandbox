"""Check the saved initial example plan and ADC access without applying changes."""

import json
from pathlib import Path
import subprocess
import urllib.request

gcp_dir = Path(__file__).resolve().parent
tf = ['terraform', '-chdir=' + str(gcp_dir)]
def run(args):
    return subprocess.run(args, capture_output=True, text=True, timeout=60)

review = run(tf + ['show', '-json', 'head-node.tfplan'])
assert review.returncode == 0, review.stderr
plan = json.loads(review.stdout)
changes = plan['resource_changes']
assert len(changes) == 9
assert all(c['change']['actions'] == ['create'] for c in changes)
values = {c['address']: c['change']['after'] for c in changes}
assert all(c['provider_name'] == 'registry.terraform.io/hashicorp/google' for c in changes)
vm = values['google_compute_instance.head_node']
assert vm['project'] == 'gcp-ioos-sandbox' and vm['machine_type'] == 'e2-micro'
assert vm['zone'] == 'us-east1-b'
assert vm['boot_disk'][0]['auto_delete']
disk = vm['boot_disk'][0]['initialize_params'][0]
assert disk['size'] == 30 and disk['type'] == 'pd-standard'
assert disk['image'].endswith('/family/rocky-linux-10')
assert vm['metadata']['enable-oslogin'] == 'TRUE'
assert vm['metadata']['block-project-ssh-keys'] == 'TRUE'
assert not vm.get('metadata_startup_script')
assert all(vm['shielded_instance_config'][0].values())
fw = values['google_compute_firewall.iap_ssh']
assert fw['source_ranges'] == ['35.235.240.0/20']
assert fw['allow'] == [{'ports': ['22'], 'protocol': 'tcp'}]
assert fw['target_service_accounts'] == [values['google_service_account.head_node']['email']]
assert not any('iam_member' in c['type'] or 'iam_binding' in c['type'] for c in changes)
assert all(not c['change']['after']['disable_on_destroy'] for c in changes if c['type'] == 'google_project_service')
print('PASS: saved plan has exactly 9 Google-only additions, IAP-only SSH, scoped target identity, secure guest metadata, correct disposable disk, and no IAM grants.')

invalid = run(tf + ['plan', '-input=false', '-refresh=false', '-no-color', '-var-file=my.tfvars', '-var=availability_zone=us-central1-a'])
assert invalid.returncode == 1
assert 'availability_zone must be within preferred_region' in invalid.stderr + invalid.stdout
print('PASS: a zone from a different region is rejected before deployment.')

# Keep the token in memory and never write it to tool output or a file.
token = run(['gcloud', 'auth', 'application-default', 'print-access-token'])
assert token.returncode == 0, 'ADC refresh failed; rerun gcloud auth application-default login.'
request = urllib.request.Request(
    'https://cloudresourcemanager.googleapis.com/v1/projects/gcp-ioos-sandbox',
    headers={'Authorization': 'Bearer ' + token.stdout.strip()},
)
with urllib.request.urlopen(request, timeout=30) as response:
    project = json.load(response)
assert project['projectId'] == 'gcp-ioos-sandbox' and project['lifecycleState'] == 'ACTIVE'
print('PASS: local ADC refreshed successfully and accessed the active target project through the Google API.')
