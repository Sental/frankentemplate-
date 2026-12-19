<?php
/**
 * Writes app/etc/env.php from the container's environment.
 *
 * Why a generator: the stack treats env.php as derived state. Every container start
 * rewrites it from .env, so an environment's configuration is exactly its .env, never
 * whatever a CLI command wrote into env.php months ago. In production that
 * immutability is the point. It has three consequences:
 *
 *  - var_export() does the quoting, so a secret may contain any character.
 *  - The file is replaced by an atomic rename, so the app, cron and consumers
 *    containers can start together without one of them reading half a file.
 *  - `bin/magento cache:enable` and `config:set --lock-env` only last until the next
 *    container start. Cache state and locked config belong in .env.
 *
 * Usage:
 *   php generate-env-php.php --write   write /app/app/etc/env.php
 *   php generate-env-php.php --diff    list what --write would change, secrets masked
 *
 * Inputs are environment variables. The compose templates set the service hosts;
 * .env sets the rest. A missing required value is a hard error naming the variable,
 * never a silent default.
 */
declare(strict_types=1);

const MAGENTO_ROOT = '/app';
const ENV_PHP = MAGENTO_ROOT . '/app/etc/env.php';

/**
 * Magento core cache types. They're always written, because Magento treats a type
 * missing from env.php as disabled. A module's own types (elasticsuite,
 * compiled_plugins, ...) come from MAGENTO_CACHE_TYPES_EXTRA. deploy/setup reads the
 * same file, so the list exists only once.
 */
define('CORE_CACHE_TYPES', require __DIR__ . '/core-cache-types.php');

/** cronGroups(): the one parser for CRON_GROUPS, shared with stack-entrypoint. */
require_once __DIR__ . '/cron-schedule.php';

/**
 * How many minutes past a cron group's longest gap its rows are generated ahead and
 * kept, when CRON_GROUPS gives it a minute list. It covers the group's own run taking a
 * while: Magento checks a row's age when the run reaches that row, not when it starts.
 */
const CRON_GAP_MARGIN = 10;

/** Keys whose values --diff masks, so diff output is safe to paste. */
const SECRET_KEYS = ['password', 'key', 'http_auth_pwd', 'opensearch_password', 'id_salt'];

/**
 * Reads an optional environment variable. Unset and empty both count as absent,
 * because Compose passes an unset .env value through as an empty string.
 */
function env(string $name, string $default = ''): string
{
    $value = getenv($name);
    return ($value === false || $value === '') ? $default : $value;
}

/** Reads a required environment variable, or stops with a message naming it. */
function required(string $name): string
{
    $value = env($name);
    if ($value === '') {
        throw new RuntimeException("$name is required but empty: set it in .env (see deploy/.env.example)");
    }
    return $value;
}

/** Splits a comma- or whitespace-separated list, dropping empty entries. */
function listOf(string $value): array
{
    return array_values(array_filter(array_map('trim', preg_split('/[\s,]+/', $value) ?: []), 'strlen'));
}

/**
 * Who starts the queue consumers (CONSUMERS_RUNNER), as Magento's two settings.
 *
 *  - supervisor: the consumers service keeps one process per MAGENTO_CONSUMERS entry
 *    running, each waiting for messages. Cron must not start them too: Supervisor's
 *    processes take no lock (only cron's --single-thread does), so cron's lock check
 *    can't see them and would start a second copy of each.
 *  - cron: the consumers_runner job, in the cron group `consumers`, starts each listed
 *    consumer when its queue has messages (Magento's only_spawn_when_message_available,
 *    left at its default), and the consumer exits once its queue is empty. Nothing
 *    runs between batches, which is the point on a small server.
 *
 * MAGENTO_CONSUMERS is what runs in both modes, and empty means none. Magento reads an
 * empty `consumers` list as every consumer, so an empty list turns the cron runner off
 * rather than being passed through.
 *
 * @return array{0: array, 1: int} cron_consumers_runner, and queue/consumers_wait_for_messages
 */
function consumersRunner(): array
{
    $runner = env('CONSUMERS_RUNNER', 'supervisor');
    if (!in_array($runner, ['supervisor', 'cron'], true)) {
        throw new RuntimeException("CONSUMERS_RUNNER must be supervisor or cron, not '$runner'");
    }
    if ($runner === 'supervisor') {
        return [['cron_run' => false], 1];
    }
    if (!array_key_exists('consumers', cronGroups(env('CRON_GROUPS', 'default index')))) {
        throw new RuntimeException(
            'CONSUMERS_RUNNER=cron needs the consumers group in CRON_GROUPS: its consumers_runner job is what starts them'
        );
    }
    $consumers = listOf(env('MAGENTO_CONSUMERS'));
    if ($consumers === []) {
        return [['cron_run' => false], 0];
    }
    $maxMessages = env('CONSUMER_MAX_MESSAGES', '1000');
    if (!ctype_digit($maxMessages) || (int) $maxMessages < 1) {
        throw new RuntimeException("CONSUMER_MAX_MESSAGES must be a whole number above 0, not '$maxMessages'");
    }
    return [
        [
            'cron_run' => true,
            // A consumer's own maxMessages (queue_consumer.xml) takes precedence over this.
            'max_messages' => (int) $maxMessages,
            'consumers' => $consumers,
        ],
        0,
    ];
}

/** Builds the env.php array. Every value comes from the environment. */
function buildConfig(): array
{
    $cryptKey = required('CRYPT_KEY');
    [$cronConsumersRunner, $waitForMessages] = consumersRunner();

    // On a server each colour gets its own cache namespace. While blue and green
    // overlap during a release, the new code must not overwrite cache entries the old
    // code is still reading (GLOBAL_PLUGIN_LIST, compiled config, ...).
    $prefix = env('CACHE_ID_PREFIX');
    if (env('STACK_COLOR') !== '') {
        $prefix .= env('STACK_COLOR') . '_';
    }

    $defaultCache = [
        'id_prefix' => $prefix,
        // A key of the Mage-OS 3.6 adapter map (SymfonyAdapterProvider::$adapterTypeMap).
        // Anything not in the map, a class name included, silently puts the cache on
        // the filesystem.
        'backend' => 'valkey',
        'backend_options' => [
            'server' => required('CACHE_HOST'),
            'port' => env('CACHE_PORT', '6379'),
            'database' => '1',
            'serializer' => 'igbinary',
            'compress_data' => '1',
            'compression_lib' => 'gzip',
            'persistent' => '1',
            'persistent_id' => 'cache_default',
            'timeout' => '2.5',
            'read_timeout' => '2.0',
            'use_lua' => '1',
            'use_lua_on_gc' => '1',
        ],
    ];
    // Preloaded ids are held in each worker's memory for its whole life. Only ids
    // that change at deploy are safe to list: a worker serves any other id stale.
    $preload = listOf(env('MAGENTO_PRELOAD_KEYS'));
    if ($preload !== []) {
        $defaultCache['backend_options']['preload_keys'] = array_map(
            static fn(string $id): string => $prefix . $id,
            $preload
        );
    }

    $fpc = env('FPC_BACKEND', 'varnish');
    if (!in_array($fpc, ['varnish', 'builtin'], true)) {
        throw new RuntimeException("FPC_BACKEND must be varnish or builtin, not '$fpc'");
    }
    $frontends = ['default' => $defaultCache];
    if ($fpc === 'builtin') {
        // Only for the built-in full-page cache: with Varnish, nothing reads or writes it.
        $frontends['page_cache'] = [
            'id_prefix' => $prefix,
            'backend' => 'valkey',
            'backend_options' => [
                'server' => required('CACHE_HOST'),
                'port' => env('CACHE_PORT', '6379'),
                'database' => '2',
                'serializer' => 'igbinary',
                'compress_data' => '0',
                'persistent' => '1',
                'persistent_id' => 'cache_fpc',
            ],
        ];
    }

    $config = [
        'remote_storage' => ['driver' => 'file'],
        'backend' => ['frontName' => required('ADMIN_FRONT_NAME')],
        'crypt' => ['key' => $cryptKey],
        'db' => [
            'table_prefix' => '',
            'connection' => [
                'default' => [
                    'host' => required('DB_HOST'),
                    'dbname' => required('DB_NAME'),
                    'username' => required('DB_USER'),
                    'password' => required('DB_PASSWORD'),
                    'model' => 'mysql4',
                    'engine' => 'innodb',
                    // No initStatements: without them the adapter picks the charset from the
                    // database version (utf8mb4), and setup:upgrade removes a deprecated
                    // 'SET NAMES utf8;'. That removal rewrote env.php on every upgrade, which
                    // restarted the dev workers mid-upgrade.
                    'active' => '1',
                    // 1014 is MYSQL_ATTR_SSL_VERIFY_SERVER_CERT. It's written as the literal
                    // because PHP 8.5 deprecates the PDO::MYSQL_* constants, and they don't
                    // exist at all without pdo_mysql loaded.
                    'driver_options' => [1014 => false],
                ],
            ],
        ],
        'resource' => ['default_setup' => ['connection' => 'default']],
        'x-frame-options' => 'SAMEORIGIN',
        'MAGE_MODE' => env('MAGE_MODE', 'production'),
        'session' => [
            'save' => 'redis',
            'redis' => [
                'host' => required('SESSION_HOST'),
                'port' => env('SESSION_PORT', '6379'),
                'password' => '',
                'timeout' => '2.5',
                'retries' => '0',
                'persistent_identifier' => '',
                'database' => '0',
                'compression_threshold' => '2048',
                'compression_library' => 'gzip',
                'log_level' => '1',
                'max_concurrency' => '6',
                'break_after_frontend' => '5',
                'break_after_adminhtml' => '30',
                'first_lifetime' => '600',
                'bot_first_lifetime' => '60',
                'bot_lifetime' => '7200',
                'disable_locking' => '0',
                'min_lifetime' => '60',
                'max_lifetime' => '2592000',
                'sentinel_master' => '',
                'sentinel_servers' => '',
                'sentinel_connect_retries' => '5',
                'sentinel_verify_master' => '0',
            ],
        ],
        'cache' => [
            'graphql' => ['id_salt' => required('GRAPHQL_ID_SALT')],
            'frontend' => $frontends,
            // Keeps the lock-guarded loader serialising regeneration, so the cache
            // flush after a deploy doesn't stampede.
            'allow_parallel_generation' => false,
        ],
        'config' => ['async' => 0],
        'queue' => [
            'amqp' => [
                'host' => required('AMQP_HOST'),
                'port' => env('AMQP_PORT', '5672'),
                'user' => required('RABBITMQ_USER'),
                'password' => required('RABBITMQ_PASSWORD'),
                'virtualhost' => env('RABBITMQ_VHOST', '/'),
            ],
            // 1 keeps a consumer waiting for messages; 0 ends it once its queue is empty.
            'consumers_wait_for_messages' => $waitForMessages,
        ],
        // Read from here, not from `queue`: an earlier `queue/consumers_runner/cron_run`
        // had no reader, so Magento's default (cron starts the consumers) applied.
        'cron_consumers_runner' => $cronConsumersRunner,
        'lock' => ['provider' => 'db'],
        'db_logger' => [
            'output' => env('DB_QUERY_LOG', 'disabled'),
            'log_everything' => 1,
            'query_time_threshold' => 0.001,
            'include_stacktrace' => 0,
            'include_index_check' => 0,
        ],
        'directories' => ['document_root_is_pub' => true],
        'system' => ['default' => systemDefaults($fpc)],
        'cache_types' => cacheTypes(),
        'downloadable_domains' => listOf(env('STORE_DOMAIN') . ' ' . env('STORE_ALIASES')),
        'install' => ['date' => required('INSTALL_DATE')],
    ];

    if ($fpc === 'varnish') {
        $config['http_cache_hosts'] = [['host' => required('VARNISH_HOST'), 'port' => '80']];
    }

    return $config;
}

/** system/default values: locked in env.php, so the admin shows them read-only. */
function systemDefaults(string $fpc): array
{
    $searchHost = required('OPENSEARCH_HOST');
    $searchPort = env('OPENSEARCH_PORT', '9200');
    $https = env('OPENSEARCH_HTTPS', '1') === '1';
    $searchUser = required('OPENSEARCH_MAGENTO_USER');
    $searchPassword = required('OPENSEARCH_MAGENTO_PASSWORD');
    $indexPrefix = env('OPENSEARCH_INDEX_PREFIX', 'magento2');

    $system = [
        // ElasticSuite. Harmless when the module isn't installed.
        'smile_elasticsuite_core_base_settings' => [
            'es_client' => [
                'servers' => $searchHost . ':' . $searchPort,
                'enable_https_mode' => $https ? '1' : '0',
                // ElasticSuite has no CA-file option; the entrypoint puts the stack's
                // CA in the system trust store instead.
                'enable_certificate_validation' => $https ? '1' : '0',
                'enable_http_auth' => '1',
                'http_auth_user' => $searchUser,
                'http_auth_pwd' => $searchPassword,
            ],
            'indices_settings' => ['alias' => $indexPrefix],
        ],
        // Core OpenSearch. It takes the scheme from the hostname.
        'catalog' => [
            'search' => [
                'opensearch_server_hostname' => ($https ? 'https://' : 'http://') . $searchHost,
                'opensearch_server_port' => $searchPort,
                'opensearch_index_prefix' => $indexPrefix,
                'opensearch_enable_auth' => '1',
                'opensearch_username' => $searchUser,
                'opensearch_password' => $searchPassword,
            ],
        ],
        'system' => [
            'full_page_cache' => [
                'caching_application' => $fpc === 'varnish' ? '2' : '1',
            ],
        ],
    ];

    if ($fpc === 'varnish') {
        // Used when Magento exports a VCL from the admin. The stack renders its own VCL
        // (deploy/templates/varnish), so these only keep that export honest.
        $system['system']['full_page_cache']['varnish'] = [
            'access_list' => required('VARNISH_BACKEND_HOST'),
            'backend_host' => required('VARNISH_BACKEND_HOST'),
            'backend_port' => '80',
            'grace_period' => '900',
        ];
    }

    $smtpHost = env('SMTP_HOST');
    if ($smtpHost !== '') {
        $auth = env('SMTP_AUTH', 'none');
        $ssl = env('SMTP_SSL', 'none');
        if (!in_array($auth, ['none', 'plain', 'login'], true)) {
            throw new RuntimeException("SMTP_AUTH must be none, plain or login, not '$auth'");
        }
        if (!in_array($ssl, ['none', 'ssl', 'tls'], true)) {
            throw new RuntimeException("SMTP_SSL must be none, ssl or tls, not '$ssl'");
        }
        $smtp = [
            'disable' => '0',
            'transport' => 'smtp',
            'host' => $smtpHost,
            'port' => env('SMTP_PORT', '25'),
            'auth' => $auth,
            'ssl' => $ssl,
            'username' => env('SMTP_USER'),
        ];
        // No password here. It's an Encrypted field, and an encryption takes a random
        // nonce, so writing it on every start changed the system section's hash each
        // time: Magento then refused every uncached request until app:config:import, and
        // each container (both colours, cron, consumers) held its own ciphertext. setup
        // server stores it in the database once, when it installs the store
        // (deploy/lib/smtp-password.container.php); the admin changes it after that.
        $system['system']['smtp'] = $smtp;
    }

    $baseUrl = env('MAGENTO_BASE_URL');
    if ($baseUrl !== '') {
        if (!preg_match('#^https?://[^/]+/$#', $baseUrl)) {
            throw new RuntimeException("MAGENTO_BASE_URL must look like https://host[:port]/ (with the trailing slash), not '$baseUrl'");
        }
        $system['web'] = [
            'unsecure' => ['base_url' => $baseUrl],
            'secure' => ['base_url' => $baseUrl, 'use_in_frontend' => '1', 'use_in_adminhtml' => '1'],
        ];
    }

    $cron = cronSchedules();
    if ($cron !== []) {
        $system['system']['cron'] = $cron;
    }

    return $system;
}

/**
 * Magento's schedule settings for each cron group that CRON_GROUPS gives a minute list,
 * as system/cron/<group> values.
 *
 * Magento creates a group's schedule rows only during a run of that group, from that
 * moment up to schedule_ahead_for minutes ahead, at most once every
 * schedule_generate_every minutes. A row older than schedule_lifetime when a run reaches
 * it is marked missed. The settings a group ships with assume it runs every minute:
 * index has 4 minutes ahead and a 2-minute lifetime, so with index=15,20,25 the row of an
 * hourly job due at :00 would never be created. For each group with a minute list:
 *
 *  - schedule_ahead_for and schedule_lifetime become its longest gap between minutes
 *    (round the hour) plus CRON_GAP_MARGIN. Every row due before the next run then exists,
 *    and is still due when that run reaches it.
 *  - schedule_generate_every becomes at most its shortest gap, so every run creates rows.
 *
 * None goes below what the group ships with (or above, for generate_every), and a setting
 * is written only when it differs from that. A value written here overrides one saved in
 * the admin, which then shows the field locked.
 *
 * A job that runs every minute gets a row for every minute. One runs at each of the
 * group's minutes, and the rest end as missed: history, not failures, and Magento's
 * history cleanup removes them.
 *
 * @return array<string, array<string, string>> group => settings
 */
function cronSchedules(): array
{
    $listed = array_filter(
        cronGroups(env('CRON_GROUPS', 'default index')),
        static fn(array $minutes): bool => $minutes !== []
    );
    if ($listed === []) {
        return [];
    }
    $shipped = shippedCronGroups();
    if ($shipped === null) {
        // Cron doesn't run before the code is installed (stack-entrypoint waits for it).
        fwrite(STDERR, '[generate-env-php] no installed code under ' . MAGENTO_ROOT
            . ", so CRON_GROUPS' minute lists get their schedule settings at the next start\n");
        return [];
    }

    $settings = [];
    foreach ($listed as $group => $minutes) {
        if (!isset($shipped[$group])) {
            throw new RuntimeException(
                "CRON_GROUPS: no enabled module defines the cron group $group (etc/cron_groups.xml), "
                . "so its minute list can't be applied"
            );
        }
        $gaps = [];
        foreach ($minutes as $i => $minute) {
            $gaps[] = ($minutes[$i + 1] ?? $minutes[0] + 60) - $minute;
        }
        $ships = $shipped[$group];
        $wanted = [
            'schedule_generate_every' => min($ships['schedule_generate_every'] ?? PHP_INT_MAX, min($gaps)),
            'schedule_ahead_for' => max($ships['schedule_ahead_for'] ?? 0, max($gaps) + CRON_GAP_MARGIN),
            'schedule_lifetime' => max($ships['schedule_lifetime'] ?? 0, max($gaps) + CRON_GAP_MARGIN),
        ];
        foreach ($wanted as $setting => $value) {
            if ($value !== ($ships[$setting] ?? null)) {
                $settings[$group][$setting] = (string) $value;
            }
        }
    }
    return $settings;
}

/**
 * The schedule settings each cron group ships with, read as Magento reads them: the
 * etc/cron_groups.xml of every enabled module in app/etc/config.php's order, a later
 * module's value replacing an earlier one's. The modules come from Composer's
 * installed.json (each package's registration.php files) and app/code, so no Magento
 * code runs.
 *
 * @return array<string, array<string, int>>|null group => settings; null before the code
 *                                                 and app/etc/config.php are there
 */
function shippedCronGroups(): ?array
{
    $installedJson = MAGENTO_ROOT . '/vendor/composer/installed.json';
    $configPhp = MAGENTO_ROOT . '/app/etc/config.php';
    if (!is_file($installedJson) || !is_file($configPhp)) {
        return null;
    }
    $installed = json_decode((string) file_get_contents($installedJson), true);
    $config = include $configPhp;
    if (!is_array($installed) || !is_array($config)) {
        throw new RuntimeException("can't read the module list from $installedJson and $configPhp");
    }

    $registrations = glob(MAGENTO_ROOT . '/app/code/*/*/registration.php') ?: [];
    foreach ($installed['packages'] ?? $installed as $package) {
        $dir = MAGENTO_ROOT . '/vendor/composer/' . ($package['install-path'] ?? '../' . $package['name']);
        foreach ($package['autoload']['files'] ?? [] as $file) {
            if (basename($file) === 'registration.php') {
                $registrations[] = $dir . '/' . $file;
            }
        }
    }
    $modules = [];
    foreach ($registrations as $registration) {
        // Themes, language packs and libraries register too, without a module.xml.
        $moduleXml = dirname($registration) . '/etc/module.xml';
        if (!is_file($moduleXml)) {
            continue;
        }
        $xml = simplexml_load_file($moduleXml);
        if ($xml === false || !isset($xml->module['name'])) {
            throw new RuntimeException("$moduleXml has no module name");
        }
        $modules[(string) $xml->module['name']] = dirname($registration);
    }

    $groups = [];
    foreach ($config['modules'] ?? [] as $name => $enabled) {
        $file = isset($modules[$name]) ? $modules[$name] . '/etc/cron_groups.xml' : '';
        if ((int) $enabled !== 1 || $file === '' || !is_file($file)) {
            continue;
        }
        $xml = simplexml_load_file($file);
        if ($xml === false) {
            throw new RuntimeException("$file isn't valid XML");
        }
        foreach ($xml->group as $group) {
            $id = (string) $group['id'];
            $groups[$id] ??= [];
            foreach (['schedule_generate_every', 'schedule_ahead_for', 'schedule_lifetime'] as $setting) {
                if (isset($group->$setting)) {
                    $groups[$id][$setting] = (int) $group->$setting;
                }
            }
        }
    }
    return $groups;
}

/** Every managed cache type, enabled unless MAGENTO_CACHE_DISABLED lists it. */
function cacheTypes(): array
{
    $types = array_values(array_unique(array_merge(CORE_CACHE_TYPES, listOf(env('MAGENTO_CACHE_TYPES_EXTRA')))));
    $disabled = listOf(env('MAGENTO_CACHE_DISABLED'));
    $unknown = array_diff($disabled, $types);
    if ($unknown !== []) {
        throw new RuntimeException(
            'MAGENTO_CACHE_DISABLED names cache types this stack doesn\'t manage: ' . implode(', ', $unknown)
            . '. Add module types to MAGENTO_CACHE_TYPES_EXTRA.'
        );
    }
    $result = [];
    foreach ($types as $type) {
        $result[$type] = in_array($type, $disabled, true) ? 0 : 1;
    }
    return $result;
}

function render(array $config): string
{
    return "<?php\n"
        . "// GENERATED by stack-entrypoint from the container environment (.env).\n"
        . "// Do not edit: the next container start overwrites it. Change .env instead.\n"
        . 'return ' . export($config) . ";\n";
}

/**
 * var_export() with short array syntax, laid out as Magento's own env.php writer lays it out
 * (DeploymentConfig\Writer\PhpFormatter): four-space indent, lists without keys. Unlike
 * PhpFormatter, an empty array is written as [].
 */
function export(mixed $value, int $depth = 1): string
{
    if (!is_array($value)) {
        return $value === null ? 'null' : var_export($value, true);
    }
    if ($value === []) {
        return '[]';
    }
    $list = array_is_list($value);
    $lines = [];
    foreach ($value as $key => $item) {
        $lines[] = str_repeat('    ', $depth)
            . ($list ? '' : var_export($key, true) . ' => ')
            . export($item, $depth + 1);
    }
    return "[\n" . implode(",\n", $lines) . "\n" . str_repeat('    ', $depth - 1) . ']';
}

function writeAtomically(string $path, string $contents): void
{
    // Random, not the PID: in dev, app, cron and consumers share app/etc and start the
    // generator at the same moment, each with the same PID in its own namespace.
    $tmp = $path . '.tmp.' . bin2hex(random_bytes(6));
    if (file_put_contents($tmp, $contents, LOCK_EX) === false) {
        throw new RuntimeException("cannot write $tmp");
    }
    chmod($tmp, 0640);
    if (!rename($tmp, $path)) {
        @unlink($tmp);
        throw new RuntimeException("cannot move $tmp into place as $path");
    }
}

/** Flattens a nested array into dotted paths, for --diff. */
function flatten(array $data, string $prefix = ''): array
{
    $flat = [];
    foreach ($data as $key => $value) {
        $path = $prefix === '' ? (string)$key : $prefix . '.' . $key;
        if (is_array($value) && $value !== [] && !array_is_list($value)) {
            $flat += flatten($value, $path);
        } else {
            $flat[$path] = $value;
        }
    }
    return $flat;
}

function isSecret(string $path): bool
{
    $leaf = substr($path, (int)strrpos($path, '.') + 1);
    return in_array($leaf, SECRET_KEYS, true);
}

function show(string $path, mixed $value): string
{
    return isSecret($path) ? '***' : export($value);
}

/** Prints what --write would change. Exit code 0 = no change, 1 = changes. */
function diff(array $new): int
{
    $old = is_file(ENV_PHP) ? (include ENV_PHP) : [];
    $old = is_array($old) ? flatten($old) : [];
    $new = flatten($new);
    $changes = 0;
    foreach ($new + $old as $path => $_) {
        $before = $old[$path] ?? null;
        $after = $new[$path] ?? null;
        if ($before === $after) {
            continue;
        }
        $changes++;
        if (!array_key_exists($path, $old)) {
            printf("+ %s = %s\n", $path, show($path, $after));
        } elseif (!array_key_exists($path, $new)) {
            printf("- %s (was %s)\n", $path, show($path, $before));
        } else {
            printf("~ %s: %s -> %s\n", $path, show($path, $before), show($path, $after));
        }
    }
    return $changes === 0 ? 0 : 1;
}

function main(array $argv): int
{
    $mode = $argv[1] ?? '';
    try {
        $config = buildConfig();
        switch ($mode) {
            case '--write':
                writeAtomically(ENV_PHP, render($config));
                fwrite(STDERR, "[generate-env-php] wrote " . ENV_PHP . "\n");
                return 0;
            case '--diff':
                return diff($config);
            default:
                fwrite(STDERR, "usage: php generate-env-php.php --write|--diff\n");
                return 2;
        }
    } catch (Throwable $e) {
        fwrite(STDERR, '[generate-env-php] ' . $e->getMessage() . "\n");
        return 2;
    }
}

exit(main($argv));
