#!/bin/sh
# Starts the ClaudeChat bridge, setting up its Python environment on first run.
set -e
cd "$(dirname "$0")"
if [ ! -x .venv/bin/python ]; then
	if command -v uv >/dev/null 2>&1; then
		uv venv .venv
		uv pip install --python .venv/bin/python -r requirements.txt
	else
		python3 -m venv .venv
		.venv/bin/pip install -r requirements.txt
	fi
fi
exec .venv/bin/python bridge.py "$@"
