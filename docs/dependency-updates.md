# Dependency updates

[Renovate](https://docs.renovatebot.com/) opens draft pull requests for new versions of the pinned dependencies. The workflow [renovate.yml](../.github/workflows/renovate.yml) runs it daily and by hand, and [renovate.json](../renovate.json) configures it. The operator reviews and merges each pull request.

## What to expect

- Normal updates come on Monday (UTC), when the release is at least 7 days old. At most 3 of these pull requests are open at the same time.
- Security updates come with the next daily run.
- The issue "Dependency Dashboard" lists all updates. Tick an update there to get its pull request with the next run. Two groups wait there for the tick:
  - Updates that need an approval: a new minor or major version of Stalwart and of the image `redis`, and a new major version of the image `postgres` and of the charts for monitoring and Redis. A new patch of the image `redis` gets no pull request, because `IMAGE_REDIS` names only the minor version. [A restart of the pod](../scripts/recipes/llm-proxy/README.md#restart-for-a-patch) loads it. The same applies to a new minor release of `postgres`, because `IMAGE_POSTGRES` names only the major version: [load a new minor release](../scripts/recipes/postgres/README.md#load-a-new-minor-release).
  - Updates without a release date. The registry `ghcr.io`, which holds the Trivy image, gives no dates. Single versions on `docker.io` can also have no date.
- A run by hand ignores the Monday schedule: `gh workflow run renovate.yml`. The other rules still apply.

## Review a pull request

[renovate.json](../renovate.json) writes the objective, the acceptance criteria and the definition of done into the text of each pull request. The gates of dev-loops read them there.

- Check each criterion, and put the results into one comment on the pull request. If a criterion is for another kind of update, it does not apply, and the comment says so.
- Do not tick the checkboxes. The gates do not need the ticks. As long as only Renovate has pushed to the branch, it builds the text again on each run and [replaces a text that differs](https://github.com/renovatebot/renovate/blob/45.60.2/lib/workers/repository/update/pr/index.ts), so ticks and other edits are lost. After a commit by someone else, Renovate [leaves the text and the branch alone](https://github.com/renovatebot/renovate/blob/45.60.2/lib/workers/repository/update/branch/index.ts).
- A merge does not change a cluster. For the live update, see "How an update reaches the cluster" in the [README](../README.md).

## Add a version to recipes.conf

Put one of these comments directly above the entry. The test `tests/integration/dependency-pins.sh` fails without it.

```bash
# renovate: datasource=docker depName=docker.io/rclone/rclone
# not covered: <reason>
```

After `depName`, `registryUrl=<url>` names a Helm repository, and `extractVersion=<regex>` cuts the version out of a release tag, in this order. Prefer a source with release dates. The Bitnami charts use `docker.io/bitnamicharts`, because the Helm index of Bitnami doubles the memory that Renovate needs.

## Set up the GitHub app

1. Open **Settings > Developer settings > GitHub Apps > New GitHub App** of the account that owns the repository. Turn the webhook off, and allow the installation only on this account.
2. Give the app these repository permissions:

   | Permission | Access |
   |---|---|
   | Contents, Pull requests, Issues, Workflows, Commit statuses | Read and write |
   | Checks, Dependabot alerts | Read |

3. Install the app with **Only select repositories**, and select only this repository.
4. In the repository, open **Settings > Environments** and create the environment `renovate`. Under **Deployment branches and tags**, allow only the branch `main`.
5. Add the App ID to this environment as the variable `RENOVATE_APP_ID`.
6. Generate a private key on the page of the app. Store the content of the file as the secret `RENOVATE_APP_PRIVATE_KEY` of this environment:

   ```bash
   gh secret set RENOVATE_APP_PRIVATE_KEY --env renovate < <key file>.pem
   ```

7. Delete the file. The key does not expire, and it can create a token with all rights of the app.
8. Under **Settings > Advanced Security**, turn on the Dependabot alerts. Leave the Dependabot security updates and version updates off, because Renovate opens the pull requests.
9. Start the workflow by hand, and check that the issue "Dependency Dashboard" appears.

## Renew the key

Renew the key when someone else could have read it, or when the workflow fails while it creates the token.

1. Generate a second private key on the page of the app.
2. Store it as in step 6 above, and delete the file.
3. Start the workflow by hand, and check that it passes.
4. Delete the old key on the page of the app.

## Limits of the security updates

- Renovate reads the vulnerabilities from the Dependabot alerts of the repository. An alert without a fixed version gives no pull request.
- Charts and container images get no alerts. Read their release notes, and use the normal updates.
- GitHub creates alerts for GitHub Actions [only when a workflow names a version](https://docs.github.com/en/code-security/reference/supply-chain-security/dependency-graph-supported-package-ecosystems). The workflows here name a commit, so a fix for an action arrives as a normal update.
- `govulncheck` in CI covers the Go modules and the Go standard library. It runs for each pull request and on Monday, and it fails only for a vulnerability in a function that the code calls.
- GitHub turns off the daily schedule after 60 days without activity in the repository. `gh workflow enable renovate.yml` turns it on again.
