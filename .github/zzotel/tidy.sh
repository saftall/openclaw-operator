# Usage: tidy.sh base|656|657|both
set -euo pipefail
O=go.opentelemetry.io/otel; V=v1.47.0
case "$1" in
  base) exit 0;;
  656) go get $O/sdk@$V;;
  657) go get $O/trace@$V;;
  both) go get $O@$V $O/sdk@$V $O/sdk/metric@$V $O/metric@$V $O/trace@$V $O/exporters/otlp/otlptrace@$V $O/exporters/otlp/otlptrace/otlptracegrpc@$V;;
esac
go mod tidy
