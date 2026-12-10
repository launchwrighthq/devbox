# The Claude Code CLI, an npm package, so this fragment REQUIRES the node feature
# earlier in DEVBOX_FEATURES. Nothing in a config file can see that dependency,
# and the order of that list is the only thing that decides it, so the guard
# turns a bare `npm: not found` from the layer below into the one sentence that
# names the fix.
RUN command -v npm >/dev/null || { echo "the claude-code feature needs the node feature before it in DEVBOX_FEATURES" >&2; exit 1; } \
    && npm install -g @anthropic-ai/claude-code
