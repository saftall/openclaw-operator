#!/bin/bash
# Real OLM on kind: install the prepared bundle with operator-sdk, then run the same checks.
set -euo pipefail
REG=kind-registry:5000
sudo sh -c '[ -s /etc/docker/daemon.json ] || echo "{}" > /etc/docker/daemon.json'
sudo jq --arg r "$REG" '."insecure-registries" += [$r]' /etc/docker/daemon.json > /tmp/daemon.json
sudo cp /tmp/daemon.json /etc/docker/daemon.json; sudo systemctl restart docker
cat > /tmp/kind.yaml <<'K'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
K
kind create cluster --name olm --config /tmp/kind.yaml
docker run -d -p 5000:5000 --network kind --name kind-registry registry:2 >/dev/null
echo "127.0.0.1 kind-registry" | sudo tee -a /etc/hosts >/dev/null
docker exec olm-control-plane sh -c "mkdir -p /etc/containerd/certs.d/$REG && echo '[host.\"http://$REG\"]' > /etc/containerd/certs.d/$REG/hosts.toml"
docker tag operator:zz $REG/openclaw-operator:zz; docker push -q $REG/openclaw-operator:zz
VERSION="$(jq -er '."."' .release-please-manifest.json)"
bash hack/prepare-release-bundle.sh "$VERSION" "$REG/openclaw-operator:zz" release-bundle
python3 - <<'P' > release-bundle/Dockerfile
import yaml
a = yaml.safe_load(open("release-bundle/metadata/annotations.yaml"))["annotations"]
print("FROM scratch"); [print(f'LABEL {k}="{v}"') for k, v in a.items()]
print("COPY manifests /manifests/\nCOPY metadata /metadata/")
P
docker build -q -t $REG/bundle:zz release-bundle; docker push -q $REG/bundle:zz
make operator-sdk >/dev/null
bin/operator-sdk olm install --timeout 5m 2>&1 | tail -4
bin/operator-sdk run bundle $REG/bundle:zz -n operators --use-http --timeout 6m 2>&1 | tail -12 || true
echo "--- what OLM created"
kubectl get csv,operatorgroup -n operators
kubectl get deployment -n operators -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{" "}{.spec.template.spec.containers[0].env[*].name}{"\n"}{end}'
kubectl get clusterrole,role -A -o name | grep openclaw || true
python3 - <<'P'
import sys; sys.path.insert(0, "hack")
import bundle_smoke_test as b
b.run("openclaw-operator-controller-manager")
P
