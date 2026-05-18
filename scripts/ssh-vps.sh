#!/usr/bin/env bash
# Thin SSH wrapper. Centralizes connection options so the operator agent
# doesn't have to remember them.
set -euo pipefail

ssh \
  -o ConnectTimeout=10 \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o StrictHostKeyChecking=accept-new \
  claude-vps "$@"
