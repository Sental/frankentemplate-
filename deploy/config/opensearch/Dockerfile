# OpenSearch with ElasticSuite's required plugin built in.
#
# Installing plugins into each new container at boot would make every recreate need
# network access and minutes of startup. Building them in once means a container starts
# the same way every time. Compose builds this image from the
# rendered compose file, which passes OPENSEARCH_TAG. The default here matches compose's;
# Renovate keeps the two equal.
ARG OPENSEARCH_TAG=3.10.1
FROM opensearchproject/opensearch:${OPENSEARCH_TAG}

# The `list` check keeps the build working if a future base image ships the plugin.
RUN /usr/share/opensearch/bin/opensearch-plugin list | grep -qx analysis-phonetic \
    || /usr/share/opensearch/bin/opensearch-plugin install --batch analysis-phonetic

# The performance analyzer: nothing in the stack uses it, and on 3.10.1 it logged an ERROR
# at every start (its performance-analyzer.properties isn't in the image), then disabled
# itself. Removed without --purge: its config directory stays, because the image's JVM
# options still name a policy file in it. The `list` check keeps the build working once
# a base image drops it.
RUN if /usr/share/opensearch/bin/opensearch-plugin list | grep -qx opensearch-performance-analyzer; then \
        /usr/share/opensearch/bin/opensearch-plugin remove opensearch-performance-analyzer; \
    fi
