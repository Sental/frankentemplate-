# deploy/: the stack

Everything the stack is made of lives here. The project root holds only what setup generates from it.
For a first run, start with the [main README](../README.md).

## What's in here

| Path | |
| --- | --- |
| `setup` | the one entry point: `deploy/setup dev` and `deploy/setup server` |
| `bin/` | the day-to-day commands; setup links the project root's `bin` here |
| `lib/` | setup's own code, plus the few scripts it runs inside the app image |
| `ci/` | CI's side of a deploy, run by the deploy workflows ([Deploying](#deploying)) |
| `templates/` | compose, Caddy, Varnish and OpenSearch files, rendered with values from `.env` |
| `config/` | files used as they are: PHP, FrankenPHP, MariaDB, OpenSearch and the log tailer |
| `Dockerfile` | the app image, with `dev`, `build` and `prod` targets (see [The app image](#the-app-image)) |
| `.env.example` | every setting, documented; setup creates `.env` from it |
| `hooks/` | project-specific build and release steps ([README](hooks/README.md)) |
| `patches/` | patches setup adds to a new project ([README](patches/README.md)) |
| `secrets/` | encrypted copies of servers' `.env` files ([README](secrets/README.md)) |

## The app image

The Dockerfile installs nothing. It builds on published images from
[`sental90/mageos-frankenphp-docker`](https://github.com/Sental/mageos-frankenphp-docker): `runtime`
(FrankenPHP, the PHP extensions, supervisor, logrotate) and `build` (`runtime` plus git, Node, Composer, and
Xdebug installed but not enabled). It adds only the stack's config, and so an edit to a file in `config/`
rebuilds in seconds.

| Target | Built on | |
| --- | --- | --- |
| `dev` | `<php>-build`, the moving tag | the stack's config, Xdebug loaded (`config/app/xdebug.ini`) and idle, `www-data` as your UID |
| `build` | `<php>-build-<datetime>` | `composer install`, theme builds, `di:compile`, static content deploy |
| `prod` | `<php>-runtime-<datetime>` | the stack's config plus `build`'s output: what servers run |

- **`PHP_VERSION` in `.env` (8.3, 8.4 or 8.5) picks the images.** Switching needs no Dockerfile edit: change
  it, then run `bin/build`.
- **Dev follows the moving tag.** setup and `bin/build` pull the newest image first. Each dev build is
  tagged `<project>-app:dev-<UTC datetime>`, recorded as `DEV_IMAGE_TAG` in `.env`, and the older dev tags
  are removed, except the one just replaced, which stays for a rollback.
- **`build` and `prod` use dated tags, one pair of lines per PHP version** at the top of the Dockerfile.
  Staging and production move to a newer image only when those lines are bumped, and staging builds on it
  before production does.
- **A prod image is built from a project that's been set up in dev,** not from a new one. A build has no
  database, so static content deploy reads the stores and themes from `app/etc/config.php`. Put them there
  once, in dev, and commit the file:

  ```bash
  bin/magento app:config:dump scopes themes i18n
  ```

  `bin/build <tag>` checks for the three sections first, and stops with this command if one is missing;
  without them, static content deploy fails minutes in with "The default website isn't defined".
- **Once `scopes` is dumped, stores are managed in code.** `app:config:import` (which `setup:upgrade` runs)
  makes the database match `config.php`, and deletes any website, store or store view that isn't in it. It
  runs whenever the `scopes` section has changed. So after creating a store in the admin, run the dump
  again and commit it, or the next deploy that changes `scopes` removes the store.

## Staging and production images

A shop made from this template builds its images in GitHub Actions (`.github/workflows/image.yml`) and
keeps its versions current with Renovate (`renovate.json`). The template repository carries both files
only to hand them on: it has no Magento code, so the workflow skips there, and its Renovate keeps the
template's own files current for the next shop. Nothing flows from the template into an existing shop:
each shop's own Renovate keeps that shop current.

| Event | Environment | Publishes |
| --- | --- | --- |
| a push to `staging` | `staging` | `<IMAGE>:<short commit hash>` |
| a release, published | `production` | `<IMAGE>:<release tag>`, built from the release's commit |
| a pull request into `staging` or `main` | none | nothing: it builds and checks |

Each image is the Dockerfile's `prod` target, built on the dated base images `PHP_VERSION` picks. It
carries the shop's own labels (title, source, revision, created, version, and vendor, which is the
repository's owner), and `base.name` names the dated runtime image it was built on.

### Setting up a shop

1. Create the `staging` branch.
2. On Docker Hub, create a private repository for the shop's images (for example `sental90/myshop`) and
   an access token with Read & Write.
3. In the shop's repository, under Settings → Secrets and variables → Actions:

   | Where | Name | |
   | --- | --- | --- |
   | Repository variable | `PHP_VERSION` | required: 8.3, 8.4 or 8.5, the same as `.env` in dev |
   | Repository variable | `THEME_PATHS`, `HOOK_ENV`, `HOOK_GITLINKS` | as in `.env`, when the shop uses them |
   | Repository variable | `LOCALES`, `SCD_JOBS` | optional; default `en_US` and `1` |
   | Repository variable | `MAGENTO_ROOT`, `DEPLOY_DIR` | optional; default `src` and `deploy`. Use `.` and `deploy` when `deploy/` sits inside the Magento repository. |
   | Repository secret | `COMPOSER_AUTH_JSON` | recommended: the contents of an `auth.json` with a GitHub token, plus any private packages' credentials (see below). Repository-level, so pull request builds can use it too; a pull request from a fork gets no secrets. |
   | Environment `staging` | variables `IMAGE` and `DOCKERHUB_USERNAME`, secret `DOCKERHUB_TOKEN` | deployment branches: `staging` only |
   | Environment `production` | the same three | deployment branches and tags: your release tags (for example the tag rule `v*`). A release runs on its tag, not on a branch, so a branch-only rule refuses it. |

   An environment can also override any repository variable.

   **Why the Docker Hub username is a variable:** it's the namespace in the image's name, and GitHub
   drops a job output that contains a secret's value. As a secret, it would stop the image's name
   reaching the deploy.

   **Why a GitHub token, even with no private packages:** many Composer packages are downloaded from
   GitHub. Without a token Composer downloads them anonymously, which GitHub rate-limits, and during an
   incident affecting unauthenticated users a build failed after 30 minutes of timeouts. A fine-grained
   token with read-only access to public repositories is enough; give it an expiry. The secret, and
   `<magento root>/auth.json` for a local `bin/build`, then holds at least:

   ```json
   {"github-oauth": {"github.com": "<token>"}}
   ```

4. Commit `app/etc/config.php` with its scopes, themes and i18n (see [The app image](#the-app-image)). The
   workflow checks for them first, and stops in seconds if one is missing.
5. Install the [Renovate app](https://github.com/apps/renovate) on the shop's repository.

### What Renovate keeps current

In a shop, each update gets a pull request on `main` and one on `staging` (in the template, only `main`
exists). Automerge is off.

- **The dated base images:** one pull request moves the Dockerfile's dated lines to the newest images.
  Each line moves only to a newer datetime of its own PHP version and kind, never to another version.
- **The service images:** the compose templates pin exact versions (`image: caddy:${CADDY_TAG:-2.11.8-alpine}`
  and so on). OpenSearch and Dashboards move together, and so do the four places OpenSearch's version is
  written: compose's build argument and image tag, `config/opensearch/Dockerfile` and `lib/opensearch.sh`.
  `alpine` is pinned in the log tailer and the helper containers.
- **Major versions of MariaDB, OpenSearch, Valkey and RabbitMQ** can need a migration, so they wait for your
  approval on the Dependency Dashboard instead of opening a pull request.
- **The workflow's GitHub Actions.**

### A Magento repository of its own

The workflow expects the Magento code in the same repository. If `src/` is a repository of its own, add an
`actions/checkout` step with `repository: <owner>/<magento repository>`, `path: src` and a token that can
read it, before the steps that use `MAGENTO_ROOT`.

## What setup generates in the project root

All of these are in the root `.gitignore`. Never commit them.

| Path | |
| --- | --- |
| `.env` | every value the stack runs on, including passwords and Magento's crypt key. Mode 0600. |
| `compose.yaml`, plus `compose.dev.yaml` or `compose.server.yaml` | rendered from `templates/`, so don't edit them |
| `.stack/caddy/`, `.stack/varnish/` | the rendered Caddyfile and VCL |
| `.stack/opensearch/` | certificates, the CA's private key (never mounted anywhere), password hashes and the security files |
| `.stack/new-project`, `.stack/install/` | setup's record of a new project or an install that hasn't finished (see [When something fails](#when-something-fails)) |
| `.stack/release/` | servers: `bin/release`'s record of the last release, which `--rollback` reads |
| `<DATA_DIR>/snapshots/` | servers: the database snapshot from the last release that ran `setup:upgrade`. Mode 0700. |
| `bin` | a link to `deploy/bin` |

`bin/render` regenerates the rendered files from `.env` and the templates. `bin/start` runs it for you.

## Names

Every service, container and hostname is `<project>-<service>`, where `<project>` is `PROJECT_NAME` from
`.env`. Commands take the short name: `bin/log mariadb`, `bin/restart app cron`.

| Short name | |
| --- | --- |
| `app` | the FrankenPHP app. On a server, it means the active colour, `app-blue` or `app-green`. |
| `cron`, `consumers` | Magento's cron and queue consumers, in the app image. Cron runs one Supervisor program per `CRON_GROUPS` entry, each every minute or at its own minutes of the hour (`.env.example`). With `CONSUMERS_RUNNER=cron`, cron starts the consumers and `consumers` sits idle. |
| `caddy`, `varnish` | the edge and the full-page cache |
| `mariadb`, `valkey-session`, `valkey-cache`, `rabbitmq`, `opensearch` | the data services |
| `dozzle` | the container logs and the alerts. On a server it has no public route and asks for a login ([Monitoring](#monitoring)). |
| `log-tailer`, `mailpit`, `phpmyadmin`, `opensearch-dashboards` | dev only |

`PROJECT_NAME` is lowercase letters and digits with single hyphens between them, at most 41 characters,
so that the longest name still fits in a hostname. There are no underscores anywhere, because a
hostname can't contain one. OpenSearch's TLS rejects a server name with an underscore, which fails every
connection.

## setup

`deploy/setup dev` sets up a dev machine, and `deploy/setup server --env staging|production` sets up a
server. `--help` on either lists every option. setup is safe to run again: every step checks before it
acts, and `.env` values are filled in but never overwritten, except the ones you pass.

On a dev machine, what setup does depends on what it finds:

| It finds | It does |
| --- | --- |
| no Magento in `MAGENTO_ROOT` (default `src/`) | creates a Mage-OS project ready for worker mode, then runs the installer |
| a project and an empty database | runs the installer |
| `--import FILE --from-env-php FILE` | loads the dump, keeping the store's crypt key and the other fixed values from its `env.php` |
| an installed store (`CRYPT_KEY` and `INSTALL_DATE` in `.env`) | starts it |

## Commands

| Command | |
| --- | --- |
| `bin/start [service…]` | render, start (or recreate, so `.env` changes apply), then reload Caddy |
| `bin/stop [-v]`, `bin/stop <service…>` | with no service: stop and remove the containers, and `-v` also deletes the volumes, after you type the project name. With services: stop just those and keep their containers; `bin/start <service>` starts them again. |
| `bin/restart [service…]` | restart in place, keeping the container's config. In worker mode, PHP changes need `bin/restart app`. |
| `bin/status` | containers, state and health |
| `bin/log [service…]` | follow logs (default: the app). `TAIL=n` sets how many earlier lines to show first. |
| `bin/render` | regenerate the rendered files from `.env` and the templates |
| `bin/magento …` | bin/magento as www-data. It warns before changes that won't survive a restart. |
| `bin/composer …`, `bin/npm …` | dev only. `bin/npm` runs in the first `THEME_PATHS` entry, or in `NPM_DIR`. |
| `bin/n98 …` | n98-magerun2 |
| `bin/bash`, `bin/root` | a shell in the app container as www-data, or as root. Run PHP from `bin/bash`. |
| `bin/peek [--tail n] [--grep re] [--ls] path` | read a file inside the app container |
| `bin/mysql`, `bin/mysqldump` | the MariaDB client and dump tool, as the Magento user |
| `bin/cache-flush` | flush Magento's caches and ban everything in Varnish |
| `bin/caddy-reload` | make the running Caddy re-read the rendered Caddyfile, without dropping connections |
| `bin/deploy` | dev: setup:upgrade, di:compile, theme builds, static content for `LOCALES`, cache flush, PHP restart |
| `bin/release <image>`, `bin/release --rollback` | servers: put an image live, or the one from before the last release back ([Releases](#releases)) |
| `bin/phpunit …` | PHPUnit, from `dev/tests/unit` |
| `bin/consumers list\|status\|restart` | which consumers exist and which `MAGENTO_CONSUMERS` runs; the running ones; a restart of the container that runs them |
| `bin/dozzle-alerts` | servers: seed Dozzle with the template's alert rules, once, the step setup runs ([Monitoring](#monitoring)) |
| `bin/dozzle-user <name>` | servers: add a login to Dozzle, with a password you type ([Monitoring](#monitoring)) |
| `bin/xdebug on [mode]\|off\|status` | dev: Xdebug, triggered per request |
| `bin/varnish on\|off\|status` | dev: send the store through Varnish, or straight to the app |
| `bin/watch on\|off\|status` | dev: restart the workers whenever code changes |
| `bin/trust` | WSL: Windows hosts entries and trust for Caddy's local CA, behind one UAC prompt |
| `bin/opensearch-security` | apply the rendered OpenSearch users, roles and mappings to the running cluster |
| `bin/secrets init\|encrypt\|decrypt …` | encrypted copies of servers' `.env` ([README](secrets/README.md)) |
| `bin/build [tag]` | rebuild the dev image, or build a prod image as CI does, from the working tree |

## Configuration: .env and env.php

- **`.env` is the only place to change anything.** `env.php` is regenerated from it every time a PHP
  container starts. So an edit to `env.php` lasts until the next restart, and so do
  `bin/magento cache:enable/disable` and `config:set --lock-env`.
- **After changing `.env`,** run `bin/start <service>`, which recreates the container with the new
  values. `bin/restart` keeps the old ones. On a server, the next release also brings every service up
  to date ([Releases](#releases)).
  - **On a server, `bin/start app` (or `bin/start` with no service) leaves Varnish asking the old app.**
    The recreated app can get a new address, and Varnish looks it up only when its VCL loads, so uncached
    pages answer "Backend fetch failed" until the VCL is reloaded. `bin/release <the live image>` restarts
    the app and reloads the VCL. To reload it by hand:
    `n=reload_$(date +%s) && docker exec <project>-varnish varnishadm vcl.load "$n" /etc/varnish/stack/default.vcl && docker exec <project>-varnish varnishadm vcl.use "$n"`
  - **A change that reaches Magento's config needs `bin/magento app:config:import`.** `env.php`'s
    `system` section comes from `CRON_GROUPS`' minute lists, `SMTP_*`, `MAGENTO_BASE_URL` and the
    Varnish settings. Changing one changes the config's hash, and Magento refuses pages until the import
    runs. `bin/start` doesn't run it; `bin/release` does.
- **Rendered files** (the Caddyfile, the VCL, the compose files) change only through `bin/render`, and
  `bin/start` renders. Caddy never notices a new Caddyfile by itself, so `bin/start` also reloads it.
- **Worker threads and memory.** `FRANKENPHP_WEB_WORKERS`, `FRANKENPHP_STATIC_WORKERS` and
  `FRANKENPHP_MEDIA_WORKERS` set how many PHP threads each FrankenPHP worker runs. setup writes 4/4/2 in
  dev and 8/4/2 on servers. Every thread boots its own Magento, so these set both the first-start time and
  the app's memory.
  - **On servers,** `APP_MEM_LIMIT` (for each app colour), `CRON_MEM_LIMIT`, `CONSUMERS_MEM_LIMIT`,
    `MARIADB_MEM_LIMIT`, `OPENSEARCH_MEM_LIMIT` and `DOZZLE_MEM_LIMIT` cap the containers. `setup server`
    warns when the caps add up to more than the host's RAM during a release. With `CONSUMERS_RUNNER=cron`
    the consumers run in the cron container, so `CRON_MEM_LIMIT` covers them, and the idle consumers
    container needs little.
  - `.env.example` has the sizing rule and what was measured in prod mode: about 35 MiB per web thread,
    about one web thread per CPU core, and OpenSearch's cap at least 1 GiB above its heap.

## Releases

`bin/release <image>` puts an image live on a server, in place: the active colour's app is replaced by
one on the new image. The comment at the top of `deploy/bin/release` lists every step.

- **The storefront is fully up until the window opens.** Before it, the image is pulled, cron and the
  consumers stop, a throwaway container of the image says whether the schema, the queues or the config
  need work, and a release that needs `setup:upgrade` takes a snapshot of the database.
  - Cron and the consumers stop before that container starts, so the two never run at once. On a small
    server, a cron run and that container together are the release's peak in memory and CPU.
  - So they're off for longer than the window: from the stop, through the check and any snapshot, until
    after the release is public. Messages wait in their queues. Cron jobs that fall due meanwhile run
    once cron is back, unless they're older than their group's schedule lifetime (15 minutes by
    default): Magento marks those missed.

  A queue the code declares that RabbitMQ doesn't have yet (`queue:config:status`) needs `setup:upgrade`
  as much as a schema change does: nothing else declares queues, and RabbitMQ discards what Magento
  publishes for a queue that isn't there, without an error on Magento's side. `queue:config:status` is
  Mage-OS's; Magento Open Source has no such command, so there `bin/release` says so and can't see a new
  queue. After a release that adds a queue and changes nothing else, run
  `bin/magento setup:upgrade --keep-generated`.
- **In the window, Varnish answers from its cache only.** Its backend is forced sick, so it serves every
  page it has cached, including pages up to 15 minutes past their TTL (its grace). Everything else
  fails: uncached pages, pages further past their TTL, the cart, checkout and the admin. The window
  covers stopping the app, bringing the data services up to date (below), the throwaway container's
  work (`setup:upgrade` when the schema or the queues change, otherwise a cache flush), the new app's
  boot, the smoke check and a VCL reload. `bin/release` prints how long it lasted.
- **Every release brings the other services up to date.** Compose recreates each one whose definition
  (the compose files, `.env`) or image changed, says which, and leaves the rest running. So a Renovate
  update of a service's tag, or a change to its settings in `.env`, reaches it at the next release.
  - **The data services** (MariaDB, both Valkeys, RabbitMQ, OpenSearch) go inside the window, after the
    app stops: nothing uses them then, and the new app boots and is checked against them. Each one
    recreated adds its restart to the window.
  - **Varnish, Caddy and Dozzle** go after the window, with Varnish's purge: Varnish's cache is what
    answers in the window, and Caddy carries every request. Each one recreated is a blip of a few
    seconds. If one doesn't come up, `bin/release` fails once the rest is done, naming them.
  - **Their new images are pulled, and a new OpenSearch version is built, before the window.** An image
    already on the server isn't pulled again, even for a tag that moves (`MARIADB_TAG=11.4`): a service
    changes when its tag does, not when the registry's copy does.
  - **A rollback puts back the app only,** and so does a release that goes back. A service stays on its
    new version; to go back, set its tag in `.env` and release again. Renovate holds the data services'
    major versions for approval on its Dependency Dashboard.
- **A release that needs `setup:upgrade` keeps the window open for the whole of it.** That
  includes every module's recurring scripts, which run whatever the release changed:
  - `Magento_Indexer` recreates the database triggers of every indexer on "Update by Schedule".
  - On a store with sample data, `Magento_ConfigurableSampleData` reindexes everything.

  On a test store with sample data and a slow disk, the window lasted from 4 to 18 minutes.
- **Varnish's cache lasts until the release is public.** The throwaway containers run with the
  `full_page` cache type off, so `setup:upgrade` and `cache:flush` don't purge Varnish. `bin/release`
  purges it once the release is public.
- **The smoke check gates the release.** It asks the new app directly for the home page, the way the
  public will. The VCL reload that follows is what makes the release public. If the check, or anything
  else in the window, fails, the image that was live goes back, inside the same window.
- **`bin/release --rollback`** releases the image from before the last release. When that image's code
  needs the schema changed back, its `setup:upgrade` runs with `--data-restore=1`: columns and tables the
  last release dropped come back, from the dumps that `--safe-mode=1` writes to `var/` on every release.
  What the last release added stays, and so do its data patches. Every write since the release is kept.
  A rollback takes no snapshot.
- **The snapshot** is the last resort: `<DATA_DIR>/snapshots/release-<UTC time>.sql.gz`, taken before the
  window by each release that runs `setup:upgrade`. Once such a release succeeds, the older snapshots go.
- **Blue/green isn't built yet.** It would start the new image on the idle colour, beside the old one,
  and so remove the window's boot time.

### When a release fails

- **Before the window:** nothing has changed, and `bin/release` says why. If cron and the consumers had
  stopped, they start again first. If they don't come back, `bin/release` says so: fix the cause, then
  `bin/start cron consumers`.
- **In the window:** the image that was live goes back, in the same window, and `bin/release` fails
  naming the cause. A failed `--rollback` isn't undone.
- **After the window:** the release is public, but cron or the consumers didn't become healthy on the new
  image, about 2 minutes after they started. `bin/release` fails with "… is live, but cron and the
  consumers didn't start". Nothing rolls back: the new image stays live, and Supervisor keeps retrying the
  failing programs. [Monitoring](#monitoring) says how to find which one and why. Fix the cause and run
  `bin/start cron consumers`, or put the previous image back with `bin/release --rollback`: the release
  was recorded the moment it went public, so `--rollback` puts back the image that was live before it.
- **If going back fails too,** the store stays in the window: Varnish answers from its cache, nothing
  reaches the app, and cron and the consumers are stopped. `bin/release` prints that state, including
  whether maintenance mode is on. Fix the cause, then run `bin/release` with an image that works; it opens
  the window again and closes it.
- **Restoring the snapshot** loses every write made after the time in its name: orders, payments the
  payment provider has already taken, new customers. Only a person decides that. With the store in the
  window:

  ```bash
  gunzip < <DATA_DIR>/snapshots/release-<UTC time>.sql.gz | bin/mysql
  bin/release <the image that was live before>
  ```

  Every table in the dump goes back to the snapshot. Tables the failed release added stay, and the older
  code ignores them.

## Deploying

CI puts each published image live (`.github/workflows/deploy.yml`). A push to `staging` goes to the
staging server, and a published release to the production server. A deploy is two jobs:

1. **The sync** makes the server's `deploy/` match the commit, then runs `bin/render` and reloads Caddy there.
2. **The release** runs `bin/release <image>` on the server.

Both run `deploy/ci/deploy.sh`, which also works by hand with the same settings in its environment.

- **The sync compares content** (rsync's checksum), so a file edited by hand on the server counts as a
  difference. It deletes from the server's `deploy/` whatever the commit doesn't have, and the job log
  lists every change before it's made. A changed compose file reaches the running services at the
  release, which brings each one up to date ([Releases](#releases)). After a sync alone, `bin/start
  <service>` does it.
- **The release survives a dropped connection.** It runs under `nohup` on the server while CI follows its
  log, so if the connection drops, the release carries on rather than stopping in its window. The log
  stays in `.stack/release/ci-<run id>-<attempt>.log`.
- **The registry token never touches the server's disk.** A private image is pulled with a read-only
  token that Docker gets from a credential helper (`ci/credential-helper`) reading it from memory, for that
  one pull. There's no `docker login`, so the server keeps no login.
- **By hand:** Actions → deploy → Run workflow releases an image or rolls back, and Actions → sync-deploy
  syncs `deploy/` alone. Both use `deploy/` from the branch or tag you pick there.

### Setting up deploys

1. **A key pair for the deploy user.** Create it on your machine (`ssh-keygen -t ed25519 -f deploy-key -N ''`)
   and give setup the public half: `deploy/setup server … --deploy-key deploy-key.pub`. setup creates the
   user (`--deploy-user`, default `deploy`) and gives it the project's files. The private half goes only
   into GitHub.
2. **The server's host key,** as `ssh-keyscan -t ed25519 <host>` prints it (add `-p <port>` for another
   port). Compare its fingerprint with the server's own (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`
   on the server): it's the only host key CI accepts.
3. **A Docker Hub access token with Read-only access,** for pulling.
4. **Two environments in the shop's repository,** under Settings → Environments: `staging-deploy` and
   `production-deploy`. They're kept apart from the build's `staging` and `production`, so the deploy
   never sees the build's Docker Hub write token, and the build never sees the SSH key.

   | Kind | Name | |
   | --- | --- | --- |
   | variable | `DEPLOY_HOST` | the server's hostname or IP address |
   | variable | `DEPLOY_PATH` | the project root on it, e.g. `/opt/myshop` |
   | variable | `DEPLOY_KNOWN_HOSTS` | the line from step 2 |
   | variable | `DEPLOY_PORT`, `DEPLOY_USER` | optional: default `22` and `deploy` |
   | variable | `REGISTRY_USERNAME` | the Docker Hub user the token belongs to |
   | secret | `DEPLOY_SSH_KEY` | the private key from step 1 |
   | secret | `REGISTRY_TOKEN` | the token from step 3 |

   Restrict deployment branches and tags as for the build's environments: `staging` for
   `staging-deploy`, your release tags for `production-deploy`. To approve each production deploy, add
   required reviewers to `production-deploy`. GitHub then asks once for each of its two jobs.

**Before a server is set up** (its environment has no `DEPLOY_HOST`), a published image isn't deployed
and the run shows a notice instead. A deploy started by hand fails, naming what's missing, and so does any
deploy once `DEPLOY_HOST` is set but another setting is missing.

## Dev URLs

| URL | |
| --- | --- |
| `https://<domain>/` | the store, through Varnish (`bin/varnish off` bypasses it) |
| `https://logs.<domain>/` | Dozzle: every container's log, including the Magento log files |
| `https://mail.<domain>/` | Mailpit: all outgoing mail lands here, whatever the database says |
| `https://pma.<domain>/` | phpMyAdmin |
| `https://mq.<domain>/` | RabbitMQ management (`RABBITMQ_USER` and `RABBITMQ_PASSWORD`) |
| `https://search.<domain>/` | OpenSearch Dashboards (`admin` and `OPENSEARCH_ADMIN_PASSWORD`) |

Caddy listens on 127.0.0.1 only. Dashboards runs only while `DEV_PROFILES` includes `search-ui`, which is
the default. Set `DEV_PROFILES=none` to save its memory. `search.` then explains that it's off and how to
turn it on.

## Monitoring

### Health

The app, Varnish, the data services, cron and the consumers have health checks, and `bin/status` shows each
one's state.

- **Cron and the consumers are healthy** when every Supervisor program in them has been running for 30 s
  or more, or when the container has nothing to run on purpose. An example of the second is consumers
  with `CONSUMERS_RUNNER=cron`.
  - The 30 s catches a program that fails after Supervisor counts it started (5 s). Supervisor restarts
    such a program at once, so it's running most of the time. A consumer whose RabbitMQ is down does
    this.
  - So they're healthy no sooner than about 30 s after they start.
  - A consumer restarts after `CONSUMER_MAX_MESSAGES`, and that alone never makes it unhealthy. Under
    heavy load, restarts less than 30 s apart for 90 s in a row can, though nothing is wrong.
- **When they go unhealthy:** a program that never stays up 30 s shows unhealthy about 2 minutes after
  the container starts: the 60 s start period, then three failed checks 30 s apart. One that starts
  failing later shows within about 90 s.
- **Nothing restarts on an unhealthy container.** Supervisor retries a failing program itself, without
  end.
  - A program that fails within 5 s waits a second longer each time; after an hour of failures, it tries
    about every 85 s.
  - One that fails later is restarted at once.
  - So a consumer whose RabbitMQ or database was down comes back by itself, soon after they do.
- **setup and `bin/release` wait for cron and the consumers to be healthy.** setup starts them last,
  after `setup:upgrade`, because a new RabbitMQ has no queues before it.
- **To see which program failed:**
  `docker inspect --format '{{range .State.Health.Log}}{{.Output}}{{end}}' <project>-consumers` (or
  `-cron`). Then `bin/log consumers` shows why. A name in `MAGENTO_CONSUMERS` that no module declares never
  starts; `bin/consumers list` flags it.

### Dozzle: logs and alerts

Dozzle shows this project's container logs, and sends the alerts.

- **In dev,** it's at `https://logs.<domain>/`, through Caddy on 127.0.0.1, with no login.
- **On a server,** it has no route through Caddy. It listens on the server's `127.0.0.1:DOZZLE_PORT`
  (default 8080) and asks for a login.
  - It holds the Docker socket, which is root on the host, and its pages show the logs, customer data
    included.
  - Shell and actions (starting, stopping and removing containers) are off.
  - **`DOZZLE_MEM_LIMIT` caps it** (256 MiB; it peaked at 34). If it hits the cap, Docker restarts it,
    and no alert is sent about that: Dozzle is the one that would send it.
  - **It won't start without a login.** With no `DATA_DIR/dozzle/users.yml`, it exits, and Docker
    restarts it in a loop.
  - **setup asks for the first login,** a name and a password typed twice.
    - Without a terminal, setup stops there, unless `--dozzle-users FILE` gives it a `users.yml` made
      elsewhere.
    - A re-run keeps the logins already there.
  - **Add another login:** `bin/dozzle-user <name>`, then `bin/restart dozzle`. The password is typed, and
    Dozzle stores only its bcrypt hash, in `DATA_DIR/dozzle/users.yml`.
  - **A server set up before Dozzle was in the template** gets neither Dozzle nor its directory from the
    sync or `bin/release`. In this order:
    1. Create the directory for the deploy user:
       `sudo install -d -m 0700 -o <deploy user> -g <deploy user> <DATA_DIR>/dozzle`.
       Without it, Docker creates the directory owned by root, and `bin/dozzle-user` refuses it.
    2. Add a login: `bin/dozzle-user <name>`.
    3. Seed the alerts, if `ALERT_WEBHOOK_URL` and `ALERT_WEBHOOK_FORMAT` are set: `bin/dozzle-alerts`.
    4. Start it: `bin/start dozzle`.
  - **Open it** through an SSH tunnel: `ssh -L 8080:127.0.0.1:8080 <user>@<server>`, then
    `http://localhost:8080/` on your machine.

#### Alerts

Dozzle's alerts are rules and a destination, on its Notifications page.

- **The destination** posts to `ALERT_WEBHOOK_URL` in the format `ALERT_WEBHOOK_FORMAT` names.
  - `slack`, `discord`, `ntfy` or `teams`. `teams` is for a Workflows URL, and is unverified.
  - For ntfy, the URL is the topic's own, `https://ntfy.sh/<a long random topic>`. On a public ntfy
    server, whoever knows the topic can read the alerts.
  - The URL is a secret. Only the Dozzle container gets it, never a Magento one, and Dozzle's files
    hold only `${ALERT_WEBHOOK_URL}`, which it expands when it sends.
- **On a server, the template seeds the rules once.**
  - setup writes `DATA_DIR/dozzle/notifications.yml` from `deploy/config/dozzle` when both settings
    are set and there's no such file yet.
  - `bin/dozzle-alerts` does the same alone: after setting the URL later, or on a server set up before
    the alerts were in the template. It restarts Dozzle, which reads the file only when it starts.
  - From then on the Notifications page owns the rules: change them there, and neither setup nor
    `bin/dozzle-alerts` touches the file again.
  - Dev isn't seeded. Its Notifications page works the same, and keeps its rules in a volume.
- **The seeded rules,** each one for this project's containers only:

  | Rule | Sends when | At most |
  | --- | --- | --- |
  | Container Unhealthy | a container's health check turns unhealthy | once a minute per container |
  | Container Non-0 Exit | a container other than OpenSearch stops with an exit code other than 0 (a crash, or Docker killing it) | every 5 minutes per container |
  | Out of memory | a container hits its memory limit | every 5 minutes per container |
  | Supervisor Crash | Supervisor logs that a program in cron or the consumers exited when it shouldn't have | every 15 minutes per container |
  | Container Healthy | a container's health check turns healthy, after a failure and on every normal start, release included | once a minute per container |
  | OpenSearch Abnormal Exit | OpenSearch stops with an exit code other than 0 or 143. Its Java runtime exits 143 after every clean stop, so 143 isn't a crash there. | every 5 minutes |

  - Compose's one-off containers are left out: the release's throwaway containers (its checks,
    `setup:upgrade`, `cache:flush`) and `bin/dozzle-user`'s. A command that fails there, such as
    `setup:db:status` reporting that an upgrade is due, isn't a failing service.
  - Each message names the rule and the container, then Dozzle's detail: the event, or for Supervisor
    Crash its exit line.
- **Never add a rule that sends a Magento log line.** The logs carry customer data, and the message
  leaves the server. The Supervisor Crash rule matches only Supervisor's own line.

## OpenSearch security

Security and TLS are on, even in dev. setup generates a private CA and the node and admin certificates
in `.stack/opensearch/`, and three users:

- `admin`, the administrator
- `kibanaserver`, for Dashboards
- `magento`, which can do everything on indices under `OPENSEARCH_INDEX_PREFIX` and under each of
  `OPENSEARCH_EXTRA_INDEX_PREFIXES`, plus read alias names, index statistics and index settings everywhere

OpenSearch reads its users and roles itself only when it first creates its security index. After that,
`bin/opensearch-security` applies them, and setup runs it on every run. **The files win:** a change made
through Dashboards or the security REST API is reverted on the next setup run.

- **To change a password:** set it in `.env`, delete `.stack/opensearch/hashes.env`, then re-run setup.
- **To change a role:** edit `templates/opensearch/roles.yml.tpl`, then run `bin/opensearch-security`.
- **If a module keeps its own indices** under a prefix of its own setting, `magento` gets a 403 on them
  (`no permissions for [indices:data/read/search]`, or an `Unknown 403 error` on a write). Add that
  prefix to `OPENSEARCH_EXTRA_INDEX_PREFIXES` in `.env`, then run `bin/opensearch-security`.
- **If the project name changes,** setup issues a new node certificate for `<project>-opensearch` from the
  same CA.

## When something fails

- **A new project stopped partway:** re-run setup.
  - If it stopped while adding worker mode, it offers to repair the project or create it again.
  - If create-project itself didn't finish, it offers only to create it again.
  - Without a terminal, `--repair` or `--recreate` gives the answer.
  - setup never offers to delete a project it didn't create.
- **The installer failed:** setup asks whether to clean up. That removes the `env.php` the failed install
  wrote (and restores the previous one), drops and recreates the database it filled, and turns
  maintenance mode off. If you say no, or setup never got to ask, the next run asks first. Without a
  terminal, `--repair` answers yes.
- **Setup failed after loading a dump** (`--import`, dev or server): re-run the same command. It skips
  the load and carries on with what follows it: `setup:upgrade`, on a server the SMTP password, and the
  reindex. The reindex is what fills this stack's OpenSearch.
- **The load itself didn't finish** (an error, Ctrl-C, a reboot): the database holds part of the dump.
  The next run with `--import` asks whether to drop it and load the dump again. Without a terminal,
  `--repair` answers yes. setup does this only for a database it found empty before the load; it
  records each import's progress in `.stack/install/import`.
- **An installer step timed out** ("exceeded the timeout of 30 seconds"): the installer gives its
  post-install steps fixed time limits, and a timeout stops the whole install, even though
  `setup:install` has finished. `var/log/stack-install-timing.log`, in the Magento root, has one
  section per installer run. It shows when each step started and ended. For each step it also logs, every
  2 s, whether the step was on a CPU (state `R`), waiting on the disk (`D`) or waiting on something else
  (`S`), its CPU time and I/O, and the machine's load and pressure. If the installer ran as a user other
  than www-data or root, the log and the terminal say so.
- **`search.` shows a 503:** Dashboards is off (`DEV_PROFILES`).
- **`search.` shows a 502 with a message:** it's on but not answering yet. Try `bin/status` and
  `bin/log opensearch-dashboards`.
- **OpenSearch won't start:** check `vm.max_map_count`. setup prints how to set it.
- **A reindex fails with a 403 from OpenSearch:** its log names the missing permission. Add it to the
  `magento` role, then run `bin/opensearch-security`.
- **The admin password is lost** (setup stopped after the install, or it scrolled away): use "Forgot your
  password?" on the admin login. The reset link goes to `ADMIN_EMAIL`, and in dev it lands in Mailpit.
- **Ports 80 and 443 are taken:** pass `--http-port` and `--https-port` to setup.
- **"Maximum execution time of 600 seconds exceeded" in dev, seconds after a code or `app/etc` change:**
  not a timeout. With `FRANKENPHP_WATCH=1`, a change restarts every PHP thread, and FrankenPHP stops a
  thread still busy after 6 seconds. `bin/log app` shows "force-killing thread on reboot timeout" at the
  same second. PHP reports that stop with the timeout message. A cold Magento boot takes longer than 6
  seconds, so a change during one (`setup:upgrade` writing `config.php`, for example) shows these. The
  threads start again by themselves.
- **A container runs but can't reach the others after a failed start** (for example, `search.` gives a 502
  while Dashboards is up): a failed start can drop a container's networks (moby/moby#51758). Before
  every `up`, the commands here remove a container that was created but never started, so it's created
  again. One that had run before needs `bin/start <service> --force-recreate`.
