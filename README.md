# RocketFlag flag action

A GitHub Action that reads or changes a [RocketFlag](https://rocketflag.app) feature flag from a workflow. Enable a flag after a deploy, ramp a rollout in stages, flip a kill switch when a smoke test fails, gate a step on a flag's state, or keep a cohort list in sync with a file in your repository.

It is a composite action built on bash, curl and jq. There is no Node runtime and nothing to build. It calls the RocketFlag management API (`/api/v1/flags`), so your organisation needs the Teams or Enterprise plan and an API token.

## How it works

Only the inputs you give are sent. The action builds a JSON merge patch from `enabled`, `percentage` and `cohorts`, and leaves everything else about the flag alone.

- **Change mode:** when at least one of `enabled`, `percentage` or `cohorts` is set, the action sends `PATCH /api/v1/flags/<flag>` (with `?env=<env>` when `env` is set).
- **Read mode:** when none of them is set, the action sends `GET /api/v1/flags/<flag>` and exposes the flag's current state. `changed` is always `false` in read mode.

If the API answers with an error, the step fails and the annotation carries the API's own message, for example `::error::Invalid request: ... (https://docs.rocketflag.app/api/management#patch)`.

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `token` | yes | | RocketFlag API token (starts with `rf_`). Pass it from a repository secret. |
| `flag` | yes | | The flag id (not its name). Find it in the console, or with `GET /api/v1/flags?name=`. |
| `env` | no | | Environment name. Required when the project has several environments, and rejected for single-environment projects. |
| `enabled` | no | | `true` or `false`. Unset keeps the current value. |
| `percentage` | no | | Rollout percentage, a whole number from 0 to 100. Unset keeps the current value. |
| `cohorts` | no | | Replaces the cohort list. Newline or comma separated. Unset keeps the current list; an empty string (`cohorts: ''`) clears it. |
| `api-url` | no | `https://api.rocketflag.app` | Base URL of the API. |

## Outputs

| Output | Description |
|---|---|
| `enabled` | `true` or `false`: the flag's state after the action ran. |
| `trafficPercentage` | The flag's rollout percentage (0 to 100) after the action ran. |
| `changed` | `true` when the request changed the flag. `false` when the flag was already in the requested state, or in read mode. |

For a flag in a multi-environment project you must set `env`. Without it the API returns every environment at once, and the action stops with a message that lists them so you can pick one.

## Permissions

The action needs no `GITHUB_TOKEN` permissions. It only talks to the RocketFlag API, using the token you give it. A workflow that uses it can run with `permissions: {}`.

The RocketFlag token decides what the action may do:

- Changing a flag needs a token with write permission.
- Read mode works with a read token.

## Recipes

Every recipe passes a flag id, shown as the placeholder `ABC123def456`, not the flag's name. Find the real id in the RocketFlag console, or look it up by name with `GET /api/v1/flags?name=<name>`.

### Enable a flag after a deploy

```yaml
name: deploy
on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ./scripts/deploy.sh
      - name: Switch the new checkout on
        uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          enabled: "true"
```

### Ramp to 50 percent, then 100 percent, across two jobs

The second job waits for a manual approval through an environment with required reviewers, so a person decides when the wider rollout happens.

```yaml
name: progressive-rollout
on:
  push:
    branches: [main]

jobs:
  canary:
    runs-on: ubuntu-latest
    steps:
      - uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          enabled: "true"
          percentage: "50"

  full:
    needs: canary
    runs-on: ubuntu-latest
    environment: production-full-rollout   # configure required reviewers on this environment
    steps:
      - uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          percentage: "100"
```

### Kill switch when a smoke test fails

`if: failure()` runs the step only when an earlier step in the job failed. Only `enabled` is sent, so the flag's percentage and cohorts are left as they were and you can switch it back on later without re-entering them.

```yaml
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          enabled: "true"

      - name: Smoke test
        run: ./scripts/smoke-test.sh https://example.com

      - name: Kill switch
        if: failure()
        uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          enabled: "false"
```

### Gate a step on a flag's state (read mode)

With no state inputs the action reads the flag and sets outputs. Use them in a later step's `if`.

```yaml
jobs:
  nightly:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Read the flag
        id: flag
        uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_READ_TOKEN }}
          flag: ABC123def456
          env: production

      - name: Reindex
        if: steps.flag.outputs.enabled == 'true'
        run: ./scripts/reindex.sh

      - name: Report the rollout
        run: echo "Rollout is at ${{ steps.flag.outputs.trafficPercentage }} percent"
```

### Sync a cohort list from a file

Keep one cohort per line in `cohorts.txt` (commas work too) and let the repository be the source of truth. The action replaces the flag's cohort list with the file's contents. An empty file clears the list.

```yaml
name: sync-cohorts
on:
  push:
    branches: [main]
    paths: [cohorts.txt]

jobs:
  sync:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Load cohorts.txt
        id: cohorts
        run: |
          delimiter="EOF_$(openssl rand -hex 8)"
          {
            echo "list<<${delimiter}"
            cat cohorts.txt
            echo
            echo "${delimiter}"
          } >> "$GITHUB_OUTPUT"

      - name: Replace the cohort list
        uses: RocketFlag/flag-action@v1
        with:
          token: ${{ secrets.ROCKETFLAG_TOKEN }}
          flag: ABC123def456
          env: production
          cohorts: ${{ steps.cohorts.outputs.list }}
```

## Secret handling

- Store the token as a repository secret (Settings, Secrets and variables, Actions) and pass it as `${{ secrets.ROCKETFLAG_TOKEN }}`. Never write it into a workflow file.
- Use a write token limited to the environment your pipeline touches. A token that can only change `production` cannot change `staging` by mistake, and a leak does less damage. Use a separate read-only token for read mode.
- Rotate the token from the RocketFlag console when someone leaves the team or the token may have been exposed, then update the secret. Revocation can take up to a minute to reach every server.
- The action masks the token in logs with `::add-mask::`, sends it only in the `Authorization` header, and keeps it off the process command line.
- Secrets are not passed to workflows triggered from forks. Jobs that change flags should run on your own branches, not on `pull_request` events from forks.

## Development

```sh
bash test/run.sh
```

The script starts `test/mock_server.py`, a small stand-in for the API that checks the bearer header and the merge-patch body, then runs `scripts/flag.sh` against it. It needs bash, curl, jq and Python 3. The same command runs in `.github/workflows/test.yml` on every push and pull request.

## More

- [Management API reference](https://docs.rocketflag.app/api/management/)
- [RocketFlag](https://rocketflag.app)

Released under the MIT licence.
