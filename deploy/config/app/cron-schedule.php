<?php
/**
 * CRON_GROUPS: the cron groups the cron container runs, and when. The one parser for it.
 *
 * Space-separated entries, each one of:
 *   group                 every minute
 *   group=m1,m2,...       only at those minutes of the hour, 0 to 59
 * e.g. `default=0,20,40 index=5,25,45 consumers`. Plain minutes only: a crontab field
 * such as *\/10 is written out (0,10,20,30,40,50).
 *
 * generate-env-php.php requires this file. stack-entrypoint runs it on its own, and it
 * prints one line per group, "<group> <minutes>", the minutes comma-separated and empty
 * for every minute; the entrypoint turns each line into a Supervisor program. A value it
 * can't use stops with a message naming CRON_GROUPS, never a guess.
 */
declare(strict_types=1);

/**
 * Parses a CRON_GROUPS value.
 *
 * @return array<string, list<int>> group => its minutes in ascending order; [] means every minute
 */
function cronGroups(string $value): array
{
    $groups = [];
    foreach (preg_split('/\s+/', trim($value), -1, PREG_SPLIT_NO_EMPTY) ?: [] as $entry) {
        [$group, $list] = array_pad(explode('=', $entry, 2), 2, null);
        // The same rule as Magento's cron_groups.xsd.
        if (!preg_match('/^[a-z0-9_]+$/', $group)) {
            throw new RuntimeException(
                "CRON_GROUPS: '$group' isn't a cron group id (lowercase letters, digits and underscores)"
            );
        }
        if (isset($groups[$group])) {
            throw new RuntimeException("CRON_GROUPS: $group is listed twice");
        }
        $minutes = [];
        if ($list !== null) {
            foreach (explode(',', $list) as $minute) {
                if (!preg_match('/^[0-9]{1,2}$/', $minute) || (int) $minute > 59) {
                    throw new RuntimeException("CRON_GROUPS: '$minute' in $entry isn't a minute from 0 to 59");
                }
                if (in_array((int) $minute, $minutes, true)) {
                    throw new RuntimeException("CRON_GROUPS: minute $minute is listed twice in $entry");
                }
                $minutes[] = (int) $minute;
            }
            sort($minutes);
        }
        $groups[$group] = $minutes;
    }
    return $groups;
}

// Run on its own (by stack-entrypoint), not required by another script.
if (realpath((string) ($_SERVER['SCRIPT_FILENAME'] ?? '')) === __FILE__) {
    try {
        // Compose always passes CRON_GROUPS; the fallback is compose's own default.
        $value = getenv('CRON_GROUPS');
        foreach (cronGroups($value === false || $value === '' ? 'default index' : $value) as $group => $minutes) {
            echo $group, ' ', implode(',', $minutes), "\n";
        }
        exit(0);
    } catch (RuntimeException $e) {
        fwrite(STDERR, '[cron-schedule] ' . $e->getMessage() . "\n");
        exit(2);
    }
}
