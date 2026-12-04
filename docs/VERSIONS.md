# Versions and support

Every package here is built inside one digest-pinned Alpine release and carries
the upstream version that release ships. This file records the result: which base
each package sits on, when that base stops receiving security fixes, and which
upstream series is therefore ageing. Facts are stated as of 2026-12-03.

Two columns need a definition. **Upstream version** is the version the pinned
base actually carries, read from that base's APKINDEX (`P:`/`V:`), except where
the package builds from an upstream tarball (nginx) or from an upstream release
archive (phpMyAdmin); those two name the version in their `build.sh`. **Base
status today** is decided only by the base's EOL date against 2026-12-03: a base
whose EOL has passed is EOL, however well the package on top of it still works.

## Package matrix

| package id | upstream version | Alpine base | base released | base EOL | base status today |
| --- | --- | --- | --- | --- | --- |
| `nginx` | nginx 1.31.9 (built from source) | `alpine:3.20` | 2024-05-22 | 2026-04-01 | **EOL** |
| `openresty` | OpenResty 1.31.9.1 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `node24` | Node.js 24.22.3, npm 11.12.1 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `php-fpm` | PHP 8.3.37 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `php84-fpm` | PHP 8.4.28 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `php85-fpm` | PHP 8.5.13 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `mariadb` | MariaDB 10.11.18 | `alpine:3.20` | 2024-05-22 | 2026-04-01 | **EOL** |
| `postgresql` | PostgreSQL 16.14 | `alpine:3.20` | 2024-05-22 | 2026-04-01 | **EOL** |
| `redis` | Redis 7.2.9 | `alpine:3.20` | 2024-05-22 | 2026-04-01 | **EOL** |
| `memcached` | memcached 1.6.42 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `pure-ftpd` | Pure-FTPd 1.0.54 | `alpine:3.24` | 2026-06-09 | 2028-06-01 | supported |
| `phpmyadmin` | phpMyAdmin 5.2.2 | none (`kind: files`) | n/a | n/a | n/a |

`phpmyadmin` has no base because it is not built on one: it is the upstream
release archive plus a vhost and a config template, served by nginx and PHP-FPM.
Its PHP requirement is what pins it to the 8.3 series (see the windows table below).

## Alpine releases

| Alpine | released | EOL | status today (2026-12-03) | used by |
| --- | --- | --- | --- | --- |
| 3.20 | 2024-05-22 | 2026-04-01 | **EOL** | nginx, mariadb, postgresql, redis |
| 3.21 | not recorded here | 2026-11-01 | **EOL** | none |
| 3.22 | not recorded here | 2027-05-01 | supported | none |
| 3.23 | not recorded here | 2027-11-01 | supported | none |
| 3.24 | 2026-06-09 | 2028-06-01 | supported | openresty, node24, php-fpm, php84-fpm, php85-fpm, memcached, pure-ftpd |

Release dates for 3.21, 3.22 and 3.23 were not part of the verified set used
here, so they are left as "not recorded" rather than filled in.

## What this means

Four packages sit on `alpine:3.20`, whose security support ended on 2026-04-01:
nginx, mariadb, postgresql and redis. Two of them are databases, and their
runtime comes from that base: mariadb and postgresql each ship the base's musl
loader and the base's shared libraries (OpenSSL, and for PostgreSQL also ICU)
inside their own `rootfs/`, so a CVE fixed in those libraries after April 2026
reaches a customer only if the package is rebuilt on a newer base. Redis ships
the same base libraries and is in the same position. nginx is the exception:
its runtime libraries are compiled in and pinned by this repository (OpenSSL
3.5.10 LTS and zlib 1.3.2 since build sao-r6), so the 3.20 base only supplies
the compiler, and nginx's exposure is to whatever those two pins are, not to the
base's EOL. Nothing moves a published
package to a newer base on its own (see "Base images" in the README), so these
four are EOL until someone rebuilds them deliberately. Moving the base is not a
version-neutral act either: `alpine:3.24` carries MariaDB 11.8.10, Redis 8.8.0
and nginx 1.30.8, so a rebuild changes the upstream series, and for Redis the
licence with it (see `THIRD_PARTY_LICENSES.md`).

## Upstream series support windows

| series | packaged | support window | source | verified |
| --- | --- | --- | --- | --- |
| PHP 8.3 | 8.3.37 | active support ended 2025-12-31; security fixes until 2027-12-31 | php.net/supported-versions.php | yes, 2026-12-03 |
| PHP 8.4 | 8.4.28 | active support until 2026-12-31; security fixes until 2028-12-31 | php.net/supported-versions.php | yes, 2026-12-03 |
| PHP 8.5 | 8.5.13 | active support until 2027-12-31; security fixes until 2029-12-31 | php.net/supported-versions.php | yes, 2026-12-03 |
| PostgreSQL 16 | 16.14 | supported; final release 2028-11-09 | postgresql.org/support/versioning | yes, 2026-12-03 |
| Node.js 24 | 24.22.3 | LTS line, initial release 2025-05-06; no end-of-life date obtained | nodejs.org/en/about/previous-releases | partial: LTS status yes, EOL date **unverified** |
| Alpine 3.20 - 3.24 | see above | EOL dates in the tables above | endoflife.date, as supplied and not re-fetched here | yes |
| nginx 1.31 | 1.31.9 | no dated support window verified | - | **unverified** |
| OpenResty 1.31 | 1.31.9.1 | no dated support window verified | - | **unverified** |
| MariaDB 10.11 | 10.11.18 | no dated support window verified | - | **unverified** |
| Redis 7.2 | 7.2.9 | no dated support window verified | - | **unverified** |
| memcached 1.6 | 1.6.42 | no dated support window verified | - | **unverified** |
| Pure-FTPd 1.0.54 | 1.0.54 | no dated support window verified | - | **unverified** |
| phpMyAdmin 5.2 | 5.2.2 | no dated support window verified | - | **unverified** |

The one upstream window that has a visible packaging consequence is PHP 8.3:
`phpmyadmin` requires the `php83_fpm` capability and its vhost hardcodes
`/run/saopanel/php/php-fpm83.sock`, so phpMyAdmin inherits 8.3's security end
date of 2027-12-31 even though 8.4 and 8.5 are supported for a year and two
years longer. The PostgreSQL row is a series date, not a patch level: the base
carries 16.14 while the current 16.x minor is 16.16, so the package is behind on
point releases inside a supported series.

## How each row was checked

* Base: the `ALPINE_IMAGE` default in `apps/<package>/build.sh`, all of them
  `@sha256:` digest-pinned.
* Upstream version: `V:` in the APKINDEX of that pinned base, for the package
  the build installs (`mariadb`, `postgresql16`, `redis`, `memcached`,
  `nodejs`, `npm`, `openresty`, `php83`, `php84`, `php85`, `pure-ftpd`).
  `nginx` and `phpmyadmin` are not taken from the base: their `build.sh` names
  the version (`NGINX_VERSION=1.31.9`, `VERSION=5.2.2`).
* Package ids: the twelve directories under `apps/` that carry both a
  `build.sh` and a `manifest.yaml.tmpl`.
* PHP windows and the PostgreSQL date: fetched from the project pages listed in
  the table on 2026-12-03.

Two inconsistencies were visible while checking and are recorded here rather
than silently smoothed over:

* `apps/php84-fpm/manifest.yaml.tmpl` and `apps/php85-fpm/manifest.yaml.tmpl`
  describe their payload in the `summary` string as an "Alpine 3.23 rootfs",
  but both `build.sh` files pin `alpine:3.24`. The base column above follows
  `build.sh`, which is what the build actually uses.
* `apps/php85-fpm/build.sh` says in its header that "Alpine 3.23 ships this
  series without php85-opcache". The pin is 3.24; the claim about 3.23 was not
  re-checked here. `sao-r2` did measure what the module list of the built 8.5
  package contains, and it lists Zend OPcache: 8.5 compiles opcache into the
  interpreter and there is no separate package to install. What the series
  therefore lacks is the tuned `opcache.*` ini, not the module. See
  docs/PHP-EXTENSIONS.md, "The 8.5 opcache question", for what that leaves open.
