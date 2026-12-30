#!/bin/sh
# 从同版本完整发布包构建镜像。先运行 build-release.sh，确保包里包含本次面板/服务端修改。
# EXPECTED_COMMIT=<构建提交> sh scripts/build-docker.sh <x64|arm64> <release-dir> [image-tag]
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
ARCH=${1:?Expected x64 or arm64}
DIR=$(CDPATH= cd -- "${2:?Expected release directory}" && pwd)
case "$ARCH" in x64) PLATFORM=linux/amd64;; arm64) PLATFORM=linux/arm64;; *) echo 'Expected x64 or arm64' >&2; exit 1;; esac
ASSET=open-box-linux-$ARCH.tar.gz
if command -v sha256sum >/dev/null 2>&1; then
 SUM_TOOL="sha256sum"
else
 SUM_TOOL="shasum -a 256"
fi
# sha256sum -c 只校验清单里列出的条目:若 .sha256 里列的是别的文件(或条目缺失/重复),
# 它照样返回 0,而这里真正解包构建的是 $ASSET。必须核对 $ASSET 自身那一行的摘要。
expected=$(LC_ALL=C awk -v f="$ASSET" '
 NF == 0 { next }
 {
  if (NF != 2) next
  n = $2; sub(/^\*/, "", n)
  if (n != f || length($1) != 64 || $1 ~ /[^0-9a-fA-F]/) next
  if (++found > 1) exit 1
  print tolower($1)
 }
 END { if (found != 1) exit 1 }
' "$DIR/$ASSET.sha256") || { echo "Missing, duplicate or invalid SHA256 entry for $ASSET" >&2; exit 1; }
actual=$( (cd "$DIR" && $SUM_TOOL "$ASSET") | awk '{print tolower($1)}') || { echo "Cannot hash $ASSET" >&2; exit 1; }
[ -n "$actual" ] && [ "$actual" = "$expected" ] || { echo "SHA256 mismatch for $ASSET" >&2; exit 1; }
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT HUP INT TERM
mkdir "$STAGE/root"
tar -xzf "$DIR/$ASSET" -C "$STAGE/root"
# Reject a wrong-architecture or damaged Go panel / kernel binary before building the image.
TAG=$(python3 - "$STAGE/root" "$ARCH" "${3:-}" "${EXPECTED_COMMIT:-}" <<'PYGO'
import json, re, sys
from pathlib import Path
root = Path(sys.argv[1])
arch = sys.argv[2]
meta = json.loads((root / 'meta.json').read_text())
version = meta.get('version', '')
if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', version):
    raise SystemExit('Invalid Docker package release version')
commit = meta.get('sourceCommit', '')
if not re.fullmatch(r'[0-9a-f]{40}', commit) or (sys.argv[4] and commit != sys.argv[4]):
    raise SystemExit('Docker package sourceCommit missing or mismatched')
tag = sys.argv[3] or f'open-box:{version[1:]}'
repository, _, suffix = tag.rpartition(':')
if not repository or suffix not in (version[1:], version):
    raise SystemExit(f'Docker image tag {tag} does not match package {version}')
if meta.get('arch') != arch or meta.get('panelRuntime') != 'go-static':
    raise SystemExit('Docker package architecture or panelRuntime mismatch')
if (root / 'node').exists():
    raise SystemExit('Unexpected node runtime directory inside pure-Go package')
machine = 62 if arch == 'x64' else 183
for rel in ('bin/openbox-panel', 'bin/sing-box'):
    binary = root / rel
    if not binary.is_file() or not (binary.stat().st_mode & 0o111):
        raise SystemExit(f'Missing or non-executable binary: {rel}')
    with binary.open('rb') as f:
        head = f.read(20)
    if len(head) < 20 or head[:6] != bytes.fromhex('7f454c460201') or int.from_bytes(head[18:20], 'little') != machine:
        raise SystemExit(f'ELF architecture mismatch: {rel}')
print('Docker package verified:', version, arch, commit, 'go-static panel', meta.get('panelBuildId', ''), file=sys.stderr)
print(tag)
PYGO
)
cp -R "$ROOT/docker" "$STAGE/docker"
cp "$ROOT/docker/Dockerfile" "$STAGE/Dockerfile"
if docker buildx version >/dev/null 2>&1; then
 docker buildx build --load --platform "$PLATFORM" -t "$TAG" "$STAGE"
else
 docker build --platform "$PLATFORM" -t "$TAG" "$STAGE"
fi
if [ "${OPENBOX_KEEP_BUILD_CACHE:-0}" != "1" ]; then
 if docker buildx version >/dev/null 2>&1; then
  docker buildx prune -f >/dev/null 2>&1 || true
 else
  docker builder prune -f >/dev/null 2>&1 || true
 fi
fi
