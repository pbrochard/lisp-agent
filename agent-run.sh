#!/usr/bin/env bash

STATUS_FILE="/agent/data/status"

export PATH="/home/user/.local/bin:$PATH"

# Left in place on exit, and not overwritten here: recall-session-status
# (common.lisp) reads it when run.sh -r resumes the session.
[ -f "$STATUS_FILE" ] || echo "[AI]" > "$STATUS_FILE"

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
