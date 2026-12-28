# Runs the operator image on kind with OTLP export and records what a collector gets.
set -euo pipefail
docker build -q -t op:test .
kind load docker-image op:test --name otel
kubectl create ns obs
kubectl apply -n obs -f - <<'Y'
apiVersion: v1
kind: ConfigMap
metadata: {name: collector}
data:
  config.yaml: |
    receivers: {otlp: {protocols: {grpc: {endpoint: "0.0.0.0:4317"}}}}
    exporters: {debug: {verbosity: detailed}}
    service: {pipelines: {metrics: {receivers: [otlp], exporters: [debug]}}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: collector}
spec:
  selector: {matchLabels: {app: collector}}
  template:
    metadata: {labels: {app: collector}}
    spec:
      containers:
        - name: c
          image: docker.io/otel/opentelemetry-collector:0.120.0
          args: ["--config=/c/config.yaml"]
          volumeMounts: [{name: c, mountPath: /c}]
      volumes: [{name: c, configMap: {name: collector}}]
---
apiVersion: v1
kind: Service
metadata: {name: collector}
spec: {selector: {app: collector}, ports: [{port: 4317}]}
Y
kubectl -n obs rollout status deploy/collector --timeout=180s
helm install op charts/openclaw-operator -n op-system --create-namespace --set image.repository=op --set image.tag=test --set image.pullPolicy=Never \
  --set otlp.enabled=true --set otlp.endpoint=collector.obs.svc:4317 --wait --timeout 3m
kubectl create ns t; kubectl -n t apply -f test/conformance/testdata/minimal.yaml
sleep 70
log() { kubectl -n obs logs deploy/collector --tail=-1; }
log > /tmp/run.log
echo "exports while running: $(grep -c 'ResourceMetrics #' /tmp/run.log)"
pod=$(kubectl -n op-system get pod -l app.kubernetes.io/name=openclaw-operator -o name | head -1)
kubectl -n op-system logs -f "$pod" > /tmp/op.log & 
before=$(grep -c 'ResourceMetrics #' /tmp/run.log)
kubectl -n op-system scale deploy --all --replicas=0; kubectl -n op-system wait --for=delete "$pod" --timeout=60s || true
sleep 3; log > /tmp/all.log
grep -iE 'otlp|error' /tmp/op.log | head -20 || true
echo "exports in total: $(grep -c 'ResourceMetrics #' /tmp/all.log)"
grep -E 'telemetry.sdk.version|service.name|service.version' /tmp/all.log | sort | uniq -c
mkdir -p out
awk '/-> Name:/{n=$3} /-> DataType:/{print n, $3}' /tmp/all.log | sort -u > out/metrics-$1.txt
awk '/-> Name: controller_runtime_reconcile_total/{p=1} p&&/Value:/{print; p=0}' /tmp/all.log | tail -2
wc -l out/metrics-$1.txt
