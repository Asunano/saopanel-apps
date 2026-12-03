#!/bin/sh
# Check the contracts the app manifests promise against the scripts that build
# their payloads. This is deliberately a static check: it does not download,
# build, or start anything, so it can run before a release tag exists.
#
#   sh scripts/check-package-contracts.sh
set -eu

LC_ALL=C
export LC_ALL

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

checks=0
failures=0

pass() {
	checks=$((checks + 1))
	printf 'ok - %s\n' "$1"
}

fail() {
	checks=$((checks + 1))
	failures=$((failures + 1))
	printf 'not ok - %s\n' "$1" >&2
}

trim() {
	sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# field_value FILE KEY returns a top-level YAML scalar or inline list.
field_value() {
	awk -v key="$2" '
		/^[A-Za-z_][A-Za-z0-9_-]*:/ {
			name = $1
			sub(/:$/, "", name)
			if (name == key) {
				sub(/^[^:]*:[[:space:]]*/, "")
				print
				exit
			}
		}
	' "$1" | tr -d '\r'
}

# runtime_value FILE KEY returns one field from the runtime block.
runtime_value() {
	awk -v key="$2" '
		/^runtime:[[:space:]]*$/ {
			inside = 1
			next
		}
		/^[^[:space:]#]/ {
			inside = 0
		}
		inside && $1 == key ":" {
			sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
			print
			exit
		}
	' "$1" | tr -d '\r'
}

assert_eq() {
	label=$1
	expected=$2
	actual=$3
	if [ "$actual" = "$expected" ]; then
		pass "$label ($actual)"
	else
		fail "$label (expected '$expected', got '$actual')"
	fi
}

assert_contains() {
	label=$1
	file=$2
	needle=$3
	if grep -Fq -- "$needle" "$file"; then
		pass "$label"
	else
		fail "$label (missing '$needle' in $file)"
	fi
}

assert_absent() {
	label=$1
	file=$2
	needle=$3
	if grep -Fq -- "$needle" "$file"; then
		fail "$label (found '$needle' in $file)"
	else
		pass "$label"
	fi
}

assert_matches() {
	label=$1
	file=$2
	pattern=$3
	if grep -Eq -- "$pattern" "$file"; then
		pass "$label"
	else
		fail "$label (missing pattern '$pattern' in $file)"
	fi
}

assert_text_contains() {
	label=$1
	text=$2
	needle=$3
	if printf '%s\n' "$text" | grep -Fq -- "$needle"; then
		pass "$label"
	else
		fail "$label (missing '$needle')"
	fi
}

printf 'package contract checks: %s\n\n' "$ROOT"

# Every runtime package must name a non-root account and an executable that its
# build script actually stages. The nginx manifest intentionally leaves the
# user to the unit configuration, so a missing user is not itself a failure;
# a declared root account is.
runtime_packages=0
for manifest in apps/*/manifest.yaml.tmpl; do
	[ -f "$manifest" ] || continue
	grep -q '^runtime:' "$manifest" || continue

	runtime_packages=$((runtime_packages + 1))
	app=${manifest#apps/}
	app=${app%/manifest.yaml.tmpl}
	build="apps/$app/build.sh"
	user=$(runtime_value "$manifest" user | trim)
	executable=$(runtime_value "$manifest" executable | trim)

	if [ -n "$user" ]; then
		normalized_user=$(printf '%s' "$user" | tr '[:upper:]' '[:lower:]' | tr -d '"')
		case "$normalized_user" in
		root | 0 | 0:0)
			# The one exception, named rather than described: FTP chroots into
			# the account's home and hands the worker to that uid, and pure-ftpd
			# cannot do either without privilege. The manifest has to carry the
			# justification, or the exception is just a hole.
			if [ "$app" = pure-ftpd ] && grep -q 'chroot' "$manifest"; then
				pass "$app runs as root: FTP chroot/setuid, justified in the manifest"
			else
				fail "$app runtime.user must not be root (got '$user')"
			fi
			;;
		*)
			pass "$app runtime.user is non-root ($user)"
			;;
		esac
	else
		pass "$app declares no runtime.user (not root)"
	fi

	case "$executable" in
	sbin/*)
		# A series package stages its executable in the shared PHP builder, not
		# in its own five-line wrapper. Look wherever the build actually says.
		build_sources=$build
		if grep -qF 'apps/lib/php-fpm-build.sh' "$build"; then
			build_sources="$build apps/lib/php-fpm-build.sh"
		fi
		if [ ! -f "$build" ]; then
			fail "$app runtime.executable is $executable but $build is missing"
		elif grep -hF "\"\$stage/$executable\"" $build_sources |
			grep -Eq '(^|[[:space:]])(cat >|cp[[:space:]])'; then
			pass "$app build.sh stages runtime.executable ($executable)"
		else
			fail "$app runtime.executable $executable is not produced by $build"
		fi
		;;
	*)
		fail "$app runtime.executable must be a path under sbin/ (got '$executable')"
		;;
	esac
done
[ "$runtime_packages" -gt 0 ] || fail 'no runtime packages found'

# PostgreSQL: a PHP/MySQL-shaped mistake here made the database source point at
# a binary that does not exist and advertised it as a MySQL server.
mariadb=apps/mariadb/manifest.yaml.tmpl
postgres=apps/postgresql/manifest.yaml.tmpl
redis=apps/redis/manifest.yaml.tmpl
assert_eq 'mariadb runtime.group' saopanel-db "$(runtime_value "$mariadb" group | trim)"
assert_eq 'postgresql runtime.group' saopanel-db "$(runtime_value "$postgres" group | trim)"
assert_eq 'postgresql runtime.user' postgres "$(runtime_value "$postgres" user | trim)"
assert_eq 'postgresql runtime.executable' sbin/postgres "$(runtime_value "$postgres" executable | trim)"
assert_eq 'postgresql capabilities' '[postgresql]' "$(field_value "$postgres" capabilities | trim)"
assert_eq 'redis runtime.user' redis "$(runtime_value "$redis" user | trim)"
assert_eq 'redis runtime.group' saopanel-db "$(runtime_value "$redis" group | trim)"
assert_eq 'redis runtime.executable' sbin/redis "$(runtime_value "$redis" executable | trim)"
assert_eq 'redis runtime_directory' saopanel/redis "$(runtime_value "$redis" runtime_directory | trim)"
assert_eq 'redis data_dir' true "$(runtime_value "$redis" data_dir | trim)"
assert_eq 'redis capabilities' '[redis]' "$(field_value "$redis" capabilities | trim)"
assert_contains 'redis declares no HTTP port' "$redis" 'ports: []'
assert_contains 'redis keeps its data on uninstall' "$redis" '/opt/saopanel/data/redis'
assert_contains 'redis keeps the web root on uninstall' "$redis" '/opt/saopanel/www'
assert_contains 'redis keeps site configuration on uninstall' "$redis" '/opt/saopanel/state/site-conf'
assert_contains 'redis keeps certificates on uninstall' "$redis" '/opt/saopanel/state/certs'

if grep -q 'MariaDB' apps/postgresql/release.sh; then
	fail 'postgresql release.sh still names MariaDB'
else
	pass 'postgresql release.sh does not name MariaDB'
fi

if grep -q 'MariaDB\|PostgreSQL' apps/redis/release.sh; then
	fail 'redis release.sh names another database package'
else
	pass 'redis release.sh is independent of the database packages'
fi

# MariaDB: the panel is a socket-authenticated saopanel account, not root. The
# group ownership is what prevents www-php from using that management session.
mariadb_build=apps/mariadb/build.sh
assert_contains 'mariadb initialises root with socket auth' "$mariadb_build" \
	'--auth-root-authentication-method=socket'
assert_contains 'mariadb gives the mysql service account a socket admin' "$mariadb_build" \
	'--auth-root-socket-user=mysql'
assert_absent 'mariadb does not initialise root with a network password' "$mariadb_build" \
	'--auth-root-authentication-method=normal'
assert_contains 'mariadb creates the saopanel socket account' "$mariadb_build" \
	"CREATE USER IF NOT EXISTS 'saopanel'@'localhost' IDENTIFIED VIA unix_socket"
assert_contains 'mariadb grants saopanel management rights' "$mariadb_build" \
	"GRANT ALL PRIVILEGES ON *.* TO 'saopanel'@'localhost' WITH GRANT OPTION"
assert_contains 'mariadb creates the mysql socket account' "$mariadb_build" \
	"CREATE USER IF NOT EXISTS 'mysql'@'localhost' IDENTIFIED VIA unix_socket"
assert_contains 'mariadb forces root to socket auth' "$mariadb_build" \
	"ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket"
assert_contains 'mariadb removes network mysql accounts' "$mariadb_build" \
	"DROP USER IF EXISTS 'mysql'@'%'"
assert_contains 'mariadb applies the management init file' "$mariadb_build" \
	'--init-file="$init_sql"'
assert_contains 'mariadb keeps new socket files group-only' "$mariadb_build" 'umask 007'
assert_contains 'mariadb gives the socket directory to saopanel-db' "$mariadb_build" \
	'chgrp saopanel-db "$RUN"'
assert_contains 'mariadb makes the socket directory setgid' "$mariadb_build" \
	'chmod 2770 "$RUN"'
assert_contains 'mariadb narrows the socket file to group-only' "$mariadb_build" \
	'chmod 0770 "$RUN/mysqld.sock"'
assert_contains 'mariadb overrides the host skip-networking' "$mariadb_build" \
	'--skip-networking=0'
assert_contains 'mariadb binds the TCP listener to loopback' "$mariadb_build" \
	'--bind-address=127.0.0.1'
assert_contains 'mariadb keeps the configured TCP port' "$mariadb_build" \
	'--port="$PORT"'
assert_contains 'mariadb smoke logs in as saopanel' "$mariadb_build" 'su saopanel'
assert_contains 'mariadb smoke logs in as mysql' "$mariadb_build" '-umysql'
# MariaDB's unix_socket plugin compares OS and DB account names. The
# auth-root-socket-user flag adds mysql@localhost; it does not alias root.
# These assertions pin the three boundaries the package must prove.
assert_contains 'mariadb smoke proves root@localhost from OS root' "$mariadb_build" \
	'"$stage/rootfs/usr/bin/mariadb" --socket="$sock" -uroot'
assert_contains 'mariadb smoke rejects root from OS mysql' "$mariadb_build" \
	'OS user mysql can log in as MariaDB root instead of mysql@localhost'
assert_contains 'mariadb smoke rejects root from OS saopanel' "$mariadb_build" \
	'OS user saopanel can log in as MariaDB root'
assert_contains 'mariadb smoke rejects mysql from OS saopanel' "$mariadb_build" \
	'OS user saopanel can log in as MariaDB mysql'
assert_contains 'mariadb smoke rejects mysql from OS root' "$mariadb_build" \
	'OS user root can log in as MariaDB mysql'
assert_contains 'mariadb smoke rejects www-php socket access' "$mariadb_build" 'su www-php'
assert_contains 'mariadb smoke checks root over TCP' "$mariadb_build" '-h127.0.0.1'
# A server-side TCP refusal proves the listener is reachable; a transport
# failure does not. Pin both sides of the probe's case statement.
assert_contains 'mariadb smoke accepts access-denied TCP rejection' "$mariadb_build" \
	'Access denied'
assert_contains 'mariadb smoke accepts host-not-allowed TCP rejection' "$mariadb_build" \
	'is not allowed to connect'
assert_contains 'mariadb smoke accepts 1130 TCP rejection' "$mariadb_build" '1130'
assert_contains 'mariadb smoke rejects TCP transport failure' "$mariadb_build" "Can't connect"
assert_contains 'mariadb smoke rejects 2002 transport failure' "$mariadb_build" 'ERROR 2002'
accept_line=$(grep -nF -- 'is not allowed to connect' "$mariadb_build" | head -1 | cut -d: -f1)
reject_line=$(grep -nF -- "Can't connect" "$mariadb_build" | head -1 | cut -d: -f1)
if [ -n "$accept_line" ] && [ -n "$reject_line" ] && [ "$accept_line" -lt "$reject_line" ]; then
	pass 'mariadb smoke checks server rejection before transport failure'
else
	fail 'mariadb smoke must check server rejection before transport failure (accept_line='"${accept_line:-?}"', reject_line='"${reject_line:-?}"')'
fi
assert_contains 'mariadb smoke waits for the TCP listener' "$mariadb_build" \
	'MariaDB TCP listener is not reachable'
assert_contains 'mariadb smoke creates the socket group' "$mariadb_build" \
	'addgroup -S saopanel-db'
assert_contains 'mariadb smoke creates the OS panel account' "$mariadb_build" \
	'adduser -S -D -H -G saopanel-db saopanel'
assert_contains 'mariadb stale pid is checked against /proc cmdline' "$mariadb_build" \
	'/proc/$pid/cmdline'
assert_contains 'mariadb stale pid must name this package mariadbd' "$mariadb_build" \
	'"$ROOT/rootfs/usr/libexec-mariadb/mariadbd"'
assert_contains 'mariadb stale pid accepts the packaged wrapper path' "$mariadb_build" \
	'"$ROOT/rootfs/usr/bin/mariadbd"'
assert_contains 'mariadb refuses start only for its own live mariadbd' "$mariadb_build" \
	'mariadbd_belongs_here "$old_pid"'

# PostgreSQL: local peer auth and an explicit socket group/permission replace
# trust and root/postgres panel credentials.
postgres_build=apps/postgresql/build.sh
assert_contains 'postgresql initdb uses peer local auth' "$postgres_build" \
	'--auth-local=peer'
assert_absent 'postgresql does not trust local peers' "$postgres_build" \
	'--auth-local=trust'
assert_contains 'postgresql keeps host auth at scram-sha-256' "$postgres_build" \
	'--auth-host=scram-sha-256'
assert_matches 'postgresql initdb creates the saopanel superuser' "$postgres_build" \
	'initdb.*-U saopanel'
assert_contains 'postgresql restricts socket permissions' "$postgres_build" \
	'unix_socket_permissions=0770'
assert_contains 'postgresql gives the socket to saopanel-db' "$postgres_build" \
	'unix_socket_group=saopanel-db'
assert_contains 'postgresql keeps new socket files group-only' "$postgres_build" 'umask 007'
assert_contains 'postgresql gives the socket directory to saopanel-db' "$postgres_build" \
	'chgrp saopanel-db "$RUN"'
assert_contains 'postgresql makes the socket directory setgid' "$postgres_build" \
	'chmod 2770 "$RUN"'
assert_contains 'postgresql smoke logs in as saopanel' "$postgres_build" 'su saopanel'
assert_contains 'postgresql smoke rejects www-php socket access' "$postgres_build" 'su www-php'
assert_contains 'postgresql smoke rejects the postgres role' "$postgres_build" '-U postgres'
assert_contains 'postgresql smoke creates the socket group' "$postgres_build" \
	'addgroup -S saopanel-db'
assert_contains 'postgresql smoke creates the OS panel account' "$postgres_build" \
	'adduser -S -D -H -G saopanel-db saopanel'

# The installed PostgreSQL tree is full of absolute symlinks created by
# postgresql-common. They cannot resolve inside the package root, and copying
# /usr/bin wholesale also drags in every busybox applet. The build must resolve
# the real server directory and refuse to archive any remaining symlink.
assert_contains 'postgresql resolves the real server directory' "$postgres_build" \
	'readlink -f'
assert_contains 'postgresql scans the rootfs for symlinks' "$postgres_build" \
	'find "$stage/rootfs" -type l'
assert_contains 'postgresql dereferences PostgreSQL payload symlinks' "$postgres_build" \
	'cp -L "$target" "$link"'
assert_contains 'postgresql drops unrelated rootfs symlinks' "$postgres_build" \
	'rm -f "$link"'
assert_contains 'postgresql refuses to package a symlinked rootfs' "$postgres_build" \
	'symlinks.remaining'
assert_contains 'postgresql asserts the package boundary is symlink-free' "$postgres_build" \
	'symlinks.final'
assert_contains 'postgresql exits when symlinks remain' "$postgres_build" \
	'rootfs still contains symlinks; refusing to package'
assert_contains 'postgresql verifies staged wrapper binaries' "$postgres_build" \
	'usr/libexec/postgresql$PGVER/$bin'
assert_contains 'postgresql keeps the compile-time libexec layout' "$postgres_build" \
	'usr/libexec/postgresql$PGVER'
assert_contains 'postgresql keeps the libc locale provider' "$postgres_build" \
	'--locale-provider=libc'
assert_contains 'postgresql copies the ICU data tree' "$postgres_build" \
	'cp -a /usr/share/icu "$stage/rootfs/usr/share/icu"'
assert_contains 'postgresql exports packaged ICU data' "$postgres_build" \
	'ICU_DATA="$ROOT/rootfs/usr/share/icu/ICU_DATA_NAME"'
assert_contains 'postgresql stages the psql wrapper' "$postgres_build" \
	'cat >"$stage/sbin/psql"'
assert_contains 'postgresql asserts the psql wrapper' "$postgres_build" \
	'for bin in "$stage/sbin/postgres" "$stage/sbin/psql"'
assert_contains 'postgresql stages psql, pg_dump and pg_restore' "$postgres_build" \
	'for tool in psql pg_dump pg_restore; do'
assert_contains 'postgresql copies clients through /usr/bin with cp -L' "$postgres_build" \
	'cp -L "/usr/bin/$tool" "$stage/rootfs/usr/bin/$tool"'
assert_contains 'postgresql fails when a required client is absent' "$postgres_build" \
	'$tool is missing from postgresql16-client'
assert_contains 'postgresql verifies client exports are regular executables' "$postgres_build" \
	'[ -L "$staged" ]'
assert_contains 'postgresql wraps pg_dump and pg_restore with the bundled loader' "$postgres_build" \
	'for client in pg_dump pg_restore; do'
assert_contains 'postgresql asserts pg_dump and pg_restore wrappers' "$postgres_build" \
	'"$stage/sbin/pg_dump" "$stage/sbin/pg_restore"'
assert_contains 'postgresql smoke-runs pg_dump and pg_restore wrappers' "$postgres_build" \
	'"$stage/sbin/$client" --version'
assert_contains 'postgresql asserts dict_snowball is packaged' "$postgres_build" \
	'usr/lib/postgresql$PGVER/dict_snowball.so'
dynamic_path_uses=$(grep -cF 'dynamic_library_path="$LIBDIR"' "$postgres_build" || true)
if [ "$dynamic_path_uses" -ge 2 ]; then
	pass 'postgresql sets dynamic_library_path for initdb and postgres'
else
	fail "postgresql must set dynamic_library_path twice (got '$dynamic_path_uses')"
fi

# The runtime directory setup is what makes the socket usable by the panel
# without opening it to www-php. Pin the helper and its call, and pin the
# database service account's supplementary group as well.
assert_contains 'mariadb defines prepare_runtime_dir' "$mariadb_build" \
	'prepare_runtime_dir() {'
assert_matches 'mariadb calls prepare_runtime_dir at start' "$mariadb_build" \
	'^prepare_runtime_dir$'
assert_contains 'mariadb adds mysql to saopanel-db' "$mariadb_build" \
	'addgroup mysql saopanel-db'
assert_contains 'postgresql defines prepare_runtime_dir' "$postgres_build" \
	'prepare_runtime_dir() {'
assert_matches 'postgresql calls prepare_runtime_dir at start' "$postgres_build" \
	'^prepare_runtime_dir$'
assert_contains 'postgresql adds postgres to saopanel-db' "$postgres_build" \
	'addgroup postgres saopanel-db'

for build in "$mariadb_build" "$postgres_build"; do
	app=${build#apps/}
	app=${app%/build.sh}
	if grep -Eq '^[[:space:]]*(adduser|addgroup|usermod)[^#]*(www-php[^#]*saopanel-db|saopanel-db[^#]*www-php)' "$build"; then
		fail "$app must not add www-php to saopanel-db"
	else
		pass "$app keeps www-php out of saopanel-db"
	fi
done

# Redis: a service package with its own account, AOF persistence and a
# group-only management socket. The TCP listener is loopback-only and is not
# advertised as an HTTP service.
redis_build=apps/redis/build.sh
assert_contains 'redis build stages the server wrapper' "$redis_build" \
	'cat >"$stage/sbin/redis"'
assert_contains 'redis build stages the client wrapper' "$redis_build" \
	'cat >"$stage/sbin/redis-cli"'
assert_contains 'redis build stages the packaged server binary' "$redis_build" \
	'rootfs/usr/libexec-redis/redis-server'
assert_contains 'redis build uses the packaged client' "$redis_build" \
	'rootfs/usr/libexec-redis/redis-cli'
assert_contains 'redis build initialises AOF' "$redis_build" 'appendonly yes'
assert_contains 'redis build uses everysec AOF fsync' "$redis_build" 'appendfsync everysec'
assert_contains 'redis build binds TCP to loopback' "$redis_build" 'bind 127.0.0.1'
assert_contains 'redis build requires a runtime password' "$redis_build" \
	'requirepass $password'
assert_contains 'redis build generates 32 random bytes' "$redis_build" \
	'od -An -N32 -tx1 /dev/urandom'
assert_contains 'redis build creates the password file' "$redis_build" 'redis.pass'
assert_contains 'redis build restricts the password file' "$redis_build" \
	'chmod 0600 "$pending"'
assert_contains 'redis build keeps the password in the environment' "$redis_build" \
	'REDISCLI_AUTH'
assert_contains 'redis build reads the password into REDISCLI_AUTH' "$redis_build" \
	'REDISCLI_AUTH=$(cat "$PASS_FILE")'
assert_contains 'redis build does not put the password in argv' "$redis_build" \
	'exec "$ROOT/rootfs/usr/bin/redis-cli" "$@"'
assert_absent 'redis build does not use redis-cli -a' "$redis_build" ' -a '
assert_contains 'redis build checks password file ownership and mode' "$redis_build" \
	'pass_meta=$(stat -c'
assert_contains 'redis build checks config mode' "$redis_build" \
	'conf_mode=$(stat -c'
assert_contains 'redis build sets the socket permission' "$redis_build" 'unixsocketperm 770'
assert_contains 'redis build makes the runtime directory setgid' "$redis_build" \
	'chmod 2770 "$RUN"'
assert_contains 'redis build gives the runtime directory to saopanel-db' "$redis_build" \
	'chgrp saopanel-db "$RUN"'
assert_contains 'redis build narrows the socket to group-only' "$redis_build" \
	'chmod 0770 "$RUN/redis.sock"'
assert_contains 'redis build creates the redis smoke account' "$redis_build" \
	'adduser -S -D -H -G redis redis'
assert_contains 'redis build puts redis in saopanel-db' "$redis_build" \
	'addgroup redis saopanel-db'
assert_contains 'redis build keeps www-php out of saopanel-db' "$redis_build" \
	'must not be a member of saopanel-db'
assert_contains 'redis build auto-authenticates the client wrapper' "$redis_build" \
	'SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" PING'
assert_contains 'redis build proves www-php cannot dial the socket' "$redis_build" \
	'su www-php'
assert_contains 'redis build tests PING' "$redis_build" 'PING'
assert_contains 'redis build rejects unauthenticated TCP' "$redis_build" \
	'NOAUTH|Authentication required|invalid password'
assert_contains 'redis build tests explicit AUTH' "$redis_build" \
	'AUTH did not return OK followed by PONG'
assert_contains 'redis build prevents www-php reading the password' "$redis_build" \
	'www-php can read the Redis password file'
assert_contains 'redis build keeps the password across restart' "$redis_build" \
	'password changed across restart'
assert_contains 'redis build tests SAVE' "$redis_build" \
	'-s "$sock" SAVE'
assert_contains 'redis build tests persistence after restart' "$redis_build" \
	'did not survive restart'
assert_contains 'redis build checks AOF exists' "$redis_build" 'appendonlydir'
assert_contains 'redis build checks loopback listener' "$redis_build" \
	'not loopback-only'
assert_contains 'redis build tests config without starting the service' "$redis_build" \
	'--test-config'
assert_contains 'redis build skips the persistent service in config test' "$redis_build" \
	'--test-config left a persistent socket behind'
assert_absent 'redis manifest does not contain a runtime password' "$redis" 'requirepass'
assert_absent 'redis manifest does not name the password file' "$redis" 'redis.pass'
assert_absent 'redis manifest does not contain a runtime auth variable' "$redis" 'REDISCLI_AUTH'
if grep -Eq '^[[:space:]]*requirepass[[:space:]]+[0-9a-f]{64}' "$redis_build"; then
	fail 'redis build hardcodes a password'
else
	pass 'redis build does not hardcode a password'
fi

# phpMyAdmin: the vhost may listen only on loopback. The panel is expected to
# put an authenticated HTTPS reverse proxy in front of it, so the config
# template must agree on the public prefix the panel serves.
phpmyadmin_build=apps/phpmyadmin/build.sh
phpmyadmin_manifest=apps/phpmyadmin/manifest.yaml.tmpl
phpmyadmin_config=$(awk '
	!inside && index($0, "cat >\"$stage/conf/config.inc.php.tmpl\"") {
		inside = 1
		next
	}
	inside && $0 == "PHP" {
		exit
	}
	inside {
		print
	}
' "$phpmyadmin_build")
if [ -z "$phpmyadmin_config" ]; then
	fail 'phpmyadmin config.inc.php.tmpl block not found in build.sh'
else
	phpmyadmin_config_active=$(printf '%s\n' "$phpmyadmin_config" |
		grep -vE '^[[:space:]]*(//|#)' || true)
	assert_text_contains 'phpmyadmin config template pins the /phpmyadmin/ prefix' \
		"$phpmyadmin_config_active" "\$cfg['PmaAbsoluteUri'] = '/phpmyadmin/';"
fi
assert_eq 'phpmyadmin manifest kind' files \
	"$(field_value "$phpmyadmin_manifest" kind | trim)"
assert_eq 'phpmyadmin manifest ports' '[8081]' \
	"$(field_value "$phpmyadmin_manifest" ports | trim)"
assert_eq 'phpmyadmin manifest requires' '[web-server, php83_fpm, mysql]' \
	"$(field_value "$phpmyadmin_manifest" requires | trim)"
assert_eq 'phpmyadmin manifest has no runtime block' '' \
	"$(grep -E '^runtime:' "$phpmyadmin_manifest" || true)"
phpmyadmin_render_to=$(grep -E '^[[:space:]]+to:' "$phpmyadmin_manifest" |
	head -1 | sed -e 's/^[[:space:]]*to:[[:space:]]*//' | tr -d '\r')
assert_eq 'phpmyadmin render target' 'payload/config.inc.php' "$phpmyadmin_render_to"
assert_contains 'phpmyadmin removes the shipped payload config' "$phpmyadmin_build" \
	'rm -rf "$stage/payload/setup" "$stage/payload/config.inc.php" "$stage/payload/.git"'

phpmyadmin_vhost=$(awk '
	!inside && index($0, "cat >\"$stage/conf/nginx/phpmyadmin.conf\"") {
		inside = 1
		next
	}
	inside && $0 == "CONF" {
		exit
	}
	inside {
		print
	}
' "$phpmyadmin_build")

if [ -z "$phpmyadmin_vhost" ]; then
	fail 'phpmyadmin vhost block not found in build.sh'
else
	listen_lines=$(printf '%s\n' "$phpmyadmin_vhost" |
		grep -E '^[[:space:]]*listen[[:space:]]' || true)
	listen_count=$(printf '%s\n' "$listen_lines" | awk 'NF { count++ } END { print count + 0 }')
	if [ "$listen_count" -eq 1 ] &&
		printf '%s\n' "$listen_lines" |
			grep -Eq '^[[:space:]]*listen[[:space:]]+127\.0\.0\.1:8081;[[:space:]]*$'; then
		pass 'phpmyadmin nginx vhost listens only on 127.0.0.1:8081'
	else
		fail 'phpmyadmin nginx vhost must listen only on 127.0.0.1:8081'
		printf '    listen_count=%s\n' "$listen_count" >&2
		printf '%s\n' "$listen_lines" | sed 's/^/    /' >&2
	fi
fi

# The panel's nginx has to include the per-app vhost directory, otherwise a
# files package can install cleanly and still never be reachable.
nginx_conf=$(awk '
	!inside && index($0, "cat >\"$stage/conf/nginx.conf\"") {
		inside = 1
		next
	}
	inside && $0 == "CONF" {
		exit
	}
	inside {
		print
	}
' apps/nginx/build.sh)
nginx_http=$(printf '%s\n' "$nginx_conf" | awk '
	/^http[[:space:]]*\{/ {
		inside = 1
		next
	}
	inside && /^\}/ {
		exit
	}
	inside {
		print
	}
')
if [ -z "$nginx_conf" ]; then
	fail 'nginx managed config block not found in build.sh'
elif [ -z "$nginx_http" ]; then
	fail 'nginx managed config has no http block'
else
	nginx_http_active=$(printf '%s\n' "$nginx_http" |
		grep -vE '^[[:space:]]*#' || true)
	assert_text_contains 'nginx http block loads app-provided vhosts' "$nginx_http_active" \
		'include /opt/saopanel/apps/*/current/conf/nginx/*.conf;'
fi

# Wiring. A package that builds but cannot be released is a package the store
# never sees, and one whose release script drifted away from the shared body is
# a rule that has to be fixed in every copy again. Everything below is about the
# path from a tag to a published manifest, not about the payload itself.
wiring_packages=0
for dir in apps/*/; do
	[ -f "${dir}manifest.yaml.tmpl" ] || continue
	app=${dir#apps/}
	app=${app%/}
	wiring_packages=$((wiring_packages + 1))

	if [ ! -f "${dir}build.sh" ]; then
		fail "$app has no build.sh"
	else
		pass "$app has a build script"
	fi
	if [ ! -f "${dir}release.sh" ]; then
		fail "$app has no release.sh"
		continue
	fi
	assert_contains "$app release.sh renders through the shared body" \
		"${dir}release.sh" 'lib/release.sh'

	# The manifest names the version in dist/<app>-version-<arch>.txt, which only
	# exists because the build wrote it. A series build may delegate that write
	# to the shared PHP builder, but only if it is the app's own APP_ID that the
	# builder is handed: a wrapper that sets the wrong id publishes one package's
	# version under another package's name.
	if grep -qF "${app}-version-" "${dir}build.sh"; then
		pass "$app build reports its own version"
	elif grep -qF "APP_ID=${app}" "${dir}build.sh" && {
		grep -qF '${APP_ID}-version-' "${dir}build.sh" ||
			{ grep -qF 'apps/lib/php-fpm-build.sh' "${dir}build.sh" &&
				grep -qF '${APP_ID}-version-' apps/lib/php-fpm-build.sh; }
	}; then
		pass "$app build reports its own version (through APP_ID)"
	else
		fail "$app build does not write dist/${app}-version-<arch>.txt"
	fi

	wf=$(grep -rlsF "tags: ['${app}-v*']" .github/workflows/ | head -1)
	if [ -z "$wf" ]; then
		fail "$app has no workflow triggered by ${app}-v*"
		continue
	fi
	pass "$app is released by ${wf##*/}"
	# App workflows are triggers and inputs only. A copy of the build body in
	# one of them is how the R2 mirror ended up uploading nginx tarballs under
	# three other apps' names.
	assert_contains "$app workflow calls the shared build" "$wf" \
		'uses: ./.github/workflows/build-package.yml'
	assert_contains "$app workflow names its package" "$wf" "app: ${app}"
	assert_absent "$app workflow carries no release loop of its own" "$wf" \
		'for f in dist/'
done
[ "$wiring_packages" -ge 12 ] || fail "expected at least 12 wired packages, found $wiring_packages"

# The shared body is the only place that talks to the release: it must run the
# contract check, render from the tarballs it built, publish only on a tag, and
# mirror the app it was asked for rather than one hardcoded name.
shared=.github/workflows/build-package.yml
assert_contains 'shared build runs the package contracts' "$shared" \
	'uses: ./.github/workflows/contracts.yml'
assert_contains 'shared build publishes only for a tag' "$shared" \
	"if: startsWith(github.ref, 'refs/tags/')"
assert_contains 'shared build mirrors the app it was given' "$shared" \
	'dist/${{ inputs.app }}-*-linux-*.tar.gz'
assert_absent 'shared build mirrors no hardcoded app' "$shared" 'dist/nginx-'
# One base per package, named in one place. An input naming a base would let CI
# build on an image the build.sh beside it does not pin.
assert_absent 'shared build takes no base image input' "$shared" 'base_image:'

# Versions are app identities here: the installer puts one prefix and one unit
# per id, so two PHP series have to be two packages. Each series' build has to
# name its own series and each manifest has to describe that series' paths.
for spec in "php-fpm 83" "php84-fpm 84" "php85-fpm 85"; do
	set -- $spec
	php_app=$1
	series=$2
	assert_contains "${php_app} build selects PHP ${series}" "apps/${php_app}/build.sh" \
		"PHP_SERIES=${series}"
	assert_contains "${php_app} manifest runs the ${series} pool" \
		"apps/${php_app}/manifest.yaml.tmpl" "{prefix}/etc/php${series}/php-fpm.conf"
	assert_contains "${php_app} manifest owns its unit" \
		"apps/${php_app}/manifest.yaml.tmpl" "unit: saopanel-${php_app}"
	assert_contains "${php_app} advertises its series" \
		"apps/${php_app}/manifest.yaml.tmpl" "php${series}_fpm"
done
# 8.3.36's tags keep the standalone recipe that produced them; 8.3.37 is a new
# upstream version and therefore a new build series, which is when a package is
# allowed to change shape.
assert_contains 'php-fpm is a series package from 8.3.37 on' \
	apps/php-fpm/build.sh 'apps/lib/php-fpm-build.sh'
assert_contains 'php-fpm advertises its series' \
	apps/php-fpm/manifest.yaml.tmpl 'php83_fpm'

# Every base image is pinned to a digest: a tag can be re-pointed, and the
# checksums in these manifests are only meaningful if the bytes behind them were
# produced by the toolchain that was reviewed.
for build in apps/*/build.sh; do
	app=${build#apps/}
	app=${app%/build.sh}
	if grep -q '^kind: files' "apps/${app}/manifest.yaml.tmpl"; then
		pass "$app has no base image (files package)"
		continue
	fi
	base=$(grep -o 'alpine:[0-9.]*@sha256:[a-f0-9]*' "$build" | head -1)
	if [ -z "$base" ]; then
		fail "$app pins no digest-bearing alpine base"
	else
		pass "$app pins its own base (${base%:*})"
	fi
done

# A series can only be built on a base that ships it: 8.4 exists from 3.21, 8.5
# from 3.23. This is the constraint the per-package base exists to express.
case "$(grep -o 'alpine:[0-9.]*' apps/php85-fpm/build.sh | head -1)" in
alpine:3.23 | alpine:3.24 | alpine:3.25) pass 'php85-fpm is built on a base that ships 8.5' ;;
*) fail "php85-fpm needs alpine 3.23 or newer, got $(grep -o 'alpine:[0-9.]*' apps/php85-fpm/build.sh | head -1)" ;;
esac
case "$(grep -o 'alpine:[0-9.]*' apps/php84-fpm/build.sh | head -1)" in
alpine:3.2[1-9]) pass 'php84-fpm is built on a base that ships 8.4' ;;
*) fail "php84-fpm needs alpine 3.21 or newer, got $(grep -o 'alpine:[0-9.]*' apps/php84-fpm/build.sh | head -1)" ;;
esac

# Alpine 3.23 ships no php85-opcache. A manifest that advertised it would be a
# capability the binary cannot deliver.
php85_caps=$(field_value apps/php85-fpm/manifest.yaml.tmpl capabilities | trim)
case "$php85_caps" in
*php85_opcache*)
	fail "php85-fpm must not advertise opcache (got '$php85_caps')"
	;;
*)
	pass "php85-fpm advertises no opcache ($php85_caps)"
	;;
esac
assert_contains 'php84-fpm still advertises opcache' \
	apps/php84-fpm/manifest.yaml.tmpl 'php84_opcache'
# phpMyAdmin's vhost points at the 8.3 socket. It must not be installable
# against a series whose socket is elsewhere.
assert_contains 'phpmyadmin still requires PHP 8.3' \
	apps/phpmyadmin/manifest.yaml.tmpl 'requires: [web-server, php83_fpm, mysql]'

# A package that ships its own musl rootfs has to point the bundled loader at
# it. Without that line the loader searches the host's /lib — a glibc machine —
# and refuses to start, which is a bug that only shows up on the customer's box.
for build in apps/*/build.sh apps/lib/php-fpm-build.sh; do
	grep -qF 'rootfs/usr' "$build" || continue
	app=${build#apps/}
	app=${app%/build.sh}
	assert_contains "$app points the bundled loader at its own libraries" \
		"$build" 'LD_LIBRARY_PATH='
done

# OpenResty ships the same binary Alpine does, which assumes a system install:
# the compiled error log, user and Lua paths are all absolute. The package has to
# undo each of those in the wrapper or the managed config, or a config test fails
# as root and every Lua request fails at runtime.
or_build=apps/openresty/build.sh
assert_contains 'openresty points the error log at the panel' "$or_build" \
	'-e "${SAOPANEL_OPENRESTY_ERROR_LOG'
assert_contains 'openresty overrides the compiled user for root runs' "$or_build" \
	'user saopanel;'
assert_contains 'openresty resolves lua from the package prefix' "$or_build" \
	"lua_package_path 'rootfs/usr/lib/nginx/lualib"
assert_contains 'openresty keeps its temp paths inside the prefix' "$or_build" \
	'client_body_temp_path tmp/client_body'
assert_contains 'openresty proves a lua request before publishing' "$or_build" \
	'lua-ok core=true'
assert_contains 'openresty advertises web-server' \
	apps/openresty/manifest.yaml.tmpl 'capabilities: [web-server'
assert_contains 'openresty advertises lua' \
	apps/openresty/manifest.yaml.tmpl 'stream, lua]'
if grep -q '^  user:' apps/openresty/manifest.yaml.tmpl; then
	fail 'openresty must run as the panel account, not name its own user'
else
	pass 'openresty runs as the panel account (no runtime.user)'
fi

# Node is a runtime, not a daemon: no unit of its own, and npm has to run
# through the bundled interpreter because its shebang is /usr/bin/env node.
node_build=apps/node24/build.sh
assert_contains 'node24 ships npm through the bundled interpreter' "$node_build" \
	'npm-cli.js'
assert_contains 'node24 refuses a missing npm tree' "$node_build" \
	'the bundled npm tree is missing'
assert_contains 'node24 proves an ES module runs' "$node_build" 'app.mjs'
assert_contains 'node24 advertises its series' \
	apps/node24/manifest.yaml.tmpl 'capabilities: [node24_runtime, node24_npm]'
assert_contains 'node24 starts nothing on install' \
	apps/node24/manifest.yaml.tmpl 'services: []'
assert_contains 'node24 names the account site processes run as' \
	apps/node24/manifest.yaml.tmpl 'user: www-node'

# Pure-FTPd: virtual accounts, no anonymous login, chrooted sessions, and a
# passive range the panel has to open. The daemon is the one root service here,
# asserted above; these are the properties that keep that acceptable.
ftp_build=apps/pure-ftpd/build.sh
assert_contains 'pure-ftpd disables anonymous login' "$ftp_build" '-E -A -j'
assert_contains 'pure-ftpd chroots every session' "$ftp_build" '-A'
assert_contains 'pure-ftpd authenticates from its own database' "$ftp_build" 'puredb:'
assert_contains 'pure-ftpd declares a passive range' "$ftp_build" '-p "$PASSIVE"'
assert_contains 'pure-ftpd ships the account tool' "$ftp_build" 'pure-pw'
assert_contains 'pure-ftpd proves anonymous is refused' "$ftp_build" \
	'accepted an anonymous login'
assert_contains 'pure-ftpd manifest keeps FTP off the HTTP probe' \
	apps/pure-ftpd/manifest.yaml.tmpl 'ports: []'
assert_contains 'pure-ftpd owns an account database' \
	apps/pure-ftpd/manifest.yaml.tmpl 'data_dir: true'
assert_contains 'pure-ftpd advertises its capability' \
	apps/pure-ftpd/manifest.yaml.tmpl 'capabilities: [ftp]'

# memcached: no data directory (nothing survives a restart), no declared port
# (the installer probes with HTTP, and a cache answers its own protocol).
assert_contains 'memcached manifest keeps its listener off the probe' \
	apps/memcached/manifest.yaml.tmpl 'ports: []'
assert_absent 'memcached manifest promises no data directory' \
	apps/memcached/manifest.yaml.tmpl 'data_dir: true'
assert_contains 'memcached binds loopback only' apps/memcached/build.sh '-l 127.0.0.1'
assert_contains 'memcached disables UDP' apps/memcached/build.sh '-U 0'

# publish.sh pushes the branch the contract check watches. It used to default to
# `main` while contracts.yml watched `master`, so the push that carries a
# release also skipped the check on it.
publish_branch=$(grep -oE 'BRANCH=\$\{BRANCH:-[A-Za-z0-9._/-]+\}' apps/publish.sh |
	head -1 | sed -e 's/.*:-//' -e 's/}$//')
contracts_branch=$(grep -oE '^[[:space:]]*branches: \[[A-Za-z0-9._/-]+\]' \
	.github/workflows/contracts.yml | head -1 | sed -e 's/.*\[//' -e 's/\]$//')
assert_eq 'publish.sh pushes the branch contracts.yml watches' \
	"$contracts_branch" "$publish_branch"

# A cross-arch leg skips the database smoke test, but not the proof that the
# payload it just packaged runs there at all. The loader/binary check has to sit
# before the skip, or arm64 ships bytes nobody ever executed.
for build in apps/mariadb/build.sh apps/postgresql/build.sh apps/redis/build.sh; do
	app=${build#apps/}
	app=${app%/build.sh}
	assert_contains "$app proves the payload loads on this architecture" \
		"$build" 'version_out=$('
	load_line=$(grep -nF 'version_out=$(' "$build" | head -1 | cut -d: -f1)
	skip_line=$(grep -nF 'if [ "${SKIP_SMOKE:-0}" = "1" ]' "$build" | head -1 | cut -d: -f1)
	if [ -n "$load_line" ] && [ -n "$skip_line" ] && [ "$load_line" -lt "$skip_line" ]; then
		pass "$app runs the loader proof before the smoke test can be skipped"
	else
		fail "$app must run the loader proof before the smoke test is skipped"
	fi
done

# The manifest is read by another repository's loader, so its shape has to be
# written down and checked here. A version rendered without quotes is a YAML
# number: PostgreSQL's 17.6 would arrive at the panel as a float, not a string.
for manifest in apps/*/manifest.yaml.tmpl; do
	assert_contains "version placeholder is quoted in $(basename "$(dirname "$manifest")")" \
		"$manifest" 'version: "<version>"'
done

assert_contains 'the rendered manifest has a schema' \
	schema/manifest.schema.json '"$schema"'
if command -v python3 >/dev/null 2>&1; then
	if python3 -m json.tool schema/manifest.schema.json >/dev/null 2>&1; then
		pass 'schema/manifest.schema.json is valid JSON'
	else
		fail 'schema/manifest.schema.json is not valid JSON'
	fi
else
	fail 'python3 is needed to check schema/manifest.schema.json'
fi
assert_contains 'the schema ships a worked example' schema/examples/nginx.yaml 'id: nginx'

# The release path runs both gates: the manifest is validated before it is
# published, and the package is installed the way the panel installs it.
shared_build=.github/workflows/build-package.yml
assert_contains 'the release validates the rendered manifest' "$shared_build" \
	'scripts/validate-manifests.sh'
assert_contains 'the release installs the package before publishing it' "$shared_build" \
	'scripts/install-smoke.sh'
assert_contains 'the validator is runnable' scripts/validate-manifests.sh \
	'jsonschema'
assert_contains 'the install smoke has a dry-run mode' scripts/install-smoke.sh \
	'--dry-run'

# Documentation that the repository can be operated from.
assert_contains 'the support matrix exists' docs/VERSIONS.md 'Alpine'
assert_contains 'third-party licences are inventoried' THIRD_PARTY_LICENSES.md 'licen'
assert_contains 'the README points at the support matrix' README.md 'docs/VERSIONS.md'
assert_contains 'the README points at the licence inventory' README.md 'THIRD_PARTY_LICENSES.md'

# The build number is written in two files per app. nginx's release script once
# passed no BUILD to its build script, so a bumped number rebuilt the default one
# and the release then looked for a tarball that was never produced.
for build in apps/*/build.sh; do
	app=${build#apps/}
	app=${app%/build.sh}
	[ -f "apps/$app/release.sh" ] || continue
	build_num=$(sed -n 's/^BUILD=${BUILD:-\([^}]*\)}$/\1/p' "$build" | head -1)
	release_num=$(sed -n 's/^BUILD=${BUILD:-\([^}]*\)}$/\1/p' "apps/$app/release.sh" | head -1)
	if [ -z "$build_num" ] || [ -z "$release_num" ]; then
		fail "$app does not declare its build number in both build.sh and release.sh"
	else
		assert_eq "$app build number" "$build_num" "$release_num"
	fi
done


# nginx's managed config writes its pid and the five temp paths inside the
# prefix. A tarball without those directories installs and then fails its own
# config test, which is exactly what the install gate found.
assert_contains 'nginx ships the directories its config writes into' \
	apps/nginx/build.sh 'run tmp manifest.json'
assert_contains 'nginx creates them in the staged tree' \
	apps/nginx/build.sh '"$stage/run" "$stage/tmp"'
assert_contains 'openresty ships the same directories' \
	apps/openresty/build.sh 'sbin rootfs conf test.conf run tmp manifest.json'


printf '\n%d checks, %d failed\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
