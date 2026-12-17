#!/usr/bin/env bash

# ==============================================================================
# OpenRemote PostgreSQL & TimescaleDB Auto-Upgrade Wrapper
# ==============================================================================
# This script wraps the official PostgreSQL entrypoint to safely and automatically 
# handle major version upgrades for both PostgreSQL and the TimescaleDB extension.
#
# Upgrade Sequence:
# 1. PRE-FLIGHT: Upgrades TimescaleDB extension on the existing (old) PG version.
# 2. PG UPGRADE: Migrates database files to the new major PG version using 
#    pg_upgrade (uses --link for instantaneous, in-place upgrades).
# 3. POST-FLIGHT: Upgrades TimescaleDB extension on the new PG version.
# 4. HANDOFF: Passes control back to the official docker-entrypoint.sh to start.
#
# NOTE: Automated REINDEX logic has been removed from this script to prevent 
# unexpected downtime. Monitor the `pg_collation_actual_version()` or use 
# Prometheus/Grafana to detect collation library changes, and handle rebuilds 
# online using REINDEX INDEX CONCURRENTLY.
# ==============================================================================

# THIS FILE IS FOR MIGRATION OF EXISTING DB TO TIMESCALEDB IMAGE AS TIMESCALE INIT SCRIPTS AREN'T RUN WHEN DB
# ALREADY EXISTS; IT ALSO AUTOMATICALLY HANDLES UPGRADING OF DATABASE DURING MAJOR VERSION CHANGES
# BASED ON: https://github.com/pgautoupgrade/docker-pgautoupgrade

source /docker-entrypoint.sh
docker_setup_env

# ------------------------------------------------------------------------------
# Server settings from POSTGRES_* environment variables (defaults are in the Dockerfile). Memory settings set to
# "auto" are sized from the container memory limit. Setting a variable to an empty value or -1 leaves the setting
# to postgresql.conf / ALTER SYSTEM instead.
# ------------------------------------------------------------------------------

# Prints the container memory limit in MB, or nothing when the container has no memory limit
container_memory_limit_mb() {
  local limit=""
  if [ -r /sys/fs/cgroup/memory.max ]; then
    # cgroup v2 ("max" when there is no limit)
    limit=$(cat /sys/fs/cgroup/memory.max)
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    # cgroup v1 (a value close to the maximum 64-bit integer when there is no limit)
    limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  [[ "$limit" =~ ^[0-9]+$ ]] || return 0
  local host_mb=$(( $(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 1024 ))
  # A limit at or above the host memory is no limit
  if (( limit / 1048576 < host_mb )); then
    echo $(( limit / 1048576 ))
  fi
}

# Size memory settings left at "auto" from the container memory limit: shared_buffers 25%, effective_cache_size 75%,
# maintenance_work_mem 1/12 (64 MB to 2 GB) and work_mem 25% shared by max_connections (at least 4 MB)
OR_MEMORY_LIMIT_MB=$(container_memory_limit_mb)
if [ -n "$OR_MEMORY_LIMIT_MB" ]; then
  echo "Sizing memory settings set to 'auto' for a container memory limit of ${OR_MEMORY_LIMIT_MB}MB"
  OR_CONNECTIONS=100 # PostgreSQL default when max_connections is not set
  if [[ "$POSTGRES_MAX_CONNECTIONS" =~ ^[0-9]+$ ]] && [ "$POSTGRES_MAX_CONNECTIONS" -gt 0 ]; then
    OR_CONNECTIONS=$POSTGRES_MAX_CONNECTIONS
  fi
  [ "$POSTGRES_SHARED_BUFFERS" = "auto" ] && POSTGRES_SHARED_BUFFERS="$(( OR_MEMORY_LIMIT_MB / 4 ))MB"
  [ "$POSTGRES_EFFECTIVE_CACHE_SIZE" = "auto" ] && POSTGRES_EFFECTIVE_CACHE_SIZE="$(( OR_MEMORY_LIMIT_MB * 3 / 4 ))MB"
  [ "$POSTGRES_MAINTENANCE_WORK_MEM" = "auto" ] && POSTGRES_MAINTENANCE_WORK_MEM="$(( m = OR_MEMORY_LIMIT_MB / 12, m < 64 ? 64 : (m > 2048 ? 2048 : m) ))MB"
  [ "$POSTGRES_WORK_MEM" = "auto" ] && POSTGRES_WORK_MEM="$(( w = OR_MEMORY_LIMIT_MB / 4 / OR_CONNECTIONS, w < 4 ? 4 : w ))MB"
fi

# Without a container memory limit use fixed values sized for a ~768 MB limit, as the host is shared with other services
[ "$POSTGRES_SHARED_BUFFERS" = "auto" ] && POSTGRES_SHARED_BUFFERS=192MB
[ "$POSTGRES_EFFECTIVE_CACHE_SIZE" = "auto" ] && POSTGRES_EFFECTIVE_CACHE_SIZE=576MB
[ "$POSTGRES_MAINTENANCE_WORK_MEM" = "auto" ] && POSTGRES_MAINTENANCE_WORK_MEM=64MB
[ "$POSTGRES_WORK_MEM" = "auto" ] && POSTGRES_WORK_MEM=4MB
echo "Memory settings: shared_buffers=${POSTGRES_SHARED_BUFFERS}, effective_cache_size=${POSTGRES_EFFECTIVE_CACHE_SIZE}, maintenance_work_mem=${POSTGRES_MAINTENANCE_WORK_MEM}, work_mem=${POSTGRES_WORK_MEM}"

OR_ARGS=()

# Adds "-c name=value" unless value is empty or -1
add_setting() {
  case "$2" in ""|-1) return ;; esac
  OR_ARGS+=(-c "$1=$2")
}

# max_connections of 0 or less is not valid, so treat it as disabled too
if [[ "$POSTGRES_MAX_CONNECTIONS" =~ ^[0-9]+$ ]] && [ "$POSTGRES_MAX_CONNECTIONS" -gt 0 ]; then
  add_setting max_connections "$POSTGRES_MAX_CONNECTIONS"
fi

# Terminate sessions left idle in a transaction for longer than this, as they prevent autovacuum removing dead rows
# (0 disables the timeout)
add_setting idle_in_transaction_session_timeout "$POSTGRES_IDLE_IN_TRANSACTION_SESSION_TIMEOUT"

# Memory
add_setting shared_buffers       "$POSTGRES_SHARED_BUFFERS"
add_setting effective_cache_size "$POSTGRES_EFFECTIVE_CACHE_SIZE"
add_setting maintenance_work_mem "$POSTGRES_MAINTENANCE_WORK_MEM"
add_setting work_mem             "$POSTGRES_WORK_MEM"

# WAL and checkpoints (fewer, compressed full page images)
add_setting wal_compression    "$POSTGRES_WAL_COMPRESSION"
add_setting checkpoint_timeout "$POSTGRES_CHECKPOINT_TIMEOUT"
add_setting max_wal_size       "$POSTGRES_MAX_WAL_SIZE"

# TimescaleDB telemetry (off avoids policy_telemetry job failures on instances without internet access)
add_setting timescaledb.telemetry_level "$POSTGRES_TIMESCALEDB_TELEMETRY_LEVEL"

# Diagnostics logging
add_setting log_line_prefix            "$POSTGRES_LOG_LINE_PREFIX"
add_setting log_min_duration_statement "$POSTGRES_LOG_MIN_DURATION_STATEMENT"
add_setting log_lock_waits             "$POSTGRES_LOG_LOCK_WAITS"
add_setting log_temp_files             "$POSTGRES_LOG_TEMP_FILES"
add_setting log_checkpoints            "$POSTGRES_LOG_CHECKPOINTS"
# Also log the plan (no ANALYZE, so no overhead on fast queries) of statements logged as slow
if [ -n "$POSTGRES_LOG_MIN_DURATION_STATEMENT" ] && [ "$POSTGRES_LOG_MIN_DURATION_STATEMENT" != "-1" ]; then
  add_setting session_preload_libraries   "auto_explain"
  add_setting auto_explain.log_min_duration "$POSTGRES_LOG_MIN_DURATION_STATEMENT"
fi

# Insert the settings straight after "postgres" so any -c arguments given in the container command come later and win
if [ "$1" = "postgres" ]; then
  shift
  set -- postgres "${OR_ARGS[@]}" "$@"
elif [ "${1:0:1}" = "-" ]; then
  # Flags only; docker-entrypoint.sh prepends "postgres"
  set -- "${OR_ARGS[@]}" "$@"
fi

wait_for_ready() {
  # Wait for connectivity first
  until pg_isready -q; do
    sleep 1
  done
  
  # Execute a query to test DB is healthy
  if ! psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "postgres" -c "SELECT * FROM pg_extension;" > /dev/null 2>&1; then
      echo "ERROR: Database is running but system catalogs or extensions are inaccessible."
      return 1
  fi
}


echo "---------------------------------------------------------------------------------------------------------------------"
echo "STARTING..."
echo "---------------------------------------------------------------------------------------------------------------------"

# Check for presence of old/new directories, indicating a failed previous autoupgrade
echo "Checking for left over artifacts from a failed previous autoupgrade..."
OLD="${PGDATA}/old"
NEW="${PGDATA}/new"
if [ -d "${OLD}" ]; then
  echo "ERROR: Left over OLD directory found.  Aborting."
  exit 10
fi
if [ -d "${NEW}" ]; then
  echo "ERROR: Left over NEW directory found.  Aborting."
  exit 11
fi
echo "No artifacts found from a failed previous autoupgrade"

if [ -n "$DATABASE_ALREADY_EXISTS" ]; then

  echo "Performing checks on existing database..."

  # Make sure timescaledb library is set to preload (won't work otherwise)
  echo "Existing postgresql.conf found checking for shared_preload_libraries = 'timescaledb'..."

  # Check if timescaledb is already in the config (anywhere in the line)
  if grep -q "^shared_preload_libraries.*timescaledb" "$PGDATA/postgresql.conf"; then
      echo "TimescaleDB library already present in shared_preload_libraries"
  else
      echo "Adding timescaledb to shared_preload_libraries..."
      echo "shared_preload_libraries = 'timescaledb'" >> "$PGDATA/postgresql.conf"
      echo "timescaledb.telemetry_level=off" >> "$PGDATA/postgresql.conf"
  fi

  ########################################################################################
  # Do upgrade checks - Adapted from https://github.com/pgautoupgrade/docker-pgautoupgrade
  # IMPORTANT: TimescaleDB must be upgraded BEFORE PostgreSQL upgrade
  # See: https://docs.tigerdata.com/self-hosted/latest/upgrades/major-upgrade/
  ########################################################################################

  # Get the version of the PostgreSQL data files
  DB_VERSION=$PG_MAJOR
  if [ -s "${PGDATA}/PG_VERSION" ]; then
    DB_VERSION=$(cat "${PGDATA}/PG_VERSION")
  fi
  echo "Detected current major DB version is $DB_VERSION"
	
	if [ "$DB_VERSION" != "$PG_MAJOR" ]; then
      echo "DB migration required to version $PG_MAJOR"
    else
      echo "DB version matches required $PG_MAJOR"
	fi

    # Get the current version of the timescaleDB extension
    TS_VERSION=""
    if [ -s "${PGDATA}/OR_TS_VERSION" ]; then
       TS_VERSION=$(cat "${PGDATA}/OR_TS_VERSION")
    fi

    if [ "$DB_VERSION" != "$PG_MAJOR" ] && [ "$OR_DISABLE_AUTO_UPGRADE" == "true" ]; then
      echo "ERROR: Database major version has changed but OR_DISABLE_AUTO_UPGRADE=true so aborting!"
	  exit 12
    fi

    # Check if the old DB version is supported for upgrade
    if [ "$DB_VERSION" != "$PG_MAJOR" ]; then
	    if [ ! -d "/usr/lib/postgresql/$DB_VERSION" ]; then
        echo "********************************************************************************"
        echo "ERROR: Database version ${DB_VERSION} is not supported for automatic upgrade!"
        echo "This image only supports these versions:"
		    ls /usr/lib/postgresql
        echo ""
        echo "Options:"
        echo "  1. Use an intermediate image version that supports upgrading from ${DB_VERSION}"
        echo "  2. Manually upgrade the database (see documentation below)"
        echo ""
        echo "Documentation:"
        echo "  - OpenRemote PostgreSQL upgrade guide: https://github.com/openremote/postgresql#upgrading"
        echo "  - PostgreSQL pg_upgrade: https://www.postgresql.org/docs/current/pgupgrade.html"
        echo "  - TimescaleDB upgrade guide: https://docs.timescale.com/self-hosted/latest/upgrades/"
        echo "********************************************************************************"
        exit 12
      fi
    fi

    # STEP 1: Upgrade TimescaleDB on existing PostgreSQL version (if needed)
    # This must happen BEFORE and AFTER pg_upgrade to ensure both are on the latest versions for each PG version
    echo "---------------------------------------------------------------------------------------------------------------------"
    echo "STEP 1: Looking for Timescale DB latest extension version for current PG $DB_VERSION"
    echo "---------------------------------------------------------------------------------------------------------------------"
    LATEST_TS_VERSION=$(ls -1 /usr/lib/postgresql/$DB_VERSION/lib/timescaledb-*.so 2>/dev/null | sed -n 's/.*timescaledb-\([0-9.]*\)\.so/\1/p' | sort -V | tail -n 1)

    if [ -z "$LATEST_TS_VERSION" ]; then
	  echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 1 Error: Cannot determine latest version of TimescaleDB"
      echo "---------------------------------------------------------------------------------------------------------------------"
    else    
      if [ "$LATEST_TS_VERSION" == "$TS_VERSION" ]; then
	    echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 1 Complete: TimescaleDB already on latest version $TS_VERSION"
      echo "---------------------------------------------------------------------------------------------------------------------"
	  else
      if [ "$OR_DISABLE_AUTO_UPGRADE" == "true" ]; then
	      echo "---------------------------------------------------------------------------------------------------------------------"
          echo "STEP 1 Warning: A newer TimescaleDB version $LATEST_TS_VERSION is available but auto upgrade is disabled"
          echo "---------------------------------------------------------------------------------------------------------------------"
        else
          echo "Upgrading Timescale DB to version $LATEST_TS_VERSION..."
          
          # Don't automatically abort on non-0 exit status, just in case timescaledb extension isn't installed
          set +e
          
          # Start temporary server
          echo "Starting temporary PostgreSQL ${DB_VERSION} server..."
          
          # Temporarily update PATH to use old PostgreSQL version
          OLD_PATH=$PATH
          export PATH="/usr/lib/postgresql/${DB_VERSION}/bin:$PATH"
          
          docker_temp_server_start "$@"
		      
          wait_for_ready
          
          RESULT=$?

          if [ "$RESULT" -eq 1 ]; then
            echo "ERROR: Failed to start temp server cannot continue"
            docker_temp_server_stop
            exit 1
          fi
          
          echo "Started temporary server"
          
          INSTALLED_TS_VERSION="$LATEST_TS_VERSION"
          # Upgrade TimescaleDB in ALL databases that have it installed
          # This is critical because template1, postgres, and user databases may all have TimescaleDB
          # We must include template databases because template1 often has TimescaleDB installed
          echo "Finding all databases with TimescaleDB extension..."
          DATABASES=$(docker_process_sql -X -t -c "SELECT datname FROM pg_database WHERE datallowconn;" | grep -v "^$")
          
          for DB in $DATABASES; do
            echo "Checking database: $DB"
            HAS_TS=$(docker_process_sql -X -d "$DB" -c "SELECT 1 FROM pg_extension WHERE extname='timescaledb';" | grep -v "^$" | wc -l)
            
            if [ "$HAS_TS" -gt 0 ]; then
              CURRENT_TS_VERSION=$(docker_process_sql -t -d "$DB" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" | tr -d ' ')
              echo "  Database $DB has TimescaleDB ${CURRENT_TS_VERSION}, upgrading..."
              docker_process_sql -X -d "$DB" -c "ALTER EXTENSION timescaledb UPDATE;"
              INSTALLED_TS_VERSION=$(docker_process_sql -t -d "$DB" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" | tr -d ' ')
              echo "Upgraded: ${CURRENT_TS_VERSION} -> ${INSTALLED_TS_VERSION}"
              
              # Also upgrade toolkit if present
              HAS_TOOLKIT=$(docker_process_sql -t -d "$DB" -c "SELECT 1 FROM pg_extension WHERE extname = 'timescaledb_toolkit';" | tr -d ' ')
              if [ "$HAS_TOOLKIT" -gt 0 ]; then
                echo "  Upgrading timescaledb_toolkit in $DB..."
                docker_process_sql -X -d "$DB" -c "ALTER EXTENSION timescaledb_toolkit UPDATE;"
              fi
            fi
          done
          
          echo "TimescaleDB upgrade complete in all databases"
          
          # Return error handling back to automatically aborting on non-0 exit status
          set -e
          
          echo "Stopping temporary server..."
          docker_temp_server_stop
          
          # Restore PATH
          export PATH=$OLD_PATH
          
          if [ "$INSTALLED_TS_VERSION" != "$LATEST_TS_VERSION" ]; then
            echo "---------------------------------------------------------------------------------------------------------------------"
            echo "STEP 1 Warning: Unexpected TimescaleDB upgraded version is $INSTALLED_TS_VERSION but expected $LATEST_TS_VERSION"
            echo "---------------------------------------------------------------------------------------------------------------------"
          else
            echo "---------------------------------------------------------------------------------------------------------------------"
            echo "STEP 1 Complete: TimescaleDB upgraded to $INSTALLED_TS_VERSION on PostgreSQL ${DB_VERSION}"
            echo "---------------------------------------------------------------------------------------------------------------------"
            echo "$INSTALLED_TS_VERSION" > "${PGDATA}/OR_TS_VERSION"
          fi
        fi
      fi
    fi
	
    # STEP 2: Upgrade PostgreSQL if needed
    echo "---------------------------------------------------------------------------------------------------------------------"
    echo "STEP 2: Checking database major version..."
    echo "---------------------------------------------------------------------------------------------------------------------"
    if [ "$DB_VERSION" != "$PG_MAJOR" ]; then
      echo "Upgrading database from ${DB_VERSION} to ${PG_MAJOR}..."

      if [ -f "${PGDATA}/postmaster.pid" ]; then
        echo "---------------------------------------------------------------------------------------------------------------------"
		    echo "ERROR!"
        echo "Looks like the server did not previously shutdown properly which will prevent pg_upgrade from working"
        echo "try stopping the whole stack, bringing only the postgresql container up and then stopping it again"
        echo "---------------------------------------------------------------------------------------------------------------------"
        exit 1
      fi

      # Don't automatically abort on non-0 exit status, as that messes with these upcoming mv commands
      set +e

      # Move the PostgreSQL data files into a subdirectory of the mount point
      echo "Creating OLD temporary directory ${OLD}..."
      mkdir "${OLD}"
      if [ ! -d "${OLD}" ]; then
        echo "ERROR: Creation of temporary directory '${OLD}' failed.  Aborting completely"
        exit 7
      fi
      echo "Creating OLD temporary directory is complete"
      echo "Moving existing data files into OLD temporary directory..."
      mv -v "${PGDATA}"/* "${OLD}"
      echo "Moving existing data files into OLD temporary directory is complete"
      echo "Creating NEW temporary directory ${NEW}..."
      mkdir "${NEW}"
      if [ ! -d "${NEW}" ]; then
        echo "ERROR: Creation of temporary directory '${NEW}' failed. Aborting completely"
        # With a failure at this point we should be able to move the old data back
        # to its original location
        mv -v "${OLD}"/* "${PGDATA}"
        exit 8
      fi
      echo "Creating NEW temporary directory is complete"

      echo "Changing permissions of temporary directories to 0700..."
      chmod 0700 "${OLD}" "${NEW}"
      echo "Changing permissions of temporary directories is complete"

      # Return the error handling back to automatically aborting on non-0 exit status
      set -e

      # If no initdb arguments were passed to us from the environment, then work out something valid ourselves
      if [ "x${POSTGRES_INITDB_ARGS}" != "x" ]; then
         echo "Using initdb arguments passed in from the environment: ${POSTGRES_INITDB_ARGS}"
      else
         echo "Remove postmaster.pid file from PG data directory..."
         rm -f "${OLD}"/postmaster.pid

         echo "Determining our own initdb arguments..."
         COLLATE=unset
         CTYPE=unset
         ENCODING=unset
         COLLATE=$(echo 'SHOW LC_COLLATE' | "/usr/lib/postgresql/${DB_VERSION}/bin/postgres" --single -D "${OLD}" "${POSTGRES_DB}" | grep 'lc_collate = "' | cut -d '"' -f 2)
         CTYPE=$(echo 'SHOW LC_CTYPE' | "/usr/lib/postgresql/${DB_VERSION}/bin/postgres" --single -D "${OLD}" "${POSTGRES_DB}" | grep 'lc_ctype = "' | cut -d '"' -f 2)
         ENCODING=$(echo 'SHOW SERVER_ENCODING' | "/usr/lib/postgresql/${DB_VERSION}/bin/postgres" --single -D "${OLD}" "${POSTGRES_DB}" | grep 'server_encoding = "' | cut -d '"' -f 2)
         POSTGRES_INITDB_ARGS="--locale=${COLLATE} --lc-collate=${COLLATE} --lc-ctype=${CTYPE} --encoding=${ENCODING}"
         echo "The initdb arguments we determined are: ${POSTGRES_INITDB_ARGS}"
      fi

      # Initialise the new PostgreSQL database directory
      echo "Old database using collation settings: '${POSTGRES_INITDB_ARGS}'.  Initialising new database with those settings too..."
      initdb --username="${POSTGRES_USER}" ${POSTGRES_INITDB_ARGS} ${PGDATA}/new/
      echo "New database initialisation complete"

      # Change into the PostgreSQL database directory, to avoid a pg_upgrade error about write permissions
      cd "${PGDATA}"

      # Run the pg_upgrade command itself
      echo "Running pg_upgrade command, from $(pwd)..."
      # Specify socket directories for both old and new clusters
      # Use --check first to see what issues exist
      echo "Running pg_upgrade --check first..."
      pg_upgrade --check \
        -b /usr/lib/postgresql/${DB_VERSION}/bin \
        -B /usr/lib/postgresql/${PG_MAJOR}/bin \
        -d $OLD \
        -D $NEW \
        -o "-c unix_socket_directories='${PGSOCKET}'" \
        -O "-c unix_socket_directories='${PGSOCKET}'" || true
      
      echo "Running actual pg_upgrade with --link..."
      pg_upgrade --link \
        -b /usr/lib/postgresql/${DB_VERSION}/bin \
        -B /usr/lib/postgresql/${PG_MAJOR}/bin \
        -d $OLD \
        -D $NEW \
        -o "-c unix_socket_directories='${PGSOCKET}'" \
        -O "-c unix_socket_directories='${PGSOCKET}'"
      echo "Running pg_upgrade command is complete"

      # Move the new database files into place
      echo "Moving the upgraded database files to the active directory..."
      mv -v "${NEW}"/* "${PGDATA}"
      echo "Moving the upgraded database files is complete"

      # Re-use the pg_hba.conf and pg_ident.conf from the old data directory
      echo "Copying the old pg_hba and pg_ident configuration files across..."
      cp -f "${OLD}/pg_hba.conf" "${OLD}/pg_ident.conf" "${PGDATA}"
      echo "Copying the old pg_hba and pg_ident configuration files is complete"

      # Copy TS version file
      echo "Copying TS version file across"
      cp -f "${OLD}/OR_TS_VERSION" "${PGDATA}" || true
      echo "Copying TS version file is complete"
      
      # Remove the left over database files
      echo "Removing left over database files..."
      # Ensure we are actually in the right place and New Data exists before deleting Old
      if [ -d "${PGDATA}/base" ]; then
          rm -rf "${OLD}" "${NEW}" delete_old_cluster.sh
      else
          echo "ERROR: Data directory appears empty. Refusing to delete backup ${OLD}"
          exit 1
      fi
      echo "Removing left over database files is complete"

      echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 2 Complete: Database upgraded from ${DB_VERSION} to ${PG_MAJOR}"
      echo "---------------------------------------------------------------------------------------------------------------------"
	else
      echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 2 Complete: Database already on correct version"
      echo "---------------------------------------------------------------------------------------------------------------------"
    fi



	# STEP 3: Upgrade TimescaleDB in the new postgreSQL version
    # If we just did a PostgreSQL upgrade, we MUST upgrade TimescaleDB on the new cluster
    # pg_upgrade copies extension metadata but doesn't upgrade extensions
    # STEP 1 upgraded TS on the OLD cluster, but pg_upgrade created a NEW cluster
	echo "---------------------------------------------------------------------------------------------------------------------"
    echo "STEP 3: Running Timescale DB upgrade on upgraded DB if required..."
    echo "---------------------------------------------------------------------------------------------------------------------"
    if [ "$DB_VERSION" != "$PG_MAJOR" ]; then
      echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 3: Running Timescale DB upgrade for PG $PG_MAJOR"
      echo "---------------------------------------------------------------------------------------------------------------------"

      # Don't automatically abort on non-0 exit status, just in case timescaledb extension isn't installed
      set +e    
  
      # Start temporary server
      docker_temp_server_start "$@"
		  
      wait_for_ready
      
      RESULT=$?
    
      if [ "$RESULT" -eq 1 ]; then
        echo "ERROR: Failed to start temp server cannot continue"
        docker_temp_server_stop
        exit 1
      fi

  	  echo "Started temporary server"

      LATEST_TS_VERSION=$(ls -1 /usr/lib/postgresql/$PG_MAJOR/lib/timescaledb-*.so 2>/dev/null | sed -n 's/.*timescaledb-\([0-9.]*\)\.so/\1/p' | sort -V | tail -n 1)
      # Upgrade TimescaleDB in ALL databases that have it installed
      # This is critical because template1, postgres, and user databases may all have TimescaleDB
      # We must include template databases because template1 often has TimescaleDB installed
      echo "Finding all databases with TimescaleDB extension..."
      DATABASES=$(docker_process_sql -X -t -c "SELECT datname FROM pg_database WHERE datallowconn;" | grep -v "^$")
      
      for DB in $DATABASES; do
        echo "Checking database: $DB"
        HAS_TS=$(docker_process_sql -X -d "$DB" -c "SELECT 1 FROM pg_extension WHERE extname='timescaledb';" | grep -v "^$" | wc -l)
        
        if [ "$HAS_TS" -gt 0 ]; then
          CURRENT_TS_VERSION=$(docker_process_sql -t -d "$DB" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" | tr -d ' ')
          echo "Database $DB has TimescaleDB ${CURRENT_TS_VERSION}, upgrading..."
          docker_process_sql -X -d "$DB" -c "ALTER EXTENSION timescaledb UPDATE;"
          INSTALLED_TS_VERSION=$(docker_process_sql -t -d "$DB" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" | tr -d ' ')
          echo "Upgraded: ${CURRENT_TS_VERSION} -> ${INSTALLED_TS_VERSION}"
          
          # Also upgrade toolkit if present
          HAS_TOOLKIT=$(docker_process_sql -t -d "$DB" -c "SELECT 1 FROM pg_extension WHERE extname = 'timescaledb_toolkit';" | tr -d ' ')
          if [ "$HAS_TOOLKIT" -gt 0 ]; then
            echo "Upgrading timescaledb_toolkit in $DB..."
            docker_process_sql -X -d "$DB" -c "ALTER EXTENSION timescaledb_toolkit UPDATE;"
          fi
        fi
      done

      # Return error handling back to automatically aborting on non-0 exit status
      set -e

      echo "Stopping temporary server..."      
      docker_temp_server_stop
      
      if [ -z "$INSTALLED_TS_VERSION" ]; then
        echo "---------------------------------------------------------------------------------------------------------------------"
        echo "STEP 3 Error: Cannot determine latest installed version of TimescaleDB"
        echo "---------------------------------------------------------------------------------------------------------------------"
      else
        echo "---------------------------------------------------------------------------------------------------------------------"
        echo "STEP 3 Complete: TimescaleDB upgraded to $INSTALLED_TS_VERSION on database version ${PG_MAJOR}"
        echo "---------------------------------------------------------------------------------------------------------------------"
        echo "$INSTALLED_TS_VERSION" > "${PGDATA}/OR_TS_VERSION"
      fi
	else
      echo "---------------------------------------------------------------------------------------------------------------------"
      echo "STEP 3 Complete: Not required"
      echo "---------------------------------------------------------------------------------------------------------------------"
    fi
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
