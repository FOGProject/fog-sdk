#!/usr/bin/env bash
# MIT License
# Copyright (c) 2026 FOG Project
#
# Installs each Python and npm file of dist/ into an empty environment outside
# the checkout, and imports it. The modules have ci/install-modules.ps1.
set -euo pipefail

dist="$(cd "${1:-$(dirname "$0")/../dist}" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

# $1 the file, $2 a name for its environment, then the modules to import.
python_file() {
	local file="$1" env="$work/$2"
	shift 2
	python3 -m venv "$env"
	"$env/bin/pip" install --quiet --disable-pip-version-check "$file"
	FOG_SDK_SILENCE_PREVIEW=1 "$env/bin/python" -I - "$file" "$env" "$@" <<'EOF'
import importlib, pkgutil, re, sys
from importlib.metadata import version
file, env, *names = sys.argv[1:]
dist = 'fogsdk-v2' if 'fogsdk_v2' in file else 'fogsdk'
assert f'-{version(dist)}' in file, (version(dist), file)
for name in names:
    module = importlib.import_module(name)
    assert module.__file__.startswith(env), module.__file__
    declared = getattr(module, '__version__', None)
    assert declared in (None, version(dist)), (name, declared, version(dist))
    for part in pkgutil.walk_packages(module.__path__, name + '.'):
        importlib.import_module(part.name)
print(f'installed and imported {dist} {version(dist)} from {env}')
EOF
}

python_file "$(echo "$dist"/fogsdk-*.whl)" v1-wheel fogsdk fogsdk_auth
python_file "$(echo "$dist"/fogsdk-*.tar.gz)" v1-sdist fogsdk fogsdk_auth
python_file "$(echo "$dist"/fogsdk_v2-*.whl)" v2-wheel fogsdk_v2
python_file "$(echo "$dist"/fogsdk_v2-*.tar.gz)" v2-sdist fogsdk_v2

mkdir npm && cd npm
echo '{"name":"consumer","private":true,"type":"module"}' > package.json
tgz="$(echo "$dist"/fogproject-sdk-*.tgz)"
npm install --silent --no-audit --no-fund "$tgz"
FOG_SDK_SILENCE_PREVIEW=1 node --input-type=module - "$tgz" "$work/npm" <<'EOF'
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
const [file, folder] = process.argv.slice(2);
const sdk = await import('@fogproject/sdk');
assert.ok(file.endsWith(`-${sdk.VERSION}.tgz`), `${sdk.VERSION} ${file}`);
assert.ok(fileURLToPath(import.meta.resolve('@fogproject/sdk')).startsWith(folder));
new sdk.FogClient({ baseUrl: 'https://fog.example.com/fog', credential: new sdk.StaticToken('t') });
console.log(`installed and imported @fogproject/sdk ${sdk.VERSION} from ${folder}`);
EOF
