# {{GENERATED_HEADER}}
#
# Custom roles. Built-in static roles (all_access, kibana_server, ...) don't need defining.
_meta:
  type: "roles"
  config_version: 2

# Magento and ElasticSuite: full control of their own indices and nothing else. They
# create a new index per reindex, swap the alias, then delete the old generation, so
# they need every action on indices matching the prefix. The patterns are
# OPENSEARCH_INDEX_PREFIX, then each of OPENSEARCH_EXTRA_INDEX_PREFIXES: the prefixes of
# modules that keep their own indices under a prefix of their own setting.
#
# Plus three read-only lookups on every index, for requests that name all indices:
#   - Alias names. Both look an alias up by name alone, which OpenSearch resolves against
#     all indices: core's IndexNameResolver::getIndexFromAlias() sends HEAD /_alias/<name>
#     during every reindex, and ElasticSuite's admin Indices page sends GET /_alias.
#     Without it, the reindex fails with a 403 on indices:admin/aliases/get.
#   - Index statistics and settings. ElasticSuite's Indices page and its health checks
#     send GET /_all/_stats and GET /_all/_settings. Without them, ElasticSuite logs a 403
#     on indices:monitor/stats or indices:monitor/settings/get, shows every index as
#     closed and without a size, and its ghost index and shard checks pass without data.
# They read names, sizes, document counts and settings, never documents or mappings.
#
# If a reindex fails with a security_exception, the log names the missing permission:
# add it here, then run bin/opensearch-security, because OpenSearch reads this file only
# when it first creates its security index. While diagnosing, mapping the user to
# all_access in roles_mapping.yml tells you whether the role is the problem.
magento:
  reserved: false
  cluster_permissions:
    - "cluster_composite_ops"
    - "cluster_monitor"
    - "indices:admin/template/*"
    - "indices:admin/index_template/*"
  index_permissions:
    - index_patterns:
{{OPENSEARCH_INDEX_PATTERNS}}
      allowed_actions:
        - "indices_all"
    - index_patterns:
        - "*"
      allowed_actions:
        - "indices:admin/aliases/get"
        - "indices:monitor/stats"
        - "indices:monitor/settings/get"
