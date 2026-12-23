# {{GENERATED_HEADER}}
#
# Server overlay (staging and production), on top of compose.yaml.
#
# Two app services, blue and green, only one of them active. COMPOSE_PROFILES (set by
# bin/render from ACTIVE_COLOR) starts only the active colour. bin/release replaces the
# active colour in place, on the new image. The idle colour is for blue/green, which
# isn't built yet: it would start the new image there, beside the old one, and switch
# Varnish over. Each colour pins its own image and has its own cache namespace.
#
# Cron and consumers run the active colour's image and cache namespace. bin/release
# recreates them after each release.
#
# Dozzle (logs and alerts) listens on the server's 127.0.0.1 only, behind a login.

x-server-php: &server-php
  scale: 1
  pull_policy: missing
  # Each app colour's cap. Cron and consumers set their own below: they run no
  # FrankenPHP workers, so their memory has nothing to do with the app's.
  mem_limit: ${APP_MEM_LIMIT:-3g}
  volumes:
    - ${DATA_DIR:?set DATA_DIR in .env}/media:/app/pub/media
    - ${DATA_DIR:?set DATA_DIR in .env}/var:/app/var
  depends_on:
    {{PROJECT}}-mariadb:
      condition: service_healthy
    {{PROJECT}}-valkey-session:
      condition: service_healthy
    {{PROJECT}}-valkey-cache:
      condition: service_healthy
    {{PROJECT}}-rabbitmq:
      condition: service_healthy
    {{PROJECT}}-opensearch:
      condition: service_healthy

x-logging: &logging
  driver: json-file
  options:
    max-size: "${LOG_MAX_SIZE:-10m}"
    max-file: "${LOG_MAX_FILE:-5}"

# Cron's and the consumers' health: every Supervisor program running for 30 s or more,
# or the container idle on purpose (deploy/config/app/supervisor-health.sh says why the
# 30 s). So they're healthy no sooner than about 30 s after they start. A program that
# never stays up 30 s shows as unhealthy about 2 minutes after the container starts (the
# 60 s start period, then three failed checks), and one that starts failing later within
# about 90 s. Three failures in a row, 30 s apart: a consumer's routine restart fails at
# most two. Nothing restarts on it: Supervisor keeps retrying the program itself. It
# shows in bin/status, Dozzle alerts on it, and the `up --wait` for cron and the
# consumers (setup, bin/release) fails on it.
x-supervisor-health: &supervisor-health
  test: ["CMD", "stack-health"]
  interval: 30s
  timeout: 10s
  retries: 3
  start_period: 60s
  start_interval: 5s

services:

  {{PROJECT}}-app-blue:
    extends:
      file: compose.yaml
      service: {{PROJECT}}-php
    <<: *server-php
    profiles: ["blue"]
    container_name: {{PROJECT}}-app-blue
    image: ${APP_IMAGE_BLUE:-{{PROJECT}}-app:unset}
    command: ["web"]
    environment:
      # Gives this colour its own cache namespace (generate-env-php.php).
      STACK_COLOR: blue

  {{PROJECT}}-app-green:
    extends:
      file: compose.yaml
      service: {{PROJECT}}-php
    <<: *server-php
    profiles: ["green"]
    container_name: {{PROJECT}}-app-green
    image: ${APP_IMAGE_GREEN:-{{PROJECT}}-app:unset}
    command: ["web"]
    environment:
      STACK_COLOR: green

  {{PROJECT}}-cron:
    extends:
      file: compose.yaml
      service: {{PROJECT}}-php
    <<: *server-php
    container_name: {{PROJECT}}-cron
    image: ${APP_IMAGE_ACTIVE:-{{PROJECT}}-app:unset}
    # Supervisor, one loop per CRON_GROUPS entry; each loop runs one bin/magento process
    # while its group runs. With CONSUMERS_RUNNER=cron, also the consumers cron starts.
    mem_limit: ${CRON_MEM_LIMIT:-2g}
    command: ["cron"]
    environment:
      STACK_COLOR: ${ACTIVE_COLOR:-blue}
    healthcheck: *supervisor-health

  {{PROJECT}}-consumers:
    extends:
      file: compose.yaml
      service: {{PROJECT}}-php
    <<: *server-php
    container_name: {{PROJECT}}-consumers
    image: ${APP_IMAGE_ACTIVE:-{{PROJECT}}-app:unset}
    # One process per MAGENTO_CONSUMERS entry, under Supervisor. Idle with
    # CONSUMERS_RUNNER=cron: the consumers then run in the cron container.
    mem_limit: ${CONSUMERS_MEM_LIMIT:-2g}
    command: ["consumers"]
    environment:
      STACK_COLOR: ${ACTIVE_COLOR:-blue}
    healthcheck: *supervisor-health

  # Varnish resolves its backend (the active colour) only when its VCL loads, and refuses
  # to load if the name doesn't resolve. Without this, a start could reach Varnish before
  # the app's container exists: the VCL failed, Docker restarted Varnish, and `up --wait`
  # failed setup. Docker knows a container's name as soon as it starts, so service_started
  # is enough; waiting for health would hold Varnish back for the app's whole boot. No `restart: true` as in dev: on a server a
  # colour switch is bin/release's VCL reload. Not covered: after a reboot Docker starts
  # the containers itself, without this order, and Varnish retries under its restart
  # policy until the app is up.
  {{PROJECT}}-varnish:
    depends_on:
      {{VARNISH_BACKEND}}:
        condition: service_started

  {{PROJECT}}-mariadb:
    mem_limit: ${MARIADB_MEM_LIMIT:-2g}

  {{PROJECT}}-opensearch:
    mem_limit: ${OPENSEARCH_MEM_LIMIT:-3g}

  # Dozzle: this project's container logs, and the alerts (unhealthy containers, crashes,
  # Supervisor's failed starts) sent to a webhook. Its rules are seeded once from
  # deploy/config/dozzle (setup, bin/dozzle-alerts), then changed in its web interface,
  # and kept in DATA_DIR/dozzle, with its users (bin/dozzle-user).
  # It holds the Docker socket, which is root on this host whatever the mount says (`:ro`
  # restricts nothing the API can do), and its pages show the logs, customer data
  # included. So it has no route through Caddy: it listens on the server's 127.0.0.1 only,
  # reached through an SSH tunnel (deploy/README.md, Monitoring), and asks for a login.
  # Shell and actions (start, stop, remove containers) are off, set here so a change of
  # Dozzle's defaults can't turn them on.
  {{PROJECT}}-dozzle:
    image: amir20/dozzle:${DOZZLE_TAG:-v11.6.5}
    container_name: {{PROJECT}}-dozzle
    restart: unless-stopped
    # Killed at its cap, Dozzle can't alert about itself: Docker restarts it, silently.
    mem_limit: ${DOZZLE_MEM_LIMIT:-256m}
    logging: *logging
    environment:
      # Only this project's containers, not everything on the Docker host.
      DOZZLE_FILTER: label=com.docker.compose.project={{PROJECT}}
      DOZZLE_NO_ANALYTICS: "true"
      DOZZLE_AUTH_PROVIDER: simple
      DOZZLE_ENABLE_ACTIONS: "false"
      DOZZLE_ENABLE_SHELL: "false"
      # Alert destinations name it as ${ALERT_WEBHOOK_URL}. Only Dozzle gets it: no
      # Magento container ever sees it. Dozzle refuses DOZZLE_* names in references.
      ALERT_WEBHOOK_URL: ${ALERT_WEBHOOK_URL:-}
    ports:
      - "127.0.0.1:${DOZZLE_PORT:-8080}:8080"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ${DATA_DIR:?set DATA_DIR in .env}/dozzle:/data
    # Its own network: it needs no other service, only the socket and the way out to the
    # webhook.
    networks:
      - monitoring

networks:
  monitoring: {}
