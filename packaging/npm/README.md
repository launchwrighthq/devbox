# packaging/npm

There is no `package.json` here. It is at the repository root, as
`/package.json`.

npm resolves `bin` and `files` from the package root. A manifest in this
directory would need a build step that copies `client/`, `server/` and `lib/`
beside it. That produces a second copy of the shared library, which can drift
from the first. That drift is the failure the whole project exists to stop
repeating, so the manifest moved to the payload instead of the payload moving to
the manifest.

What the root manifest declares:

- name `@launchwrighthq/devbox-client`, because `devbox` on npm is Jetify's Nix tool.
  The installed command is still `devbox`.
- `bin` maps `devbox` to `client/bin/devbox`, so npm links
  `node_modules/.bin/devbox`.
- `files` ships `client/`, `server/`, `lib/`, `VERSION` and `README.md`. Tests,
  specs and editor state stay out of the package.
