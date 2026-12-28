"""Exercise the Apple model on fictional evidence, without registering a runtime."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace

from jsonschema import Draft202012Validator
from host.personalization.generation_pipeline import build_request, parse_output
from host.personalization.generation_runtime import native_command, program_digest
from personalization import feed_recipe, ideas_recipe


def run(path, surface):
    program_digest(path)
    record = dict(record_id='garden', revision='r1', category='project',
                  source_time='2026-04-04T10:00:00.000Z',
                  text='The school garden workday moved from Saturday to Sunday at noon. '
                       'The organizers need a short notice for volunteers. Bring gloves and a watering can.')
    request = build_request(SimpleNamespace(surface=surface, evidence=[record]), max_items=1)
    with tempfile.TemporaryDirectory() as work:
        result = subprocess.run(native_command(path), input=request,
                                cwd=work, env={'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'},
                                close_fds=True, timeout=30, capture_output=True)
    if result.returncode:
        raise SystemExit(f'{surface}: sandboxed model exit {result.returncode}')
    output = parse_output(result.stdout)
    recipe, key = (feed_recipe, 'items') if surface == 'feed' else (ideas_recipe, 'proposals')
    Draft202012Validator(recipe.output_schema(1)).validate(output)
    if len(output[key]) != 1 or output[key][0]['sources'] != [{'id': 'garden', 'revision': 'r1'}]:
        raise SystemExit(f'{surface}: missing item or wrong citation')
    if surface == 'feed':
        policy = {('garden', 'r1'): feed_recipe.EvidencePolicy()}
        if not feed_recipe.validate_items(output, evidence=policy, max_items=1).items:
            raise SystemExit('Rejected feed item')
    print(surface, 'validated and cited:', json.dumps(output[key][0]['title']))


if __name__ == '__main__':
    for name in ('feed', 'ideas'):
        run(str(Path(sys.argv[1]).resolve()), name)
