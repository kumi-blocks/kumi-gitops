# This file

Only commands, conventions and traps that the code does not show. What a component does, and why, goes in the README or
in an ADR, never here. A new line here must name something an agent would get wrong without it.

# Commands

- Render the app of apps of an environment: `helm template platform platform -f environments/<env>/platform.yaml`. There is no CI here, so run it for each environment you change.
- Bring an environment up on the current kubeconfig: `bootstrap/up.sh <env>`. Tear it down: `bootstrap/down.sh`.
- Local k3d environment: `KUMI_SOURCES=<dir with the service checkouts and libs> KUMI_TOOLS=<tools checkout> local/up.sh`, then `local/down.sh`. Needs Docker, k3d, kubectl, helm, jq and yq.
- After `local/up.sh`, use `KUBECONFIG=local/.state/kubeconfig`. The script does not touch the default kubeconfig.

# Conventions

- A Kumi chart gets the `global.yaml` of every directory in `environments` (from `platform.yaml`), then the `<app>.yaml` of every directory, in that order. The last file wins. `local` lists `[dev, local]`, so put a local-only difference in `environments/local/` and keep the rest in `dev`.
- A new app is an entry under `apps` in `platform/values.yaml` with a `wave`, a `namespace` and either `path` (a chart in `kumi-helm`) or `chart` (an external chart with a pinned version).
- A service image tag goes in `image.tag` of `environments/dev/<chart>.yaml`. Without it, the chart `appVersion` is used.
- Comments in YAML and scripts are in English. Docs are in Portuguese.

# Gotchas

- Argo CD in dev reads this repository and `kumi-helm` from GitHub at `revision` and `helmRevision` (`develop`). An edit reaches dev only after it merges. `local/up.sh` instead snapshots both working trees into bare mirrors under `local/.state/git`, so rerun it after each edit.
- `bootstrap/down.sh` deletes the namespaces, so the generated Secrets and the database go with them. The next `up.sh` starts with new secrets and an empty database. Nothing loads demo data.
- Without the dev license in `environments/dev/kumi-secrets.yaml` (`static.kumi-license`), Kura, Mamori and Nagare wait for the Secret `kumi-license`. The local environment issues its own throwaway license.

# Boundaries

- This repository is public. Never commit a secret, a password or a private key. Secrets are generated in the cluster by `kumi-secrets` (ADR 35).
- Charts belong in `kumi-helm`. Here go only values and the app of apps in `platform/`.
- Keep `bootstrap/up.sh` the only manual step after the cluster and its kubeconfig exist.
