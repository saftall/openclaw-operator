#!/usr/bin/env bash
# Fork-only evidence helper for stubbi/openclaw-operator#666, not part of any
# PR. Runs the rendered init-pip-plugin-runtime-deps script with docker, the
# way the pod runs it (UID 1000, read-only root filesystem, no capabilities,
# HOME=/data, data volume at /data, writable /tmp), twice on the same volume,
# for several images, and across a Python version change.
# It also times main's init-pip script against the branch script inside the
# container (date +%s%N around sh -c), to show what the pip check costs.
# Usage: docker_probe.sh <branch StatefulSet JSON> <main StatefulSet JSON> <out dir>
set -uo pipefail
sts_json=$1
old_json=$2
out=$3
mkdir -p "$out"
extract() { # json container-name
  python3 -c '
import json, sys
sts = json.load(open(sys.argv[1]))
for c in sts["spec"]["template"]["spec"]["initContainers"]:
    if c["name"] == sys.argv[2]:
        print(c["command"][2])
' "$1" "$2"
}
script=$(extract "$sts_json" init-pip-plugin-runtime-deps)
old_pip_script=$(extract "$old_json" init-pip)
printf '%s\n' "$script" > "$out/script.sh"
printf '%s\n' "$old_pip_script" > "$out/old-init-pip.sh"

new_volume() {
  local v=$1
  docker volume rm -f "$v" >/dev/null 2>&1 || true
  docker volume create "$v" >/dev/null
  docker run --rm -v "$v:/data" docker.io/library/busybox:1.37 chown 1000:1000 /data
}

# shellcheck disable=SC2016
timed='a=$(date +%s%N); sh -c "$1"; rc=$?; b=$(date +%s%N); case "$a$b" in *N*) echo "[in-container time: n/a]";; *) echo "[in-container time: $(( (b - a) / 1000000 )) ms]";; esac; exit $rc'

run_helper() { # image volume label [script]
  local image=$1 vol=$2 label=$3 s=${4:-$script} start end rc
  start=$(date +%s%N)
  docker run --rm --user 1000:1000 --read-only --tmpfs /tmp:rw,mode=1777 --cap-drop ALL \
    --security-opt no-new-privileges -e HOME=/data -v "$vol:/data" --entrypoint sh "$image" -c "$timed" _ "$s" \
    > "$out/$label.log" 2>&1
  rc=$?
  end=$(date +%s%N)
  echo "--- $label: exit $rc, docker run wall time $(( (end - start) / 1000000 )) ms"
  sed 's/^/    /' "$out/$label.log"
}

stale_link() {
  docker run --rm --user 1000:1000 -v "$1:/data" docker.io/library/busybox:1.37 \
    sh -c 'ln -sfn /previous-image/app /data/plugin-runtime-deps/node_modules/openclaw'
}

show_link() {
  docker run --rm --user 1000:1000 -v "$1:/data" docker.io/library/busybox:1.37 \
    sh -c 'echo "    link -> $(readlink /data/plugin-runtime-deps/node_modules/openclaw), owner $(stat -c %u /data/plugin-runtime-deps/node_modules/openclaw)"; ls /data/.local/lib 2>/dev/null | sed "s/^/    user site: /"'
}

facts() {
  docker run --rm --user 1000:1000 -e HOME=/tmp --entrypoint sh "$1" -c '
    echo "    $(python3 --version 2>&1)"
    echo "    pip: $(python3 -m pip --version 2>&1 | tail -1)"
    echo "    ensurepip.version(): $(python3 -c "import ensurepip; print(ensurepip.version())" 2>&1 | tail -1)"
    echo "    importlib.metadata pip: $(python3 -c "from importlib.metadata import version; print(version(\"pip\"))" 2>&1 | tail -1)"
  ' 2>&1
}

images=(
  ghcr.io/openclaw/openclaw:latest
  docker.io/library/python:3.11-slim
  docker.io/library/python:3.12-slim
  docker.io/library/python:3.13-slim
  docker.io/library/busybox:1.37
)
for image in "${images[@]}"; do
  docker pull -q "$image" >/dev/null
  echo "=== $image ($(docker image inspect -f '{{index .RepoDigests 0}}' "$image"))"
  facts "$image"
  vol=probe-$RANDOM
  new_volume "$vol"
  tag=$(echo "$image" | tr '/:' '__')
  run_helper "$image" "$vol" "$tag-1-fresh"
  show_link "$vol"
  stale_link "$vol"
  run_helper "$image" "$vol" "$tag-2-reused-after-stale-link"
  show_link "$vol"
  run_helper "$image" "$vol" "$tag-3-reused"
  echo "  timing, same volume, alternating: main init-pip script vs branch script"
  for n in 1 2 3; do
    run_helper "$image" "$vol" "$tag-t$n-main-init-pip" "$old_pip_script" | grep -E '^---|in-container'
    run_helper "$image" "$vol" "$tag-t$n-branch" | grep -E '^---|in-container'
  done
  docker volume rm -f "$vol" >/dev/null
done

echo "=== Python version change on one volume: 3.12 -> 3.13 -> 3.13"
vol=probe-change
new_volume "$vol"
run_helper docker.io/library/python:3.12-slim "$vol" change-1-py312
run_helper docker.io/library/python:3.13-slim "$vol" change-2-py313
run_helper docker.io/library/python:3.13-slim "$vol" change-3-py313-again
show_link "$vol"

echo "=== Symlink step fails (a file where plugin-runtime-deps should be)"
vol=probe-fail
new_volume "$vol"
docker run --rm --user 1000:1000 -v "$vol:/data" docker.io/library/busybox:1.37 sh -c 'echo x > /data/plugin-runtime-deps'
run_helper ghcr.io/openclaw/openclaw:latest "$vol" fail-openclaw
