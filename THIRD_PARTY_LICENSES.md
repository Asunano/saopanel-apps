# Third-party licences

This repository publishes tarballs that contain other people's software. This
file records, per package id, which upstream project is redistributed, which
licence that project uses, whether the licence text is inside the published
artefact, and what the redistribution therefore obliges.

The repository itself has no `LICENSE` file (and no `COPYING` or `NOTICE`) as of
2026-12-03. Nothing here grants a licence to the packaging scripts, the manifests
or the workflow files in this repository; only the upstream terms below apply,
and only to the upstream bytes named in each row.

"Text in artefact" is not a guess about what upstream ships. It is what the
build stages: each `apps/<package>/build.sh` ends with an explicit `tar -C
"$stage" -czf ...` member list, and no build script copies a file by licence
name (`LICENSE`, `COPYING`, `COPYRIGHT`, `NOTICE`) into `$stage` (checked with a
grep over `apps/*/build.sh` and `apps/lib/*.sh`). The one artefact that does
carry a licence text carries it incidentally: `phpmyadmin` copies the upstream
release tree wholesale, and that tree has a `LICENSE` at its top level.

## Inventory

| package id | upstream project | licence | text in artefact | obligation that follows |
| --- | --- | --- | --- | --- |
| `nginx` | nginx 1.31.9 (nginx.org) | BSD-2-Clause | no: tarball is `sbin/nginx`, `conf/*`, `test.conf`, `manifest.json` | reproduce the copyright notice and the two-clause licence in the materials shipped with the binary |
| `openresty` | OpenResty 1.31.9.1 | BSD-2-Clause | no: `sbin`, `rootfs`, `conf`, `test.conf`, `run`, `tmp`, `manifest.json` | same attribution duty for OpenResty's `COPYRIGHT`, which also carries the notices of the bundled components |
| `node24` | Node.js 24.22.3 | MIT | no: `sbin`, `rootfs`, `manifest.json`; the build copies `/lib`, `/usr/lib`, the node binary and the npm tree, none of which holds the upstream `LICENSE` | reproduce the MIT copyright and permission notice |
| `php-fpm` | PHP 8.3.37 | PHP-3.01; the package as a whole is recorded as `PHP-3.01 BSD-3-Clause LGPL-2.0-or-later MIT Zend-2.0` | no: `sbin`, `rootfs`, `etc`, `manifest.json` | PHP-3.01 clause 2 (notice in the materials) and clause 6 (retain "This product includes PHP software, freely available from ...") |
| `php84-fpm` | PHP 8.4.28 | PHP-3.01, same aggregate | no: same shape as `php-fpm` | same as `php-fpm` |
| `php85-fpm` | PHP 8.5.13 | PHP-3.01, aggregate plus `Apache-2.0` | no: same shape as `php-fpm` | same as `php-fpm`, plus Apache-2.0 notice retention for the part recorded under it |
| `mariadb` | MariaDB 10.11.18 | GPL-2.0-or-later | no: `sbin`, `rootfs`, `manifest.json` | GPLv2 section 3: ship the licence text and either the corresponding source or a written offer valid for three years |
| `postgresql` | PostgreSQL 16.14 | PostgreSQL licence | no: `sbin`, `rootfs`, `manifest.json` | retain the copyright notice and the permission notice in the materials |
| `redis` | Redis 7.2.9 | BSD-3-Clause | no: `sbin`, `rootfs`, `manifest.json` | reproduce the three-clause notice (no endorsement by the Redis name) |
| `memcached` | memcached 1.6.42 | BSD-3-Clause | no: `sbin`, `rootfs`, `manifest.json` | reproduce the three-clause notice |
| `pure-ftpd` | Pure-FTPd 1.0.54 | ISC | no: `sbin`, `rootfs`, `manifest.json` | reproduce the copyright notice and the permission text |
| `phpmyadmin` | phpMyAdmin 5.2.2 | GPL-2.0-only | **yes**: `payload/LICENSE` (the upstream archive is copied wholesale; only `setup/`, `config.inc.php` and `.git` are removed) | GPLv2: the licence travels with the binary, but section 3 still wants the corresponding source or a written offer, and section 6 forbids extra restrictions. Alpine records its own 5.2.3 package as `GPL-2.0-only AND MIT AND BSD-2-Clause`, so the payload also carries MIT/BSD components; that split was not re-checked for 5.2.2 |

### What the PHP site set adds (sao-r2)

`sao-r2` grew the three PHP packages from the frame to the site set. The `.so`
files themselves are PHP-3.01 like the rest of PHP, with two exceptions
(`pecl-igbinary` is BSD-3-Clause, and every `php<series>-pecl-*` package
records only PHP-3.01). What is new is the libraries and programs that `apk`
brings in under them, taken from the same pinned base's index:

| component | Alpine licence | obligation that follows |
| --- | --- | --- |
| `imagemagick`, `imagemagick-libs`, `imagemagick-jpeg`, `imagemagick-webp` | ImageMagick | the ImageMagick licence requires its notice to accompany the redistribution; it is not inside the tarball, so the materials around it have to carry it |
| `libjpeg-turbo` | BSD-3-Clause AND IJG AND Zlib | reproduce the IJG notice, which differs from the BSD one |
| `libwebp`, `libzip`, `libmemcached` | BSD-3-Clause | reproduce the three-clause notice |
| `libsasl` | BSD-3-Clause-Attribution AND BSD-4-Clause | the attribution clause and the advertising clause are both live |
| `libpq` | PostgreSQL | retain the copyright and permission notice |
| `libxslt` | X11 | reproduce the X11 notice |
| `gettext-libs` | GPL-3.0-or-later AND LGPL-2.1-or-later AND MIT | only the library is shipped (the `gettext` tools package is not installed, and `/usr/bin` is never staged), so the LGPL route applies: the shipped `.so` plus a source offer for it |

None of these are copied with their licence text into `$stage`: the build copies
`/lib`, `/usr/lib` and the PHP tree, so every row above carries the same "text
in artefact: no" answer as the rest of the file, and the same duty to reproduce
the notice in the materials shipped beside the binary.

Three points differ from what is often assumed for these projects, and each
turns on a version rather than on the project:

* Redis 7.2.9 is **BSD-3-Clause**, not AGPLv3 or RSALv2. The relicensing came
  later: the same Alpine index that records `redis 7.2.9-r0` as `BSD-3-Clause`
  records `redis 8.8.0-r0` on 3.24 as `AGPL-3.0-only OR SSPL-1.0`, and
  redis.io/legal lists the RSAL v1 and RSAL v2 agreements. A future base move
  that takes Redis 8.x would add a source-availability obligation this package
  does not have today.
* Pure-FTPd is **ISC**, which is the licence text in its own `COPYING`, not a
  BSD variant.
* php.net's licence page describes PHP-3.01 as applying to "old versions of
  PHP software (such as versions 8.5 and earlier)" and names a superseding PHP
  License 4 (BSD-3-Clause) for new works. The packages here are 8.3, 8.4 and
  8.5 and Alpine records them under `PHP-3.01`; whether a given 8.x point
  release is meant to be read under 3.01 or 4 was not resolved here, so the row
  above keeps Alpine's field.

## Bundled components that no package id names

These ship inside a package but are not the package's headline upstream. They are
listed because their terms are not the same as the row they travel in.

| component | ships in | licence | text in artefact | note |
| --- | --- | --- | --- | --- |
| npm 11.12.1 | `node24` (`rootfs/usr/lib/node_modules/npm`) | Artistic-2.0 | no | different licence from Node's MIT; the npm tree is shipped unmodified |
| OpenSSL 3.5.10 | `nginx` (statically linked) | Apache-2.0 | no | Apache-2.0 section 4 wants a licence copy and NOTICE retention |
| zlib 1.3.2 | `nginx` (statically linked) | Zlib | no | attribution in materials |
| Alpine base libraries | every `rootfs` package (`musl`, `libevent`, `libsodium`, `libicu`, `ncurses`, ...) | not inventoried | no | copied wholesale by `cp -aL /lib/. /usr/lib/.`; each carries its own licence |

## Verification status

Licence identity was checked against the project's own publication or against
Alpine's package metadata, never from memory. Column two names the source that
was actually read on 2026-12-03.

| package | licence read from | result |
| --- | --- | --- |
| `nginx` | nginx.org/LICENSE (text: two `Redistributions` clauses, no "Neither the name" clause) | BSD-2-Clause confirmed |
| `openresty` | `COPYRIGHT` at tag v1.31.9.1; Alpine 3.24 `openresty 1.31.9.1-r0` `L:BSD-2-Clause` | BSD-2-Clause confirmed |
| `node24` | Node `LICENSE` at v24.22.3 (MIT permission text); Alpine 3.24 `nodejs 24.22.3-r0` `L:MIT`; `npm 11.12.1-r0` `L:Artistic-2.0` | MIT for Node, Artistic-2.0 for npm, confirmed |
| `php-fpm` | php.net/license/3_01.txt; Alpine 3.24 `php83 8.3.37-r0` `L:` field | PHP-3.01 and the aggregate confirmed |
| `php84-fpm` | Alpine 3.24 `php84 8.4.28-r0` `L:` field | same aggregate confirmed |
| `php85-fpm` | Alpine 3.24 `php85 8.5.13-r0` `L:` field (adds `Apache-2.0`) | confirmed |
| `mariadb` | MariaDB `COPYING` at tag mariadb-10.11.18 (GPLv2 text); Alpine 3.20 `mariadb 10.11.18-r0` `L:GPL-2.0-or-later` | confirmed, with `-or-later` taken from Alpine's field |
| `postgresql` | postgresql.org/about/licence/; Alpine 3.20 `postgresql16 16.14-r0` `L:PostgreSQL` | confirmed |
| `redis` | Redis `COPYING` at tag 7.2.9 (three-clause text); Alpine 3.20 `redis 7.2.9-r0` `L:BSD-3-Clause` | confirmed |
| `memcached` | memcached `COPYING` at tag 1.6.42 (Danga Interactive, three clauses); Alpine 3.24 `memcached 1.6.42-r0` `L:BSD-3-Clause` | confirmed |
| `pure-ftpd` | Pure-FTPd `COPYING` at tag 1.0.54 (ISC permission text); Alpine 3.24 `pure-ftpd 1.0.54-r0` `L:ISC` | confirmed |
| `phpmyadmin` | `LICENSE` inside the published `phpMyAdmin-5.2.2-all-languages.tar.gz` (GPLv2 text); `composer.json` at tag RELEASE_5_2_2 says `"license": "GPL-2.0-only"` | confirmed, `-only` rather than `-or-later` |

## What is not verified

* **The upstream support windows** of nginx, OpenResty, MariaDB 10.11, Redis 7.2,
  memcached 1.6, Pure-FTPd 1.0.54 and phpMyAdmin 5.2. No dated end-of-life
  statement from the project was obtained, so none is asserted. Node 24 is
  confirmed LTS, but its end-of-life date was not obtained either. The PHP and
  PostgreSQL dates in `docs/VERSIONS.md` are the two that were.
* **The transitive licence set.** The `rootfs` packages copy `/lib` and
  `/usr/lib` wholesale, so the shipped bytes include musl, libevent, libsodium,
  libicu, ncurses and whatever else those binaries link against. That set was
  not inventoried, and the rows above do not describe it.
* **The licence of the Alpine base image itself**, as distinct from the upstream
  projects built inside it.
* **Whether the Alpine packages install licence files under
  `/usr/share/licenses`.** This was not checked against the `.apk` contents; it
  does not change the table, because no build script copies `/usr/share/licenses`
  into `$stage`, so such a file could not reach an artefact either way.

## Gaps this inventory exposes

* There is no `LICENSE` file at the repository root, so the repository's own
  contents (scripts, manifests, workflow files) are unlicensed.
* Eleven of the twelve packages ship no licence text at all, and none of the
  attribution obligations above is met inside the tarball.
* The two GPLv2 packages (`mariadb`, `phpmyadmin`) ship no corresponding-source
  offer. phpMyAdmin at least carries its licence text in `payload/LICENSE`.
