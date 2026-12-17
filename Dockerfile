# check=skip=SecretsUsedInArgOrEnv
# POSTGRES_PASSWORD has a deliberate, documented default below

ARG PG_MAJOR=17
ARG PREV_PG_MAJOR=15
ARG TIMESCALE_VERSION=2.30

# Stage 1: Get PostgreSQL ${PREV_PG_MAJOR} binaries for upgrade support
FROM timescale/timescaledb-ha:pg${PG_MAJOR}-ts${TIMESCALE_VERSION}-all AS pg-all

USER root

ARG PREV_PG_MAJOR

# Strip debug symbols and remove unnecessary files from PG ${PREV_PG_MAJOR} in this stage
# For pg_upgrade we need bin/, lib/, and extension/ (for TimescaleDB upgrade scripts)
# strip comes from binutils, which the base image does not include; some extension libraries (e.g. timescaledb_toolkit
# 1.23+) ship with ~165 MB of debug info each. Only ELF files are stripped (bin/ also holds scripts) and any strip
# failure fails the build
RUN apt-get update && apt-get install -y --no-install-recommends binutils \
    && find /usr/lib/postgresql/${PREV_PG_MAJOR} -type f \( -name '*.so*' -o -perm -u+x \) -exec sh -c \
        'for f; do if readelf -h "$f" >/dev/null 2>&1; then strip --strip-unneeded "$f" || exit 1; fi; done' sh {} + \
    && rm -rf /usr/share/postgresql/${PREV_PG_MAJOR}/man \
              /usr/share/postgresql/${PREV_PG_MAJOR}/doc \
              /usr/share/postgresql/${PREV_PG_MAJOR}/contrib

# Stage 2: Prepare the main image with UID/GID changes and cleanup
FROM timescale/timescaledb-ha:pg${PG_MAJOR}-ts${TIMESCALE_VERSION} AS build

USER root

ARG PREV_PG_MAJOR

# Copy PG ${PREV_PG_MAJOR} bin and lib directories for pg_upgrade
COPY --from=pg-all /usr/lib/postgresql/${PREV_PG_MAJOR}/bin /usr/lib/postgresql/${PREV_PG_MAJOR}/bin
COPY --from=pg-all /usr/lib/postgresql/${PREV_PG_MAJOR}/lib /usr/lib/postgresql/${PREV_PG_MAJOR}/lib
# Copy share files including extensions (needed for TimescaleDB upgrade on old PG before pg_upgrade)
COPY --from=pg-all /usr/share/postgresql/${PREV_PG_MAJOR} /usr/share/postgresql/${PREV_PG_MAJOR}

# Copy entrypoint scripts
COPY or-entrypoint.sh /

# Install binutils, fix UID/GID, setup directories, strip binaries, and cleanup - all in one layer
RUN apt-get update && apt-get install -y --no-install-recommends binutils \
    # Give postgres user the same UID and GID as the old alpine postgres image. usermod only re-owns the home
    # directory, so re-own everything else still owned by the base image's postgres UID/GID (1000)
    && usermod -u 70 postgres \
    && groupmod -g 70 postgres \
    && find / -xdev -group 1000 -exec chgrp -h postgres {} + \
    && find / -xdev -user 1000 -exec chown -h postgres {} + \
    # Set PGDATA to the same location as our old alpine image
    && mkdir -p /var/lib/postgresql \
    && mv /home/postgres/pgdata/* /var/lib/postgresql/ \
    && chown -R postgres:postgres /var/lib/postgresql \
    # Make scripts executable
    && chmod +x /or-entrypoint.sh \
    # Strip debug symbols from PostgreSQL ELF binaries and libraries (see stage 1); PG ${PREV_PG_MAJOR} was already
    # stripped. The unstripped originals remain in the base image's layers, which is why stage 3 flattens the image
    && find /usr/lib/postgresql -type f \( -name '*.so*' -o -perm -u+x \) -exec sh -c \
        'for f; do if readelf -h "$f" >/dev/null 2>&1; then strip --strip-unneeded "$f" || exit 1; fi; done' sh {} + \
    # Remove binutils and clean up
    && apt-get purge -y binutils \
    && apt-get autoremove -y --purge \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
              /var/cache/apt/* \
              /var/log/* \
              /usr/share/doc/* \
              /usr/share/man/* \
              /usr/share/info/* \
              /usr/share/lintian/* \
              /usr/share/locale/* \
              /tmp/* \
              /var/tmp/* \
              /usr/lib/debug \
              /root/.cache \
              /home/postgres/.cache \
              /usr/local/lib/pgai \
              /usr/share/postgresql/*/man \
              /usr/share/postgresql/*/doc \
    # Remove base image tooling this image does not use (previously removed by slim toolkit): Patroni, barman, AWS
    # CLI and Kubernetes client Python packages, the Prometheus exporters, yq, and debuggers. The Python standard
    # library, Perl and libgdal are kept as plpython3u, plperl, the /usr/bin PostgreSQL wrappers and PostGIS raster
    # need them. The scripts in /usr/bin for the removed Python packages are removed too so none are left broken
    && rm -rf /usr/lib/python3/dist-packages \
              /usr/local/lib/python3.10 \
              /usr/bin/aws* \
              /usr/bin/chardet* \
              /usr/bin/patroni* \
              /usr/bin/pg_activity \
              /usr/bin/pgxn* \
              /usr/bin/pip* \
              /usr/bin/py3rsa-* \
              /usr/bin/pygmentize \
              /usr/bin/pystache3 \
              /usr/bin/rst* \
              /usr/bin/syncobj_admin \
              /usr/bin/wsdump \
              /usr/local/bin/barman* \
              /usr/local/bin/cffi-gen-src \
              /usr/local/bin/normalizer \
              /usr/local/bin/pgbouncer_exporter \
              /usr/local/bin/yq \
              /usr/bin/pgbackrest_exporter \
              /usr/bin/gdb \
              /usr/share/gdb \
              /usr/bin/strace

# Stage 3: Flatten into a single layer. Files deleted or rewritten in stage 2 (stripped debug info, removed packages
# and docs) would otherwise still be shipped in the base image's lower layers. Nothing from the base image's config is
# inherited, so everything the image needs (ENV including PATH, USER, WORKDIR, ENTRYPOINT, etc.) is declared below;
# the base image's com.timescaledb.* labels are not carried over
FROM scratch AS final
LABEL maintainer="support@openremote.io"

COPY --from=build / /

ARG PG_MAJOR
ARG PREV_PG_MAJOR

# Increment this to indicate that a re-index should be carried out on first startup with existing data; REINDEX can still be overidden
# with OR_DISABLE_REINDEX=true
ARG OR_REINDEX_COUNTER=1

# This is important otherwise connections will prevent a graceful shutdown
STOPSIGNAL SIGINT

#ENTRYPOINT ["/bin/sh", "-c", "/or-entrypoint.sh postgres -c max_connections=${POSTGRES_MAX_CONNECTIONS}"]
ENTRYPOINT ["/or-entrypoint.sh"]

# Use exec form of CMD with exec call so kill signals are correctly forwarded whilst allowing variable expansion
# see: https://github.com/moby/moby/issues/5509#issuecomment-890126570
CMD ["postgres"]

ENV PGROOT=/var/lib/postgresql \
    PGDATA=/var/lib/postgresql/data \
    PGLOG=/var/lib/postgresql/pg_log \
    PGSOCKET=/var/lib/postgresql \
    BACKUPROOT=/var/lib/postgresql/backup \
    PGBACKREST_CONFIG=/var/lib/postgresql/backup/pgbackrest.conf \
    PGBACKREST_STANZA=poddb \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LC_ALL=C.UTF-8 \
    LANG=C.UTF-8 \
    # When having an interactive psql session, it is useful if the PAGER is disable
    PAGER="" \
    # OR ENV DEFAULTS; override at runtime with -e or the compose environment
    TZ=Europe/Amsterdam \
    PGTZ=Europe/Amsterdam \
    POSTGRES_DB=openremote \
    POSTGRES_USER=postgres \
    POSTGRES_PASSWORD=postgres \
    PG_MAJOR=$PG_MAJOR \
    OR_REINDEX_COUNTER=${OR_REINDEX_COUNTER} \
    OR_DISABLE_REINDEX=false \
    POSTGRES_MAX_CONNECTIONS=50 \
    POSTGRES_IDLE_IN_TRANSACTION_SESSION_TIMEOUT=10min \
    OR_DISABLE_AUTO_UPGRADE=false \
    # Memory settings; "auto" sizes them from the container memory limit (shared_buffers 25%, effective_cache_size 75%,
    # maintenance_work_mem 1/12, work_mem 25% shared by max_connections), or uses values sized for a ~768 MB limit
    # when the container has none. Set a value with a unit (e.g. 1GB) to fix it, or an empty value to use
    # postgresql.conf instead
    POSTGRES_SHARED_BUFFERS=auto \
    POSTGRES_EFFECTIVE_CACHE_SIZE=auto \
    POSTGRES_MAINTENANCE_WORK_MEM=auto \
    POSTGRES_WORK_MEM=auto \
    # WAL and checkpoints; the first change to a page after each checkpoint writes the whole 8 kB page to WAL (a full
    # page image), so less frequent checkpoints and compressing those images greatly reduce WAL volume and disk writes.
    # The cost is longer crash recovery (up to checkpoint_timeout of WAL to replay); raise max_wal_size if checkpoints
    # are being requested (pg_stat_checkpointer.num_requested) rather than timed
    POSTGRES_WAL_COMPRESSION=lz4 \
    POSTGRES_CHECKPOINT_TIMEOUT=15min \
    POSTGRES_MAX_WAL_SIZE=1GB \
    # TimescaleDB telemetry reporting; the policy_telemetry job fails (and counts as a background job failure) on
    # instances without internet access
    POSTGRES_TIMESCALEDB_TELEMETRY_LEVEL=off \
    # Diagnostics logging; set POSTGRES_LOG_MIN_DURATION_STATEMENT=-1 to disable slow statement and plan logging.
    # The prefix has no timestamp as Docker timestamps every log line
    POSTGRES_LOG_LINE_PREFIX="[%p] [%h] " \
    POSTGRES_LOG_MIN_DURATION_STATEMENT=5s \
    POSTGRES_LOG_LOCK_WAITS=on \
    POSTGRES_LOG_TEMP_FILES=10MB \
    # Checkpoint logging is on by default since PostgreSQL 15 and logs two lines every checkpoint_timeout
    POSTGRES_LOG_CHECKPOINTS=off

WORKDIR /var/lib/postgresql
VOLUME /var/lib/postgresql/data
EXPOSE 5432 8008 8081
USER postgres

HEALTHCHECK --interval=3s --timeout=3s --start-period=2s --retries=30 CMD pg_isready
