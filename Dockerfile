# Lisp agent in a box.
#
# Build:
#   docker build -t lisp-agent .
#
# Run (interactive REPL, memory persisted to host):
#   docker run -it --rm \
#     -e OPENROUTER_API_KEY=sk-or-... \
#     -v "$(pwd)/data:/agent/data" \
#     lisp-agent
#
# Then at the REPL:
#   (agent:run "What is the 30th Fibonacci number? Compute it, don't recall it.")
#   (agent:run "My name is Jamie.")
#   (agent:forget)

FROM debian:trixie-slim

RUN apt-get update \
	&& apt-get install -y --no-install-recommends sbcl ca-certificates curl build-essential git jq vim \
	lynx nodejs node-corepack node-gyp poppler-utils faketime openjdk-21-jdk-headless \
	fd-find fzf wget shellcheck tmux \
	&& rm -rf /var/lib/apt/lists/*

RUN corepack enable

# Claude Code CLI, for agent-claudecode.lisp (subscription auth, no API key).
RUN corepack npm install -g @anthropic-ai/claude-code

COPY debs/* /debs/
RUN dpkg -i /debs/*.deb

# Go toolchain: always the latest stable release listed by go.dev, checked
# against its published SHA-256. build.sh passes that version as GO_LATEST,
# so this layer is rebuilt (instead of kept from the cache) only when a new
# Go is out. go and gofmt are linked into /usr/local/bin, already in PATH
# for login and non-login shells alike.
ARG GO_LATEST=
RUN set -eu; \
	arch="$(dpkg --print-architecture)"; \
	release="$(curl -fsSL 'https://go.dev/dl/?mode=json' | jq -r --arg arch "$arch" \
		'first(.[0].files[] | select(.os == "linux" and .arch == $arch and .kind == "archive")) | "\(.sha256)  \(.filename)"')"; \
	[ -n "$release" ]; \
	file="${release##* }"; \
	curl -fsSLo "/tmp/$file" "https://dl.google.com/go/$file"; \
	(cd /tmp && echo "$release" | sha256sum -c -); \
	tar -C /usr/local -xzf "/tmp/$file"; \
	rm "/tmp/$file"; \
	ln -s /usr/local/go/bin/go /usr/local/go/bin/gofmt /usr/local/bin/; \
	go version

# Accept build arguments
ARG UID=1000
ARG GID=1000

# Create group and user
RUN groupadd -g $GID user && \
    useradd -m -u $UID -g $GID user

WORKDIR /
RUN chown -R user:user /home/user

WORKDIR /agent

## Quicklisp, installed non-interactively and wired into the SBCL init file.
COPY prepare-sbcl.sh .

COPY load.lisp utils.lisp openai-utils.lisp http-utils.lisp common.lisp agent.lisp agent-gemini.lisp agent-claude.lisp agent-claudecode.lisp \
	agent-ollama.lisp agent-deepseek.lisp agent-mistral.lisp agent-thaura.lisp agent-chatgpt.lisp .
COPY agent-run.sh ollama-bridge.js .
RUN chmod a+x ./agent-run.sh ./prepare-sbcl.sh

# Relays copies to the host's clipboard through run.sh, see the script.
COPY wl-copy /usr/local/bin/wl-copy
RUN chmod a+x /usr/local/bin/wl-copy

COPY skills/ ./skills/

RUN chown -R user:user /agent

# Switch to non-root user
USER user

# Without a UTF-8 locale vim falls back to latin1 and shows multibyte
# characters (⚙, —, é) as ~Z~Y-style control escapes.
ENV LANG=C.UTF-8

# Keep memory.json inside a mountable directory so it survives the container.
ENV AGENT_MEMORY=/agent/data/memory.json
RUN mkdir -p /agent/data

# Install fd link
RUN mkdir -p ~/.local/bin/; ln -s $(which fdfind) ~/.local/bin/fd

# Load the agent and drop you at a live REPL. This is the "login".
#ENTRYPOINT ["sbcl", "--load", "agent.lisp"]
ENTRYPOINT ["/agent/agent-run.sh"]
