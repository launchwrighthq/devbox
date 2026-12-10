# devbox deployment

This directory deploys devbox hosts. It holds one operator's state: the targets, the secrets
file and the CI workflow. devbox itself is code only. `DEVBOX_VERSION` names the devbox tag and
sha every command runs, as one line `<tag> <40-hex sha>`. `./deploy` fetches that tag into
`.devbox/`, and refuses with exit 2 a checkout at any other sha.

`infra/README.md` in devbox is the full operator guide.

## Fill it in

1. Fill the empty keys of `.env.production`. `.env.example` names each key and the command that
   needs it. `infra/deploy init` wrote a new gate password.
2. Copy `targets/example.env.example` to `targets/<name>.env` for each host, and set at least
   `DEVBOX_DEPLOY_HOST`. The example file explains every key.
3. Put the operator's root ssh key on each host.

## The commands

Run each one in this directory.

| Command | What it does |
|---|---|
| `./deploy <target> --dry-run`, `./deploy --all --yes` | deploy one target, several or every `targets/*.env` |
| `./deploy secrets` | push every key of `.env.production` that has a value to the `production` environment secrets of this directory's GitHub repository |
| `./deploy client-env <consumer checkout>` | write a developer's `.devbox.env` from the targets and the gate password |
| `./deploy hetzner-snapshot` | build the snapshot rented Hetzner servers start from, with `hetzner/snapshot.env` |
| `./deploy drain <target> [--reason <text>]` | take one host out of service: running gates finish, no new gate starts, and a reboot keeps the drain |
| `./deploy undrain <target>` | put the host back into service |
| `./deploy drain-status <target>` | whether the host is drained, its health line, and the gates that run and wait there |
| `./deploy restart <target> --yes` | drain, wait until no gate runs, reboot, wait for the host, and undrain it |

An upgrade of devbox is a reviewed one-line change of `DEVBOX_VERSION`, tag and sha.

## CI

Push this directory to a private GitHub repository, run `./deploy secrets`, and let the
`production` environment allow only `main`. `.github/workflows/deploy.yml` deploys on a
dispatch, a dry run unless `dry_run` is false, and on a push to `main` that changes
`DEVBOX_VERSION` or `targets/`. Keep the repository private: its run logs print host names,
sizes and pins.

`.env.production` is never committed. `.gitignore` holds it and `.devbox/`.
