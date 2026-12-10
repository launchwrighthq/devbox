# packaging/python

There is no `pyproject.toml` here. It is at the repository root, as
`/pyproject.toml`, for the same reason `package.json` is: a build backend maps
paths from the project root, and a manifest in this directory would need a step
that copies the payload beside it. Two copies of the shared library can drift,
and that drift is the failure this project exists to stop repeating.

`devbox_client/` is the only python code in the repository. It is the console
script that `pip` and `uv` can install, and all it does is `exec` the bash CLI
that the wheel carries at `devbox_client/client/bin/devbox`. Read its docstring
before changing it: a copy of the bash script into `.venv/bin` looks simpler and
breaks the library resolution.

The distribution is `devbox-client`, and the command it installs is `devbox`.
