#!/usr/bin/env bash

# Environment variables passed from Pod env are as follows:
#
#   GROUP_NAME          = a uuid treated as the name of the replication group
#   DB_NAME             = name of the database CR
#   BASE_NAME           = name of the StatefulSet (same as the name of CRD)
#   GOV_SVC             = the name of the governing service
#   POD_NAMESPACE       = the Pods' namespace
#   MYSQL_ROOT_USERNAME = root user name
#   MYSQL_ROOT_PASSWORD = root password
#   HOST_ADDRESS        = Address used to communicate among the peers. This can be fully qualified host name or IPv4 or IPv6
#   HOST_ADDRESS_TYPE   = Address type of HOST_ADDRESS (one of DNS, IPV4, IPv6)
#   POD_IP              = IP address used to create whitelist CIDR. For HOST_ADDRESS_TYPE=DNS, it will be status.PodIP.
#   POD_IP_TYPE         = Address type of POD_IP (one of IPV4, IPv6)
#   PRIMARY_TYPE        = defines single/multi primary
#
# DC-DR (cross data center disaster recovery) variables, all optional:
#   SERVER_ID_OFFSET    = added to the ordinal based server_id so that the PetSets of two data centers never collide
#   DCDR_ENABLED        = "true" to create the cross-DC channel user
#   DCDR_USER           = name of the channel user (default dcdr)
#   DCDR_PASSWORD       = password of the channel user
#   DCDR_SEED_HOST      = Service of the ACTIVE data center's primary, the donor for the first seed of a passive DC

env | sort | grep "POD\|HOST\|NAME"
echo "running">/scripts/setup.txt

# How long a joining member waits for a busy donor before giving up on it.
#
# MySQL serves only one clone per donor, so members seeded at the same time queue
# here and each one waits for however long the clones ahead of it take. That is a
# function of the database size, the disk and the replica count — none of which
# this script can know — so there is deliberately NO default ceiling: a wall-clock
# limit sized for one database silently abandons the clone on a larger one, which
# is the failure this retry exists to prevent.
#
# The bound belongs to the operation, not to this loop: MySQLOpsRequest
# spec.timeout already fails the request if it takes too long. Set
# CLONE_BUSY_MAX_WAIT to a number of seconds only if you specifically want a
# per-donor cap; 0 (the default) waits as long as the donor stays busy.
clone_busy_retry_interval=${CLONE_BUSY_RETRY_INTERVAL:-15}
clone_busy_max_wait=${CLONE_BUSY_MAX_WAIT:-0}

# How often the progress of a running clone is written to the pod log.
clone_progress_interval=${CLONE_PROGRESS_INTERVAL:-15}
RECOVERY_DONE_FILE="/tmp/recovery.done"
if [[ "$PITR_RESTORE" == "true" ]]; then
    while true; do
      sleep 2
      echo "Point In Time Recovery In Progress. Waiting for $RECOVERY_DONE_FILE file"
      if [[ -e "$RECOVERY_DONE_FILE" ]]; then
        echo "$RECOVERY_DONE_FILE found."
        break
      fi
    done
fi

if [[ -e "$RECOVERY_DONE_FILE" ]]; then
  rm $RECOVERY_DONE_FILE
fi

args=$@
script_name=${0##*/}
NAMESPACE="$POD_NAMESPACE"
USER="$MYSQL_ROOT_USERNAME"
PASSWORD="$MYSQL_ROOT_PASSWORD"

# detect_mysql_version parses `mysqld --version` and exports MYSQL_MAJOR /
# MYSQL_MINOR / MYSQL_PATCH. Falls back to "8.4.0" if parsing fails.
detect_mysql_version() {
    local raw
    raw=$(mysqld --version 2>/dev/null | grep -oE 'Ver [0-9]+\.[0-9]+\.[0-9]+' | head -1 | awk '{print $2}')
    if [[ -z "$raw" ]]; then
        raw="8.4.0"
    fi
    MYSQL_MAJOR=${raw%%.*}
    local rest=${raw#*.}
    MYSQL_MINOR=${rest%%.*}
    MYSQL_PATCH=${rest#*.}
}

# version_ge MAJ MIN — returns 0 if detected version >= MAJ.MIN, else 1.
version_ge() {
    local want_major=$1 want_minor=$2
    if [[ "$MYSQL_MAJOR" -gt "$want_major" ]]; then return 0; fi
    if [[ "$MYSQL_MAJOR" -eq "$want_major" && "$MYSQL_MINOR" -ge "$want_minor" ]]; then return 0; fi
    return 1
}

# dcdr_enabled is true only in a DC-DR (cross data center) setup. Every DC-DR behaviour of this script is
# gated on it, so a cluster without DC-DR runs exactly as before.
dcdr_enabled() {
    [[ "${DCDR_ENABLED:-false}" == "true" ]]
}

# lift_read_only_sql is the read_only half of a temporary fence lift around user and plugin setup.
# In DC-DR it is empty: only super_read_only is lifted, read_only stays on, so only clients with SUPER
# could write in that moment (2026-12-01: a returning member was sampled with read_only=0 while it
# created the dcdr user). CREATE USER, GRANT, INSTALL PLUGIN and CHANGE REPLICATION SOURCE work for root
# with read_only on.
lift_read_only_sql() {
    [[ "${DCDR_ENABLED:-false}" == "true" ]] || echo "SET GLOBAL read_only=OFF;"
}

# reset_binlog_and_gtids_sql echoes the version-correct SQL to clear the
# binary log and reset gtid_executed. Syntax changed in 8.4: older servers
# only know `RESET MASTER`, 8.4+ needs `RESET BINARY LOGS AND GTIDS`. Use
# this everywhere the script wipes binlog / GTID state (first-boot
# bootstrap, clone prep, etc.).
reset_binlog_and_gtids_sql() {
    if version_ge 8 4; then
        echo "RESET BINARY LOGS AND GTIDS;"
    else
        echo "RESET MASTER;"
    fi
}

detect_mysql_version

function timestamp() {
    date +"%Y/%m/%d %T"
}

function log() {
    local type="$1"
    local msg="$2"
    echo "$(timestamp) [$script_name] [$type] $msg"
}

function retry {
    local retries="$1"
    shift

    local count=0
    local wait=1
    until "$@"; do
        exit="$?"
        if [ $count -lt $retries ]; then
            log "INFO" "Attempt $count/$retries. Command exited with exit_code: $exit. Retrying after $wait seconds..."
            sleep $wait
        else
            log "INFO" "Command failed in all $retries attempts with exit_code: $exit. Stopping trying any further...."
            return $exit
        fi
        count=$(($count + 1))
        retryfile="/scripts/retry-stop"
        if [ -e "$retryfile" ]; then
            return 0
        fi
    done
    return 0
}

# wait for the peer-list file created by coordinator
while [ ! -f "/scripts/peer-list" ]; do
    log "WARNING" "peer-list is not created yet"
    sleep 1
done

hosts=$(cat "/scripts/peer-list")
IFS=', ' read -r -a peers <<<"$hosts"
echo "${peers[@]}"
log "INFO" "hosts are ${peers[@]}"

report_host="$HOSTNAME.$GOV_SVC.$POD_NAMESPACE"
echo "report_host = $report_host"

# comma separated host names
export hosts=$(echo -n ${peers[*]} | sed -e "s/ /,/g")

# comma separated seed addresses of the hosts (host1:port1,host2:port2,...)
export seeds=$(echo -n ${hosts} | sed -e "s/,/:33061,/g" && echo -n ":33061")

# In a replication topology, we must specify a unique server ID for each replication server, in the range from 1 to 2^32 − 1.
# “Unique” means that each ID must be different from every other ID in use by any other source or replica in the replication topology
# https://dev.mysql.com/doc/refman/8.0/en/replication-options.html#sysvar_server_id
# SERVER_ID_OFFSET keeps the PetSets of different data centers apart (DC-DR); it is 0 otherwise.
svr_id=$(($(echo -n "${HOSTNAME}" | sed -e "s/${BASE_NAME}-//g") + 1 + ${SERVER_ID_OFFSET:-0}))
echo "server_id =  $svr_id"

localhost="127.0.0.1"
if [[ "$POD_IP_TYPE" == "IPv6" ]]; then
    localhost="::1"
fi

# Get ip_whitelist
# https://dev.mysql.com/doc/refman/5.7/en/group-replication-options.html#sysvar_group_replication_ip_whitelist
# https://dev.mysql.com/doc/refman/5.7/en/group-replication-ip-address-whitelisting.html
# Now use this IP with CIDR notation
whitelist="$MYSQL_GROUP_REPLICATION_IP_WHITELIST"
if [ -z "$whitelist" ]; then
    if [[ "$POD_IP_TYPE" == "IPv6" ]]; then
        whitelist="$POD_IP"/32
    else
        whitelist="$POD_IP"/8
    fi
fi

# the mysqld configurations have take by following
# 01. official doc: https://dev.mysql.com/doc/refman/5.7/en/group-replication-configuring-instances.html
# 02. digitalocean doc: https://www.digitalocean.com/community/tutorials/how-to-configure-mysql-group-replication-on-ubuntu-16-04
log "INFO" "Storing default mysqld config into /etc/mysql/my.cnf"
mkdir -p /etc/mysql/group-replication.conf.d/
echo "!includedir /etc/mysql/group-replication.conf.d/" >>/etc/mysql/my.cnf
mkdir -p /etc/mysql/conf.d/
echo "!includedir /etc/mysql/conf.d/" >>/etc/mysql/my.cnf
# Compose the full [mysqld] section once so the resulting group.cnf has a
# single contiguous [mysqld] block. mysqld accepts multiple [mysqld]
# sections (it merges them) but it's cleaner and easier to debug with one.
{
    echo "[mysqld]"
    echo "disabled_storage_engines=\"MyISAM,BLACKHOLE,FEDERATED,ARCHIVE,MEMORY\""

    # 8.0-only options — REMOVED in 8.4 / 9.x. mysqld aborts on unknown
    # variable if these are set against 8.4+, so gate strictly to <8.4.
    if ! version_ge 8 4; then
        # default-authentication-plugin (alias default_authentication_plugin):
        # deprecated in 8.0.27, REMOVED in 8.4.0. Forced to mysql_native_password
        # on 8.0 so legacy clients (and the operator's own mysql probes) can
        # authenticate without re-keying. On 8.4 the equivalent toggle is the
        # mysql_native_password=ON server variable, emitted further below.
        echo "default-authentication-plugin=mysql_native_password"
        # master_info_repository / relay_log_info_repository: required for GR
        # pre-8.0.23 (defaulted to FILE; GR needs TABLE). Implicit since
        # 8.0.23, removed in 8.4 — no longer settable.
        echo "master_info_repository = TABLE"
        echo "relay_log_info_repository = TABLE"
        # transaction_write_set_extraction: required by GR; default became
        # XXHASH64 in 8.0.26, removed as a settable option in 8.4.
        echo "transaction_write_set_extraction = XXHASH64"
    fi

    # log_error_suppression_list silences the "mysql_native_password is
    # deprecated" warning (MY-013360). Variable is valid on 8.0+/8.4+/9.x
    # but the warning only fires on 8.0/8.4 where the plugin still exists,
    # so emit only there to keep the config surface minimal on 9.x.
    if ! version_ge 9 0; then
        echo "log_error_suppression_list = 'MY-013360'"
    fi

    echo ""
    echo "# General replication settings"
    echo "gtid_mode = ON"
    echo "enforce_gtid_consistency = ON"
    echo "binlog_checksum = NONE"
    echo "log_bin = binlog"
    echo "loose-group_replication_bootstrap_group = OFF"
    echo "loose-group_replication_start_on_boot = OFF"
    echo "loose_group_replication_unreachable_majority_timeout = 20"
    echo "loose_group_replication_exit_state_action = OFFLINE_MODE"
    echo ""
    echo "# default tls configuration for the group"
    echo "# group_replication_recovery_use_ssl will be overwritten from DB arguments"
    echo "loose-group_replication_ssl_mode = REQUIRED"
    echo "loose-group_replication_recovery_use_ssl = 1"
    echo ""
    echo "# recommended config"
    echo "innodb_buffer_pool_size = \"$INNODB_BUFFER_POOL_SIZE\""
    echo "loose-group-replication-message-cache-size = \"$GROUP_REPLICATION_MESSAGE_CACHE_SIZE\""
    echo "binlog_expire_logs_seconds = \"$BINLOG_EXPIRE_LOGS_SECONDS\""
    echo ""
    echo "# Shared replication group configuration"
    echo "loose-group_replication_group_name = \"${GROUP_NAME}\""
    echo "loose-group_replication_ip_whitelist = \"${whitelist}\""
    echo "loose-group_replication_ip_allowlist = \"${whitelist}\""
    echo "loose-group_replication_group_seeds = \"${seeds}\""
    echo ""
    echo "# Host specific replication configuration"
    echo "server_id = ${svr_id}"
    echo "bind-address = *"
    echo "report_host = \"${report_host}\""
    echo "loose-group_replication_local_address = \"${report_host}:33061\""
    echo "socket=\"/var/run/mysqld/mysqld.sock\""

    # Multi-Primary mode: allow all nodes to accept writes
    if [[ "$PRIMARY_TYPE" == "Multi-Primary" ]]; then
        echo ""
        echo "# Multi-Primary: any host can accept writes"
        echo "loose-group_replication_single_primary_mode = OFF"
        echo "loose-group_replication_enforce_update_everywhere_checks = ON"
    fi

    # mysql_native_password=ON is a 8.4-only option:
    #   - 8.0.x: option does not exist; mysqld aborts on "unknown variable".
    #   - 8.4.x: caching_sha2_password is the default; setting =ON re-enables
    #            the legacy plugin for backwards compatibility.
    #   - 9.x:   the plugin was removed entirely; mysqld aborts.
    if version_ge 8 4 && ! version_ge 9 0; then
        echo ""
        echo "# Re-enable legacy auth plugin (8.4-only option)"
        echo "mysql_native_password=ON"
    fi
} >>/etc/mysql/group-replication.conf.d/group.cnf

# wait for mysql daemon be running (alive)
mysqld_start_err=/tmp/mysqld-start.err
corrupt_starts_before_wipe=3

# datadir_corrupt reports whether the last mysqld start failed on corrupt InnoDB data: InnoDB aborted
# with "Data structure corruption" (MY-012930) on a corrupt or zeroed page (MY-012237 / MY-012224 /
# "Database page corruption"). Seen after the lab's storage outage (2026-11-22): ibdata1's header page
# was all zeros. "Data Dictionary initialization failed" alone is NOT enough: a version downgrade or a
# permission problem logs it too, and must never lead to a wipe.
function datadir_corrupt() {
    [[ -s "$mysqld_start_err" ]] || return 1
    grep -q 'MY-012930' "$mysqld_start_err" &&
        grep -qE 'MY-012237|MY-012224|Database page corruption' "$mysqld_start_err"
}

# wipe_corrupt_datadir empties /var/lib/mysql of a member whose InnoDB data is corrupt, so it starts
# again as a new, empty member and is seeded by clone like any new member. A member that cannot start
# otherwise blocks its whole data center: the bootstrap election waits for every member's answer.
# The coordinator treats a member with an empty data directory as having nothing to lose.
#
# Only when another copy of the data is reachable: a peer of this data center that answers with
# executed transactions, or (DC-DR) the active data center's primary (DCDR_SEED_HOST). Otherwise it
# refuses and the member stays down for an operator.
function wipe_corrupt_datadir() {
    local h g copy=""
    for h in "${member_hosts[@]}"; do
        [[ "$h" == "$report_host" ]] && continue
        g=$(timeout 10 ${mysql_header} --host="$h" -N -e "SELECT @@global.gtid_executed;" 2>/dev/null | tr -d '\n')
        [[ -n "$g" ]] && { copy="$h (gtid_executed $g)"; break; }
    done
    if [[ -z "$copy" && -n "${DCDR_SEED_HOST:-}" && -n "${DCDR_PASSWORD:-}" ]]; then
        g=$(MYSQL_PWD="$DCDR_PASSWORD" timeout 10 mysql -u "${DCDR_USER:-dcdr}" --port=3306 --host="$DCDR_SEED_HOST" -N -e "SELECT @@global.gtid_executed;" 2>/dev/null | tr -d '\n')
        [[ -n "$g" ]] && copy="the active data center ${DCDR_SEED_HOST} (gtid_executed $g)"
    fi
    if [[ -z "$copy" ]]; then
        log "ERROR" "InnoDB data is corrupt and no other copy is reachable (no peer answers, no active data center); NOT wiping, the member stays down"
        return 1
    fi
    log "WARNING" "InnoDB data is corrupt; a copy is reachable on ${copy}. Wiping /var/lib/mysql so this member starts empty and is seeded by clone"
    grep -E '\[ERROR\]' "$mysqld_start_err" | head -5 | while read -r l; do log "WARNING" "  last start: $l"; done
    echo "$(timestamp) wiped corrupt datadir; copy on ${copy}" >> /scripts/datadir-wiped
    find /var/lib/mysql -mindepth 1 -delete
    return 0
}

function wait_for_mysqld_running() {
    local mysql="$mysql_header --host=$localhost"
    local max_restarts=60
    local restarts=0
    local corrupt_starts=0

    while true; do
        if ! kill -0 "$pid" 2>/dev/null; then
            if dcdr_enabled && datadir_corrupt; then
                corrupt_starts=$((corrupt_starts + 1))
                log "ERROR" "mysqld failed to start: InnoDB data in /var/lib/mysql is corrupt ($corrupt_starts/$corrupt_starts_before_wipe)"
                if (( corrupt_starts >= corrupt_starts_before_wipe )) && wipe_corrupt_datadir; then
                    restarts=0
                    corrupt_starts=0
                    start_mysqld_in_background
                    sleep 10
                    continue
                fi
            else
                corrupt_starts=0
            fi
            if (( restarts >= max_restarts )); then
                log "ERROR" "mysqld (pid=$pid) died and exceeded $max_restarts restart attempts. Aborting."
                exit 1
            fi
            restarts=$((restarts + 1))
            log "ERROR" "mysqld (pid=$pid) is no longer running. Restart attempt $restarts/$max_restarts..."
            start_mysqld_in_background
            sleep 10
            continue
        fi
        out=$(${mysql} -N -e "select 1;" 2>/dev/null)
        log "INFO" "Attempt $i: Pinging '$report_host' has returned: '$out'...................................."
        if [[ "$out" == "1" ]]; then
            log "INFO" "mysqld is ready (pid=$pid, restarts=$restarts)"
            break
        fi
        log "INFO" "Pinging '$report_host' has returned: '$out' (pid=$pid alive, restarts=$restarts)"
        echo -n .
        sleep 1
    done

    log "INFO" "mysql daemon is ready to use......."
    # Set read-only immediately after MySQL starts to prevent any external
    # process (e.g. KubeDB health checker) from writing local GTIDs before
    # the node joins GR. Cannot be set in my.cnf because it blocks --initialize.
    ${mysql} -N -e "SET GLOBAL read_only=ON; SET GLOBAL super_read_only=ON;" 2>/dev/null
    log "INFO" "Set super_read_only=ON to prevent errant GTIDs"
}

function create_replication_user() {
    # now we need to configure a replication user for each server.
    # the procedures for this have been taken by following
    # 01. official doc (section from 17.2.1.3 to 17.2.1.5): https://dev.mysql.com/doc/refman/5.7/en/group-replication-user-credentials.html
    # 02. https://dev.mysql.com/doc/refman/8.0/en/group-replication-secure-user.html
    # 03. digitalocean doc: https://www.digitalocean.com/community/tutorials/how-to-configure-mysql-group-replication-on-ubuntu-16-04
    log "INFO" "Checking whether replication user exist or not......"
    local mysql="$mysql_header --host=$localhost"

    # At first, ensure that the command executes without any error. Then, run the command again and extract the output.
    retry 60 ${mysql} -N -e "select count(host) from mysql.user where mysql.user.user='repl';" | awk '{print$1}'
    out=$(${mysql} -N -e "select count(host) from mysql.user where mysql.user.user='repl';" | awk '{print$1}')
    # if the user doesn't exist, create new one.
    # All operations run in a SINGLE session with SQL_LOG_BIN=0 to prevent
    # writing local GTIDs that would create errant transactions on rejoin.
    # CHANGE REPLICATION SOURCE TO / SOURCE_USER / SOURCE_PASSWORD were added
    # in 8.0.23 as aliases for CHANGE MASTER TO / MASTER_USER / MASTER_PASSWORD.
    # On 8.0.0–8.0.22 they don't exist yet; the OLD syntax still works on
    # 8.4+ and 9.x as a deprecated alias (warnings suppressed via
    # log_error_suppression_list emitted in group.cnf above). Pick per version
    # to match what each source branch shipped:
    #   - innodb-support-80 (8.0):  CHANGE MASTER TO ...; RESET MASTER;
    #   - innodb-support (8.4):     CHANGE REPLICATION SOURCE TO ...; RESET REPLICA;
    # The two RESET variants do different things (RESET MASTER wipes binlog +
    # gtid_executed, RESET REPLICA wipes replica connection state), but each
    # matches the behaviour the corresponding source branch was shipped with.
    local change_src reset_post_change
    if version_ge 8 4; then
        change_src="CHANGE REPLICATION SOURCE TO SOURCE_USER='repl', SOURCE_PASSWORD='$MYSQL_ROOT_PASSWORD' FOR CHANNEL 'group_replication_recovery';"
        reset_post_change="RESET REPLICA;"
    else
        change_src="CHANGE MASTER TO MASTER_USER='repl', MASTER_PASSWORD='$MYSQL_ROOT_PASSWORD' FOR CHANNEL 'group_replication_recovery';"
        reset_post_change="RESET MASTER;"
    fi

    if [[ "$out" -eq "0" ]]; then
        log "INFO" "Replication user not found. Creating new replication user........"
        retry 60 ${mysql} -N -e "
            SET SQL_LOG_BIN=0;
            SET GLOBAL super_read_only=OFF;
            $(lift_read_only_sql)
            CREATE USER 'repl'@'%' IDENTIFIED BY '$MYSQL_ROOT_PASSWORD' REQUIRE SSL;
            GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';
            GRANT BACKUP_ADMIN ON *.* TO 'repl'@'%';
            GRANT CLONE_ADMIN ON *.* TO 'repl'@'%';
            FLUSH PRIVILEGES;
            ${change_src}
            ${reset_post_change}
            SET GLOBAL read_only=ON;
            SET GLOBAL super_read_only=ON;
            SET SQL_LOG_BIN=1;
        "
    else
        log "INFO" "Replication user exists. Skipping creating new one......."
        # Update replication channel password if it has been changed via RotateAuth
        retry 60 ${mysql} -N -e "
            SET SQL_LOG_BIN=0;
            SET GLOBAL super_read_only=OFF;
            $(lift_read_only_sql)
            ${change_src}
            SET GLOBAL read_only=ON;
            SET GLOBAL super_read_only=ON;
            SET SQL_LOG_BIN=1;
        "
    fi
    touch /scripts/ready.txt
}

# create_dcdr_user creates (or refreshes the password of) the user that the passive data center
# uses for its cross-DC replication channel and as the donor user of a cross-DC CLONE.
# Everything runs with SQL_LOG_BIN=0 so no local GTID is written (an errant GTID would stop this
# member from ever following the other data center).
function create_dcdr_user() {
    if [[ "${DCDR_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    local user="${DCDR_USER:-dcdr}"
    if [[ -z "${DCDR_PASSWORD:-}" ]]; then
        log "ERROR" "DCDR_ENABLED=true but DCDR_PASSWORD is empty"
        return 1
    fi
    log "INFO" "Ensuring DC-DR channel user '${user}'......"
    local mysql="$mysql_header --host=$localhost"
    retry 60 ${mysql} -N -e "
        SET SQL_LOG_BIN=0;
        SET GLOBAL super_read_only=OFF;
        $(lift_read_only_sql)
        CREATE USER IF NOT EXISTS '${user}'@'%' IDENTIFIED BY '${DCDR_PASSWORD}' REQUIRE SSL;
        ALTER USER '${user}'@'%' IDENTIFIED BY '${DCDR_PASSWORD}' REQUIRE SSL;
        GRANT REPLICATION SLAVE ON *.* TO '${user}'@'%';
        GRANT BACKUP_ADMIN ON *.* TO '${user}'@'%';
        GRANT SELECT ON performance_schema.replication_group_members TO '${user}'@'%';
        FLUSH PRIVILEGES;
        SET GLOBAL read_only=ON;
        SET GLOBAL super_read_only=ON;
        SET SQL_LOG_BIN=1;
    "
}

function install_group_replication_plugin() {
    log "INFO" "Checking whether replication plugin is installed or not....."
    local mysql="$mysql_header --host=$localhost"

    # At first, ensure that the command executes without any error. Then, run the command again and extract the output.
    retry 60 ${mysql} -N -e 'SHOW PLUGINS;' | grep group_replication
    out=$(${mysql} -N -e 'SHOW PLUGINS;' | grep group_replication)
    if [[ -z "$out" ]]; then
        log "INFO" "Group replication plugin is not installed. Installing the plugin...."
        # replication plugin will be installed when the member getting bootstrapped or joined into the group first time.
        # that's why assign `joining_for_first_time` variable to 1 for making further reset process.
        joining_for_first_time=1
        retry 60 ${mysql} -e "SET SQL_LOG_BIN=0; SET GLOBAL super_read_only=OFF; $(lift_read_only_sql) INSTALL PLUGIN group_replication SONAME 'group_replication.so'; SET GLOBAL read_only=ON; SET GLOBAL super_read_only=ON; SET SQL_LOG_BIN=1;"
        log "INFO" "Group replication plugin successfully installed"
    else
        log "INFO" "Already group replication plugin is installed"
    fi
}

function install_clone_plugin() {
    log "INFO" "Checking whether clone plugin is installed or not...."
    local mysql="$mysql_header --host=$localhost"

    # At first, ensure that the command executes without any error. Then, run the command again and extract the output.
    retry 60 ${mysql} -N -e 'SHOW PLUGINS;' | grep clone
    out=$(${mysql} -N -e 'SHOW PLUGINS;' | grep clone)
    if [[ -z "$out" ]]; then
        log "INFO" "Clone plugin is not installed. Installing the plugin..."
        retry 60 ${mysql} -e "SET SQL_LOG_BIN=0; SET GLOBAL super_read_only=OFF; $(lift_read_only_sql) INSTALL PLUGIN clone SONAME 'mysql_clone.so'; SET GLOBAL read_only=ON; SET GLOBAL super_read_only=ON; SET SQL_LOG_BIN=1;"
        log "INFO" "Clone plugin successfully installed"
    else
        log "INFO" "Already clone plugin is installed"
    fi
}

function check_member_list_updated() {
    for host in $@; do
        local mysql="$mysql_header --host=$host"
        if [[ "$report_host" == "$host" ]]; then
            continue
        fi
        for i in {60..0}; do
            kill -0 $pid
            exit="$?"
            if [[ "$exit" != "0" ]]; then
              break
            fi
            alive_members_id=($(${mysql} -N -e "SELECT MEMBER_ID FROM performance_schema.replication_group_members WHERE MEMBER_STATE = 'ONLINE';"))
            alive_cluster_size=${#alive_members_id[@]}
            listed_members_id=($(${mysql} -N -e "SELECT MEMBER_ID FROM performance_schema.replication_group_members;"))
            cluster_size=${#listed_members_id[@]}
            log "INFO" "Attempt $i: Checking member list has been updated inside host: $host. Expected online member: $cluster_size. Found: $alive_cluster_size"
            if [[ "$cluster_size" -le "1" ]]; then
                break
            fi

            if [[ "$alive_cluster_size" -eq "$cluster_size" ]]; then
                break
            fi
            sleep 1
        done
    done
}

function wait_for_primary() {
    log "INFO" "Waiting for group primary......"
    for host in $@; do
        if [[ "$report_host" == "$host" ]]; then
            continue
        fi
        local mysql="$mysql_header --host=${host}"

        members_id=$(${mysql} -N -e "SELECT MEMBER_ID FROM performance_schema.replication_group_members WHERE MEMBER_STATE = 'ONLINE';")
        cluster_size=${#members_id[@]}

        local is_primary_found=0
        for member_id in ${members_id[*]}; do
            for i in {60..0}; do
                kill -0 $pid
                exit="$?"
                if [[ "$exit" != "0" ]]; then
                  break
                fi
                primary_member_id=$(${mysql} -N -e "SELECT MEMBER_ID FROM performance_schema.replication_group_members WHERE MEMBER_STATE = 'ONLINE' and MEMBER_ROLE = 'PRIMARY';" | awk '{print $1}')
                log "INFO" "Attempt $i: Trying to find primary member, from ${host}........................"
                if [[ -n "$primary_member_id" ]]; then
                    is_primary_found=1
                    primary_host=$(${mysql} -N -e "SELECT MEMBER_HOST FROM performance_schema.replication_group_members WHERE MEMBER_ID = '${primary_member_id}';" | awk '{print $1}')
                    # calculate data size of the primary node.
                    # https://forums.mysql.com/read.php?108,201578,201578
                    primary_db_size=$(${mysql_header} --host=$primary_host -N -e 'select round(sum( data_length + index_length) / 1024 /  1024) "size in mb" from information_schema.tables;')
                    log "INFO" "Primary found. Primary host: $primary_host, database size: $primary_db_size"
                    break
                fi
                echo -n .
                sleep 1
            done

            if [[ "$is_primary_found" == "1" ]]; then
                break
            fi

        done

        if [[ "$is_primary_found" == "1" ]]; then
            break
        fi
    done
}

# declare donors array for further use
declare -a donors
function set_valid_donors() {
    kill -0 $pid
    exit="$?"
    if [[ "$exit" != "0" ]]; then
      return
    fi
    log "INFO" "Checking whether valid donor is found or not. If found, set this to 'clone_valid_donor_list'"
    local mysql="$mysql_header --host=$localhost"
    # clone process run when the donor and recipient must have the same MySQL server version and
    # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-remote.html#:~:text=The%20clone%20plugin%20is%20supported,17%20and%20higher.&text=The%20donor%20and%20recipient%20MySQL%20server%20instances%20must%20run,same%20operating%20system%20and%20platform.
    report_host_version=$(${mysql} -N -e "SHOW VARIABLES LIKE 'version';" | awk '{print $2}')

    # At first, ensure that the command executes without any error. Then, run the command again and extract the output.
    retry 60 ${mysql_header} --host=$primary_host -N -e "SELECT * FROM performance_schema.replication_group_members;"

    donor_list=$(${mysql_header} --host=$primary_host -N -e "SELECT MEMBER_HOST FROM performance_schema.replication_group_members WHERE MEMBER_STATE = 'ONLINE';")

    valid_donor_found=0
    for donor in ${donor_list[*]}; do
        donor_version=$(${mysql_header} --host=$primary_host -N -e "SELECT MEMBER_VERSION FROM performance_schema.replication_group_members WHERE MEMBER_HOST = '${donor}';" | awk '{print $1}')
        if [[ "$report_host_version" == "$donor_version" ]]; then
            local alias_found=0
            # ref: https://linuxize.com/post/how-to-read-a-file-line-by-line-in-bash/#using-file-descriptor
            while read -r -u9 line; do
                local ip=$(echo $line | cut -d' ' -f 1)
                if [[ "$donor" == "$ip" ]]; then
                    local alias=$(echo $line | cut -d' ' -f 2)
                    donors=("${donors[@]}" "$alias")
                    alias_found=1
                    break
                fi
            done 9<'/etc/hosts'
            if [[ "$alias_found" == "0" ]]; then
                donors=("${donors[@]}" "$donor")
            fi
            valid_donor_found=1
        fi
    done

    if [[ $valid_donor_found == 1 ]]; then
        valid_donors=$(echo -n ${donors[*]} | sed -e "s/ /:3306,/g" && echo -n ":3306")
        log "INFO" "Valid donors found. The list of valid donor are: ${valid_donors}"
        # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-options-variables.html#sysvar_clone_valid_donor_list
        retry 60 ${mysql} -N -e "SET GLOBAL clone_valid_donor_list='${valid_donors}';"
    fi
}

# start_group_replication runs START GROUP_REPLICATION with the usual retries. If this member's
# group_replication_applier relay log is corrupt (MY-010596 / MY-013121, seen after an unclean
# restart), the member never stays up: either START fails (ERROR 3092), or START returns OK and the
# applier fails on the corrupt event a moment later and takes the member OFFLINE (lab, 2026-11-23).
# So after every START it waits a few seconds and checks the error log, whatever START returned. On
# corruption it discards the applier relay log once, clears the offline_mode GR set on the way out,
# and starts again.
#
# Discarding it is safe: the relay log only holds transactions this member received but had not
# applied yet. A joiner fetches whatever it lacks from a donor during distributed recovery. A
# bootstrap candidate is the member with the most executed transactions, and in single-primary
# mode the primary commits before the others apply, so a transaction no member has executed is
# not committed anywhere either. The discarded set is logged.
function start_group_replication() {
    local mysql="$mysql_header --host=$localhost"
    local since corrupt unapplied started=0
    if ! dcdr_enabled; then
        retry 60 ${mysql} -N -e "START GROUP_REPLICATION;"
        return
    fi
    since=$(${mysql} -N -e "SELECT NOW(6);" 2>/dev/null)
    ${mysql} -N -e "START GROUP_REPLICATION;" && started=1
    corrupt=0
    if [[ -n "$since" ]]; then
        sleep 3
        corrupt=$(${mysql} -N -e "SELECT COUNT(*) FROM performance_schema.error_log WHERE LOGGED >= '${since}' AND ERROR_CODE IN ('MY-010596','MY-013121') AND DATA LIKE '%group_replication_applier%';" 2>/dev/null || echo 0)
    fi
    if [[ "${corrupt:-0}" == "0" ]]; then
        [[ $started == 1 ]] && return 0
        retry 60 ${mysql} -N -e "START GROUP_REPLICATION;"
        return
    fi
    unapplied=$(${mysql} -N -e "SELECT GTID_SUBTRACT(RECEIVED_TRANSACTION_SET, @@global.gtid_executed) FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME='group_replication_applier';" 2>/dev/null | tr -d '\n')
    log "WARNING" "group_replication_applier relay log is corrupt; discarding it (received but not applied: '${unapplied}')"
    ${mysql} -N -e "STOP GROUP_REPLICATION;" 2>/dev/null || true
    if ! ${mysql} -N -e "RESET REPLICA FOR CHANNEL 'group_replication_applier';"; then
        log "ERROR" "could not reset the group_replication_applier channel"
    fi
    ${mysql} -N -e "SET GLOBAL offline_mode=OFF;" 2>/dev/null || true
    retry 60 ${mysql} -N -e "START GROUP_REPLICATION;"
}

function bootstrap_cluster() {
    # for bootstrap group replication, the following steps have been taken:
    # - initially reset the member to cleanup all data configuration/set the binlog and gtid's initial position.
    #   ref: https://dev.mysql.com/doc/refman/8.0/en/reset-master.html
    # - set global variable group_replication_bootstrap_group to `ON`
    # - start group replication
    # - set global variable group_replication_bootstrap_group to `OFF`
    #   ref:  https://dev.mysql.com/doc/refman/8.0/en/group-replication-bootstrap.html
    local mysql="$mysql_header --host=$localhost"
    log "INFO" "bootstrapping cluster with host $report_host..."
    if [[ "${DCDR_ENABLED:-false}" == "true" ]]; then
        # DC-DR: never writable outside a group. Lifting the fence for the whole bootstrap left the
        # member writable for seconds before START GROUP_REPLICATION (2026-11-30: a returning DC's
        # member sampled with super_read_only=0 while another DC held the Lease). Only super_read_only
        # is lifted, and only in the one session of the statement that needs it; read_only stays on,
        # and the coordinator opens the data center (read_only=OFF) when it may.
        if [[ "$joining_for_first_time" == "1" ]]; then
            retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; $(reset_binlog_and_gtids_sql) SET GLOBAL super_read_only=ON;"
            restore_dcdr_fence
        fi
    else
        # Temporarily disable read-only for bootstrap operations.
        # GR will manage read-only after START GROUP_REPLICATION.
        retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
        if [[ "$joining_for_first_time" == "1" ]]; then
            retry 60 ${mysql} -N -e "$(reset_binlog_and_gtids_sql)"
        fi
    fi
    keep_bootstrap_fenced
    retry 60 ${mysql} -N -e "SET GLOBAL group_replication_bootstrap_group=ON;"
    start_group_replication
    retry 60 ${mysql} -N -e "SET GLOBAL group_replication_bootstrap_group=OFF;"
}

# keep_bootstrap_fenced (DC-DR) makes the member that bootstraps a group stay super_read_only after
# Group Replication elects it primary. The member action that lifts the fence on election is group
# configuration stored with the data, so a data center that was active before would come back
# writable the moment its group starts, before the coordinator has checked that the other data
# center holds nothing newer. The coordinator enables the action again once it opens the data
# center (MySQL 8.0.26+; the action is changed locally while group replication is stopped).
function keep_bootstrap_fenced() {
    [[ "${DCDR_ENABLED:-false}" == "true" ]] || return 0
    version_ge 8 1 || { [[ "$MYSQL_MAJOR" -eq 8 && "$MYSQL_MINOR" -eq 0 && "${MYSQL_PATCH%%[!0-9]*}" -ge 26 ]]; } || return 0
    # disabling the action needs super_read_only=OFF: lift it for this one session only
    ${mysql_header} --host=$localhost -N -e "SET GLOBAL super_read_only=OFF; SELECT group_replication_disable_member_action('mysql_disable_super_read_only_if_primary', 'AFTER_PRIMARY_ELECTION'); SET GLOBAL super_read_only=ON;" >/dev/null ||
        log "WARNING" "could not disable lifting super_read_only on primary election before the bootstrap"
    restore_dcdr_fence
}

# restore_dcdr_fence puts super_read_only back after a one-session lift whose statement failed (the
# client stops at the first error, before the trailing SET GLOBAL super_read_only=ON).
function restore_dcdr_fence() {
    [[ "${DCDR_ENABLED:-false}" == "true" ]] || return 0
    retry 60 ${mysql_header} --host=$localhost -N -e "SET GLOBAL read_only=ON; SET GLOBAL super_read_only=ON;"
}

function join_into_cluster() {
    # member try to join into the existing group
    log "INFO" "The replica, ${report_host} is joining into the existing group..."
    local mysql="$mysql_header --host=$localhost"

    # Temporarily disable read-only for join operations.
    # GR will manage read-only after START GROUP_REPLICATION.
    # DC-DR: a member rejoining with its data needs no write before START GROUP_REPLICATION, so it stays
    # fenced (lifting the fence left a returning data center's member writable outside its group). A
    # first-time member is empty and needs it for the reset and the clone, which replaces its data.
    if [[ "${DCDR_ENABLED:-false}" != "true" || "$joining_for_first_time" == "1" ]]; then
        retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    fi

    # for 1st time joining, there need to run `RESET MASTER` to set the binlog and gtid's initial position.
    # then run clone process to copy data directly from valid donor. That's why pod will be restart for 1st time joining into the group replication.
    # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-remote.html
    export mysqld_alive=1
    if [[ "$joining_for_first_time" == "1" ]]; then
        log "INFO" "Resetting binlog & gtid to initial state as $report_host is joining for first time.."
        retry 60 ${mysql} -N -e "$(reset_binlog_and_gtids_sql)"
        # clone process will run when the joiner get valid donor and the primary member's data will be be gather than or equal  128MB
        if [[ $valid_donor_found == 1 ]] && [[ $primary_db_size -ge 128 ]]; then
            for donor in ${donors[*]}; do
                log "INFO" "Cloning data from $donor to $report_host....."
                error_message=$(${mysql} -N -e "CLONE INSTANCE FROM 'repl'@'$donor':3306 IDENTIFIED BY '$MYSQL_ROOT_PASSWORD' REQUIRE SSL;" 2>&1)
                # we may get an error when the cloning process has finished like:
                # ".ERROR 3707 (HY000) at line 1: Restart server failed (mysqld is not managed by supervisor process)"
                # This error does not indicate a cloning failure.
                # It means that the recipient MySQL server instance must be started again manually after the data is cloned
                # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-remote.html#:~:text=ERROR%203707%20(HY000)%3A%20Restart,not%20managed%20by%20supervisor%20process).&text=It%20means%20that%20the%20recipient,after%20the%20data%20is%20cloned.
                log "INFO" "Clone error message: $error_message"
                if [[ "$error_message" != *"mysqld is not managed by supervisor process"* ]]; then
                    # retry cloning process for next valid donor
                    continue
                fi

                # wait for background process `mysqld` have been killed
                for i in {60..0}; do
                    kill -0 $pid
                    exit="$?"
                    log "INFO" "Attempt $i: Checking mysqld(process id=$pid) is alive or not, exit code: $exit"
                    if [[ "$exit" != "0" ]]; then
                        mysqld_alive=0
                        break
                    fi
                    echo -n .
                    sleep 1
                done

                if [[ "$mysqld_alive" == "0" ]]; then
                    break
                fi

            done
        fi
    fi
    # If the host is still alive, it will join the cluster directly.
    if [[ $mysqld_alive == 1 ]]; then
        drop_dcdr_channel
        start_group_replication
        log "INFO" "Host (${report_host}) has joined to the group......."
    else
        #run mysqld in background since mysqld can't restart after a clone process
        start_mysqld_in_background
        wait_for_mysqld_running
        drop_dcdr_channel
        start_group_replication
        log "INFO" "Host (${report_host}) has joined to the group......."
        #
    fi

    echo "end join in cluster"
}

# log_clone_progress polls performance_schema.clone_progress and logs how far the
# running CLONE INSTANCE has got. Seeding a large database takes many minutes
# during which the pod looks idle, so without this there is no way to tell a
# healthy long clone apart from a stuck one.
#
# CLONE INSTANCE blocks the connection that issued it, so this runs as a
# background poller and is stopped once the clone returns.
function log_clone_progress() {
    local mysql="$mysql_header --host=$localhost"
    while true; do
        # FILE COPY is the stage that moves the data; the others are negligible.
        progress=$(${mysql} -N -B -e "
            SELECT CONCAT(
                     STAGE, ' ',
                     ROUND(100 * DATA / ESTIMATE, 1), '% (',
                     ROUND(DATA / 1024 / 1024), ' MiB of ',
                     ROUND(ESTIMATE / 1024 / 1024), ' MiB, ',
                     ROUND(DATA_SPEED / 1024 / 1024), ' MiB/s)')
              FROM performance_schema.clone_progress
             WHERE ESTIMATE > 0 AND STATE <> 'Not Started'
             ORDER BY ID DESC LIMIT 1;" 2>/dev/null)
        if [[ -n "$progress" ]]; then
            log "INFO" "Clone progress: $progress"
        fi
        sleep "$clone_progress_interval"
    done
}

# clone_from_donor runs CLONE INSTANCE against a single donor and returns 0 only
# when the clone actually succeeded.
#
# MySQL permits exactly ONE concurrent clone operation per donor
# (error 3634: "Too many concurrent clone operations. Maximum allowed - 1.").
# When several fresh members are seeded at the same time they race for the same
# donor and every loser is rejected within milliseconds. That is a transient
# "donor is busy" condition, not a real failure, so wait for the donor to become
# free and try again instead of giving up.
function clone_from_donor() {
    local donor=$1
    # DC-DR: a cross-DC clone uses the channel user instead of the group's repl user
    local clone_user=${2:-repl}
    local clone_password=${3:-$MYSQL_ROOT_PASSWORD}
    local mysql="$mysql_header --host=$localhost"
    local waited=0

    while true; do
        log_clone_progress &
        local progress_pid=$!

        error_message=$(${mysql} -N -e "CLONE INSTANCE FROM '${clone_user}'@'$donor':3306 IDENTIFIED BY '${clone_password}' REQUIRE SSL;" 2>&1)

        kill "$progress_pid" 2>/dev/null
        wait "$progress_pid" 2>/dev/null

        # A successful clone ends with:
        #   "ERROR 3707 (HY000): Restart server failed (mysqld is not managed by supervisor process)"
        # which means the data was copied and mysqld must be started again manually.
        # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-remote.html
        log "INFO" "Clone error message: $error_message"
        if [[ "$error_message" == *"mysqld is not managed by supervisor process"* ]]; then
            return 0
        fi

        if [[ "$error_message" == *"Too many concurrent clone operations"* ]]; then
            # 0 = wait indefinitely; the ops request timeout is the real bound.
            if [[ $clone_busy_max_wait -gt 0 && $waited -ge $clone_busy_max_wait ]]; then
                log "ERROR" "Donor $donor still busy after ${waited}s (CLONE_BUSY_MAX_WAIT), giving up on this donor"
                return 1
            fi
            log "INFO" "Donor $donor is busy serving another clone, retrying in ${clone_busy_retry_interval}s (waited ${waited}s so far)"
            sleep "$clone_busy_retry_interval"
            waited=$((waited + clone_busy_retry_interval))
            continue
        fi

        # any other error: this donor cannot serve us
        return 1
    done
}

function join_by_clone() {
    # member try to join into the existing group
    log "INFO" "The replica, ${report_host} is joining into the existing group..."
    local mysql="$mysql_header --host=$localhost"
    local clone_done=0

    # Temporarily disable read-only for clone operations.
    # GR will manage read-only after START GROUP_REPLICATION.
    retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"

    # for 1st time joining, there need to run `RESET MASTER` to set the binlog and gtid's initial position.
    # then run clone process to copy data directly from valid donor. That's why pod will be restart for 1st time joining into the group replication.
    # https://dev.mysql.com/doc/refman/8.0/en/clone-plugin-remote.html
    export mysqld_alive=1
    log "INFO" "Resetting binlog & gtid to initial state as $report_host is joining for first time.."
    retry 60 ${mysql} -N -e "$(reset_binlog_and_gtids_sql)"
    if [[ $valid_donor_found == 1 ]]; then
        for donor in ${donors[*]}; do
            log "INFO" "Cloning data from $donor to $report_host....."
            if ! clone_from_donor "$donor"; then
                # retry cloning process for next valid donor
                continue
            fi
            clone_done=1

            # wait for background process `mysqld` have been killed
            for i in {60..0}; do
                kill -0 $pid
                exit="$?"
                log "INFO" "Attempt $i: Checking mysqld(process id=$pid) is alive or not, exit code: $exit"
                if [[ "$exit" != "0" ]]; then
                    mysqld_alive=0
                    break
                fi
                echo -n .
                sleep 1
            done

            if [[ "$mysqld_alive" == "0" ]]; then
                break
            fi

        done
    fi

    # join_by_clone is only signalled when this member must be seeded from a donor
    # (the donor holds data this member does not have, or this member holds
    # transactions the group does not). If no donor could serve the clone, joining
    # the group anyway would put an EMPTY member ONLINE, where it is indistinguishable
    # from a healthy secondary and silently serves empty reads. Refuse to join and
    # let the coordinator re-issue the clone instead.
    if [[ $clone_done == 0 ]]; then
        log "ERROR" "Clone failed from every donor; refusing to join the group with an empty dataset. The coordinator will retry."
        return 1
    fi

    # If the host is still alive, it will join the cluster directly.
    if [[ $mysqld_alive == 1 ]]; then
        drop_dcdr_channel
        start_group_replication
        log "INFO" "Host (${report_host}) has joined to the group......."
    else
        #run mysqld in background since mysqld can't restart after a clone process
        start_mysqld_in_background
        wait_for_mysqld_running
        drop_dcdr_channel
        start_group_replication
        log "INFO" "Host (${report_host}) has joined to the group......."
        #
    fi

    echo "end join in cluster"
}

# allow_clone_donor puts a cross-DC donor into clone_valid_donor_list. CLONE refuses any donor that is
# not listed (error 3869); the list set by set_valid_donors only knows the members of this group.
function allow_clone_donor() {
    local mysql="$mysql_header --host=$localhost"
    local list
    list=$(${mysql} -N -e "SELECT @@GLOBAL.clone_valid_donor_list;" 2>/dev/null | tr -d '\n')
    if [[ -n "$list" && "$list" != "NULL" ]]; then
        list="${list},$1:3306"
    else
        list="$1:3306"
    fi
    retry 60 ${mysql} -N -e "SET GLOBAL clone_valid_donor_list='${list}';"
}

# drop_dcdr_channel removes the cross-DC replication channel from a member that is about to start
# Group Replication as a SECONDARY. CLONE copies the donor's replication configuration, so a member
# cloned from the passive data center's primary arrives with the dcdr channel, and Group Replication
# refuses to start on a secondary while any asynchronous channel exists (error 3092 / "Can't start
# group replication on secondary member with single-primary mode while asynchronous replication
# channels are running"). The channel belongs on the group primary only; the coordinator creates it
# there.
function drop_dcdr_channel() {
    if [[ "${DCDR_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    local mysql="$mysql_header --host=$localhost"
    if version_ge 8 4; then
        ${mysql} -N -e "STOP REPLICA FOR CHANNEL 'dcdr'; RESET REPLICA ALL FOR CHANNEL 'dcdr';" 2>/dev/null || true
    else
        ${mysql} -N -e "STOP SLAVE FOR CHANNEL 'dcdr'; RESET SLAVE ALL FOR CHANNEL 'dcdr';" 2>/dev/null || true
    fi
}

# refence puts the member back to read only after a failed seed. The seed lifts read only to allow the
# clone; leaving it lifted would leave a member of the passive data center writable while its group is
# down, which is exactly what the fence exists to prevent.
function refence() {
    local mysql="$mysql_header --host=$localhost"
    ${mysql} -N -e "SET GLOBAL super_read_only=ON; SET GLOBAL read_only=ON;" 2>/dev/null || true
}

# wait_for_mysqld_exit waits for the mysqld child to go away after a successful CLONE (mysqld is not
# supervised, so the clone shuts it down). Returns 0 once mysqld is gone, 1 if it is still alive.
function wait_for_mysqld_exit() {
    local i
    for i in {60..0}; do
        if ! kill -0 $pid 2>/dev/null; then
            return 0
        fi
        log "INFO" "Attempt $i: waiting for mysqld(process id=$pid) to exit after clone"
        sleep 1
    done
    return 1
}

# seed_by_clone_then_create_cluster seeds the FIRST member of a passive data center. It clones the
# active data center's primary (DCDR_SEED_HOST) and then bootstraps this data center's OWN group
# from the cloned data, under this DC's own group name. The other members of the passive DC then
# join the new group by the normal join_by_clone path.
#
# The donor is /scripts/dcdr-donor when the coordinator wrote it (a brand new member of the ACTIVE
# data center while another data center's primary holds the data), else DCDR_SEED_HOST.
function seed_by_clone_then_create_cluster() {
    local mysql="$mysql_header --host=$localhost"
    local donor
    donor=$(cat /scripts/dcdr-donor 2>/dev/null || true)
    donor=${donor:-${DCDR_SEED_HOST:-}}
    if [[ -z "$donor" ]]; then
        log "ERROR" "no donor (/scripts/dcdr-donor and DCDR_SEED_HOST are empty); cannot seed from another data center"
        return 1
    fi
    log "INFO" "Seeding ${report_host} by clone from ${donor}......"
    allow_clone_donor "${donor}"
    retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    retry 60 ${mysql} -N -e "$(reset_binlog_and_gtids_sql)"
    if ! clone_from_donor "${donor}" "${DCDR_USER:-dcdr}" "${DCDR_PASSWORD}"; then
        refence
        log "ERROR" "Clone from ${donor} failed; refusing to bootstrap an empty group. The coordinator will retry."
        return 1
    fi
    rm -f /scripts/dcdr-donor
    wait_for_mysqld_exit || { log "ERROR" "mysqld did not exit after clone"; return 1; }
    start_mysqld_in_background
    wait_for_mysqld_running
    # the cloned GTIDs are the data: they must not be reset again
    joining_for_first_time=0
    bootstrap_cluster
    log "INFO" "${report_host} bootstrapped its own group from the active data center's data"
}

# reseed_from_donor re-seeds THIS member from a donor: it leaves the group, clones the donor and
# restarts mysqld, and leaves group replication stopped. The coordinator decides what comes next
# (create_cluster on the designated member, join_by_clone on the others). The donor is read from
# /scripts/dcdr-donor if present, else DCDR_SEED_HOST. CLONE is refused on a running group
# member (error 3875), hence the STOP GROUP_REPLICATION.
function reseed_from_donor() {
    local mysql="$mysql_header --host=$localhost"
    local donor
    donor=$(cat /scripts/dcdr-donor 2>/dev/null || true)
    donor=${donor:-${DCDR_SEED_HOST:-}}
    if [[ -z "$donor" ]]; then
        log "ERROR" "no donor for reseed (/scripts/dcdr-donor and DCDR_SEED_HOST are empty)"
        return 1
    fi
    rm -f /scripts/dcdr-donor
    log "INFO" "Re-seeding ${report_host} from ${donor}......"
    ${mysql} -N -e "STOP GROUP_REPLICATION;" 2>/dev/null || true
    allow_clone_donor "$donor"
    retry 60 ${mysql} -N -e "SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    retry 60 ${mysql} -N -e "$(reset_binlog_and_gtids_sql)"
    if ! clone_from_donor "$donor" "${DCDR_USER:-dcdr}" "${DCDR_PASSWORD}"; then
        refence
        log "ERROR" "Re-seed clone from ${donor} failed"
        return 1
    fi
    wait_for_mysqld_exit || { log "ERROR" "mysqld did not exit after clone"; return 1; }
    start_mysqld_in_background
    wait_for_mysqld_running
    joining_for_first_time=0
    log "INFO" "${report_host} re-seeded from ${donor}; group replication left stopped"
}

# dcdr_reseed_if_requested (DC-DR automatic re-seed) runs when the coordinator wrote
# /scripts/dcdr-reseed-request: this member of a passive data center diverged from the active one
# and the database opted in (DC_DR_AUTO_RESEED). The request names the errant transactions (first
# line) and the binary log files that hold them (one per line after it). Those files are kept,
# compressed, under /var/lib/mysql/.dcdr-reseed/<time>/ with the errant set: a hidden directory
# survives the wipe and the next initialize. They can be replayed with
#   mysqlbinlog --include-gtids=<errant set> <files> | mysql ...
# Everything else in the data directory is deleted and the container exits, so it starts again on
# an empty data directory and is seeded from the active data center like a brand new member.
function dcdr_reseed_if_requested() {
    [[ -f /scripts/dcdr-reseed-request ]] || return 0
    local errant ts dir f saved=0
    errant=$(head -1 /scripts/dcdr-reseed-request | tr -d '\n')
    if [[ -n "${pid:-}" ]] && kill -0 "$pid" 2>/dev/null; then
        ${mysql_header} --host=$localhost -N -e "SHUTDOWN;" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    dir=/var/lib/mysql/.dcdr-reseed/$ts
    mkdir -p "$dir"
    echo "$errant" >"$dir/errant.gtids"
    for f in $(tail -n +2 /scripts/dcdr-reseed-request); do
        f=$(basename "$f")
        if [[ -f "/var/lib/mysql/$f" ]] && gzip -c "/var/lib/mysql/$f" >"$dir/$f.gz"; then
            saved=$((saved + 1))
        else
            log "ERROR" "DC-DR re-seed: could not save the binary log $f"
        fi
    done
    log "WARNING" "DC-DR AUTOMATIC RE-SEED: errant transactions ${errant}; ${saved} binary log file(s) holding them saved in $dir; wiping the data directory"
    find /var/lib/mysql -mindepth 1 -maxdepth 1 ! -name .dcdr-reseed -exec rm -rf {} +
    echo "$(date -u +%FT%TZ) re-seeded; errant ${errant}; saved in $dir" >>/scripts/dcdr-reseeded
    rm -f /scripts/dcdr-reseed-request
    log "INFO" "data directory wiped; starting again on the empty data directory"
    # exec, not exit: under tini -g the container did not end when this script exited (lab 2026-11-24, it
    # stayed up with no mysqld), so this script starts itself again in place, like a fresh container
    exec "$0" "$@"
}

export pid
# refresh_peers re-reads /scripts/peer-list, which the coordinator rewrites when the data center
# grows (DC-DR scale up of a group that started with 1 member), and updates the hosts, the seeds
# and group_replication_group_seeds. Without it a member that started alone keeps itself as its
# only seed and peer after a mysqld restart.
function refresh_peers() {
    dcdr_enabled || return 0
    local h
    h=$(cat /scripts/peer-list 2>/dev/null)
    [[ -n "$h" ]] || return 0
    IFS=', ' read -r -a peers <<<"$h"
    export hosts=$(echo -n ${peers[*]} | sed -e "s/ /,/g")
    export seeds=$(echo -n ${hosts} | sed -e "s/,/:33061,/g" && echo -n ":33061")
    member_hosts=($(echo -n ${peers[*]} | tr -d '[]'))
    log "INFO" "peers: ${member_hosts[*]}"
    ${mysql_header} --host=$localhost -N -e "SET GLOBAL group_replication_group_seeds='${seeds}';" ||
        log "WARNING" "could not set group_replication_group_seeds to ${seeds}"
}

function start_mysqld_in_background() {
    # Docker Hub based images ship docker-entrypoint.sh; Oracle Container Registry images (MySQL Enterprise) ship /entrypoint.sh.
    entrypoint=$(command -v docker-entrypoint.sh || echo /entrypoint.sh)
    local fence_args=""
    # An already initialized data directory means this is a restart (pod restart, or mysqld restarted in place
    # after a crash). Boot fenced: until Group Replication elects this member primary it must not accept a
    # single write, or the write becomes an errant GTID outside the group (split-brain, seen in DC-DR test T5).
    # Also keep async channels stopped on boot; the coordinator starts the right channel against the right source.
    # Not on the very first boot: --initialize and the entrypoint's init SQL need a writable server.
    if dcdr_enabled && [[ -d /var/lib/mysql/mysql ]]; then
        fence_args="--super-read-only=ON"
        if version_ge 8 1 || { [[ "$MYSQL_MAJOR" -eq 8 && "$MYSQL_MINOR" -eq 0 && "${MYSQL_PATCH%%[!0-9]*}" -ge 26 ]]; }; then
            fence_args="$fence_args --skip-replica-start=ON"
        else
            fence_args="$fence_args --skip-slave-start"
        fi
    fi
    log "INFO" "Starting mysql server with '$entrypoint mysqld $args $fence_args'..."
    # stderr also goes to $mysqld_start_err (truncated per start), so a failed start can be diagnosed.
    # Without MYSQL_PWD: on an empty data directory (first boot, or after wipe_corrupt_datadir) the
    # entrypoint runs its init SQL as root with no password yet, and an inherited MYSQL_PWD (exported
    # below, after the first start) fails it with "Access denied" and the entrypoint exits.
    if dcdr_enabled; then
        env -u MYSQL_PWD "$entrypoint" mysqld $args $fence_args 2> >(tee "$mysqld_start_err" >&2) &
    else
        "$entrypoint" mysqld $args &
    fi
    pid=$!
    log "INFO" "The process id of mysqld is '$pid'"
}

dcdr_reseed_if_requested
start_mysqld_in_background

# create mysql client with user exported in mysql_header and export password
# this is to bypass the warning message for using password
export mysql_header="mysql -u ${USER} --port=3306"
export MYSQL_PWD=${PASSWORD}
export member_hosts=($(echo -n ${peers[*]} | tr -d '[]'))
export joining_for_first_time=0
log "INFO" "Host lists: ${member_hosts[@]}"

# wait for mysqld to be ready
wait_for_mysqld_running

# ensure replication user
create_replication_user

# DC-DR: ensure the cross-DC channel user
create_dcdr_user

# ensure replication plugin
install_group_replication_plugin

# ensure clone plugin
install_clone_plugin

while true; do
    # DC-DR re-seed: while the coordinator holds /scripts/dcdr-pause, this script must neither
    # restart mysqld nor start group replication.
    while [ -f "/scripts/dcdr-pause" ]; do
        log "INFO" "/scripts/dcdr-pause is present; holding"
        sleep 2
    done
    dcdr_reseed_if_requested
    echo "running">/scripts/setup.txt
    log "INFO" "creating setup.txt file"
    kill -0 $pid
    exit="$?"
    if [[ "$exit" == "0" ]]; then
        echo "mysqld process is running"
    else
        echo "need start mysqld and wait_for_mysqld_running"
        start_mysqld_in_background
        wait_for_mysqld_running
    fi

    # wait for the script copied by coordinator
    while [ ! -f "/scripts/signal.txt" ]; do
        log "WARNING" "signal is not present yet!"
        sleep 1
    done
    desired_func=$(cat /scripts/signal.txt)
    rm -rf /scripts/signal.txt
    refresh_peers
    log "INFO" "going to execute $desired_func"
    if [[ $desired_func == "create_cluster" ]]; then
        bootstrap_cluster
    fi

    if [[ $desired_func == "join_in_cluster" ]]; then
        check_member_list_updated "${member_hosts[*]}"
        wait_for_primary "${member_hosts[*]}"
        set_valid_donors
        join_into_cluster
    fi
    if [[ $desired_func == "seed_by_clone_then_create_cluster" ]]; then
        if ! seed_by_clone_then_create_cluster; then
            # mysqld keeps running (empty, fenced), so "wait $pid" below would never return and the
            # coordinator's next seed signal would never be read: go back to waiting for a signal.
            rm -rf /scripts/setup.txt
            sleep 5
            continue
        fi
    fi
    if [[ $desired_func == "reseed_from_donor" ]]; then
        reseed_from_donor
    fi
    if [[ $desired_func == "join_by_clone" ]]; then
        check_member_list_updated "${member_hosts[*]}"
        wait_for_primary "${member_hosts[*]}"
        set_valid_donors
        join_by_clone
    fi
    joining_for_first_time=0
    log "INFO" "removing setup.txt file"
    rm -rf /scripts/setup.txt
    log "INFO" "waiting for mysql process id  = $pid"
    wait $pid
done
