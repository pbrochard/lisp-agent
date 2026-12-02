#!/usr/bin/env bash

STATUS_FILE="/agent/data/status"

export PATH="/home/user/.local/bin:$PATH"

function finish {
    rm -f $STATUS_FILE
    exit $1
}
trap 'finish $?' EXIT


echo "[AI]" > $STATUS_FILE

run_sbcl () {
    /agent/prepare-sbcl.sh

    # Bridge 127.0.0.1:27017 -> host mongo and 127.0.0.1:11434 -> host ollama;
    # lisp-agent's own network has no direct route to either (see run.sh).
    node /agent/skills/mongo/scripts/mongo-bridge.js >> /agent/data/mongo-bridge.log 2>&1 &
    node /agent/ollama-bridge.js >> /agent/data/ollama-bridge.log 2>&1 &

    sbcl --load load.lisp --eval '(in-package :common)'
}

if [ -n "$ENTRYPOINT" ]; then
    $ENTRYPOINT
else
    run_sbcl
fi
