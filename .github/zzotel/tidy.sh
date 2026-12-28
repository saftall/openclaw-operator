# Usage: tidy.sh base|fixed. "base" only makes the test's modules direct ones.
set -euo pipefail
if [ "$1" = fixed ]; then go get go.opentelemetry.io/otel/sdk@v1.47.0; fi
go mod tidy
