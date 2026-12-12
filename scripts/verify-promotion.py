"""Require successful original build evidence for the accepted task image."""
import json
import os
from pathlib import Path
import re
import subprocess


def verified_inspection(repo, build_id, inspection_id, sha, tag, digest):
    """Tie a successful reinspection to the original build and push, including its registry digest."""
    if not re.fullmatch(r'[1-9][0-9]*', inspection_id):
        raise ValueError('A successful reinspection is required')
    jobs = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/actions/runs/{build_id}/jobs']))['jobs']
    build, = [job for job in jobs if job['name'] == 'build']
    steps = {step['name']: step['conclusion'] for step in build['steps']}
    failed = [name for name, result in steps.items() if result == 'failure']
    if (failed != ['Verify published image bytes and asset paths']
            or steps.get('Build and push image') != 'success'
            or steps.get('Verify requested commit remains branch tip') != 'success'):
        raise ValueError('Only a post-publication inspection failure can be rechecked')
    logs = subprocess.check_output(['gh', 'run', 'view', build_id, '--repo', repo,
                                    '--log', '--job', str(build['id'])], text=True)
    marker = f'pushing manifest for ghcr.io/sergey-olshansky/tutor-learning:{tag}@{digest} '
    if not any(line.startswith('build\tBuild and push image\t') and marker in line and line.endswith(' done')
               for line in logs.splitlines()):
        raise ValueError('Build log does not confirm the exact published tag and digest')
    inspection = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/actions/runs/{inspection_id}']))
    if not (inspection['conclusion'] == 'success' and inspection['event'] == 'workflow_dispatch'
            and inspection['head_branch'] == 'main' and inspection['path'].split('@')[0] == '.github/workflows/build.yml'
            and inspection['display_title'].endswith('-' + sha)
            and inspection['created_at'] > build['completed_at']):
        raise ValueError('Expected a later successful inspection on main for this SHA')
    jobs = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/actions/runs/{inspection_id}/jobs']))['jobs']
    if not any(job['name'] == 'inspect' and job['conclusion'] == 'success' for job in jobs):
        raise ValueError('Missing successful inspect job')
    print(f'Published by build {build_id}, verified by inspection {inspection_id}')
    return inspection_id


def main():
    tag, sha, digest = (os.environ[k] for k in ('SOURCE_TAG', 'SOURCE_SHA', 'SOURCE_DIGEST'))
    m = re.fullmatch(r'task-([1-9][0-9]*)-lms-([a-f0-9]{12})-infra-([a-f0-9]{12})-run-([1-9][0-9]*)-([1-9][0-9]*)', tag)
    if not m or not re.fullmatch(r'[a-f0-9]{40}', sha) or sha[:12] != m[2] or not re.fullmatch(r'sha256:[a-f0-9]{64}', digest):
        raise ValueError('Invalid accepted candidate identity')
    repo = 'sergey-olshansky/tutor-infra'
    run = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/actions/runs/{m[4]}']))
    if not (run['run_attempt'] == int(m[5]) and run['head_sha'].startswith(m[3])
            and run['head_branch'] == 'main' and run['event'] == 'workflow_dispatch'
            and run['path'].split('@')[0] == '.github/workflows/build.yml' and run['display_title'].endswith('-' + sha)):
        raise ValueError('Candidate build provenance is not a successful pinned build')
    evidence_run = m[4]
    if run['conclusion'] == 'failure':
        evidence_run = verified_inspection(repo, m[4], os.environ.get('INSPECTION_RUN', ''), sha, tag, digest)
    elif run['conclusion'] != 'success':
        raise ValueError('Build did not complete successfully')
    directory = Path('accepted-verification')
    subprocess.run(['gh', 'run', 'download', evidence_run, '--repo', repo, '--name', 'image-verification-' + sha, '--dir', str(directory)], check=True)
    report = json.loads((directory / 'report.json').read_text())
    if not (report.get('status') == 'VERIFIED' and report.get('revision') == sha
            and report.get('image') == 'ghcr.io/sergey-olshansky/tutor-learning@' + digest):
        raise ValueError('Accepted image verification does not match source SHA/digest')
    subprocess.run(['python3', 'scripts/registry-image.py', 'resolve', '--source', tag, '--output', 'accepted-image.json'], check=True)
    if json.loads(Path('accepted-image.json').read_text()).get('digest') != digest:
        raise ValueError('Accepted task tag no longer resolves to its verified digest')
    print('Accepted candidate provenance verified; promotion must preserve this digest')


if __name__ == '__main__':
    main()
