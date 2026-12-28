set -euo pipefail
go mod edit -go=1.26.0
go get golang.org/x/net@v0.65.0
go mod tidy
