#! /bin/sh

# The latest Go version only keys the cache of the Dockerfile's Go layer:
# a new release rebuilds it, otherwise it is reused.
GO_LATEST=$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -n 1)

docker build --build-arg UID=$(id -u) --build-arg GID=$(id -g) --build-arg GO_LATEST="$GO_LATEST" -t lisp-agent:latest .
docker build -t keyproxy:latest ./keyproxy
