# saopanel-apps

Application packages for [saopanel](https://github.com/<org>/saopanel). Each app
is built inside a digest-pinned Alpine image, published as a tarball plus
SHA256SUMS, and described by a manifest. The panel never runs a package manager:
it downloads one of these tarballs, verifies the checksum, and manages the
service itself.

## Apps

| id | kind | what the package carries | runtime account |
| --- | --- | --- | --- |
| `nginx` | service | nginx compiled static (own zlib + OpenSSL) | `saopanel`, `CAP_NET_BIND_SERVICE` |
| `openresty` | service | OpenResty (nginx + LuaJIT) on an Alpine rootfs | `saopanel`, `CAP_NET_BIND_SERVICE` |
| `node24` | runtime | Node.js 24 + npm on an Alpine rootfs | `www-node` |
| `php-fpm` | service | PHP 8.3 FPM + CLI on an Alpine rootfs, 54 extensions (see [PHP extensions](docs/PHP-EXTENSIONS.md)) | `www-php` |
| `php84-fpm` | service | PHP 8.4 FPM, same shape | `www-php` |
| `php85-fpm` | service | PHP 8.5 FPM, same shape; opcache is compiled in, not packaged | `www-php` |
| `mariadb` | service | Alpine rootfs + first-start `install-db` wrapper | `mysql:saopanel-db` |
| `postgresql` | service | Alpine rootfs + first-start `initdb` wrapper | `postgres:saopanel-db` |
| `redis` | service | Alpine rootfs + AOF + generated password | `redis:saopanel-db` |
| `memcached` | service | Alpine rootfs + loopback-only wrapper | `memcached` |
| `pure-ftpd` | service | Alpine rootfs + virtual accounts (`pure-pw`) | `root` (see below) |
| `phpmyadmin` | `kind: files` | upstream payload + vhost + config template | none (served by nginx + php-fpm) |

Every one of them is described by `apps/<app>/manifest.yaml.tmpl` and built by
`apps/<app>/build.sh`.

### One id per series, not one id per app

The installer gives every id its own prefix (`/opt/saopanel/apps/<id>/current`)
and its own unit (`saopanel-<id>`), so **two versions of the same id cannot be
installed at once**. PHP 8.3 and 8.4 therefore have to be two packages, and they
are: `php-fpm` (8.3, the original id), `php84-fpm`, `php85-fpm`. A site chooses
one by pointing `fastcgi_pass` at that series' socket
(`/run/saopanel/php/php-fpm<series>.sock`).

`php-fpm` keeps its unversioned id because renaming it would move the prefix
and the unit of every machine that already has it installed. New series get the
versioned id.

Two consequences worth knowing:

* **Capabilities carry the series** (`php84_fpm`, `php85_fpm`, …), so a store
  entry that needs 8.4 cannot be satisfied by 8.5.
* **phpMyAdmin is pinned to 8.3**: its vhost hardcodes
  `unix:/run/saopanel/php/php-fpm83.sock` and its manifest requires
  `php83_fpm`. Installing phpMyAdmin installs PHP 8.3, whatever other series
  are present.

### PHP extensions

The extension set is fixed at build time: the panel downloads one tarball,
verifies its checksum and runs what is in it, and never invokes a package
manager. `sao-r2` therefore ships the set a site actually needs rather than the
minimum a framework can boot on — XMLReader/XMLWriter (phpspreadsheet, PHPUnit,
Nextcloud), exif (WordPress image handling), bcmath, PDO SQLite, Phar (so
`composer.phar` runs), the postgresql and redis/memcached clients this repo
already packages as services, apcu, imagick with a restrictive policy, and a
`sbin/php` CLI wrapper beside `sbin/php-fpm`.

Which extension is in which package, what each one is for, and what it takes to
add another: [docs/PHP-EXTENSIONS.md](docs/PHP-EXTENSIONS.md).

### Runtime packages and the web server

`node24` is the first package here that is not a service: a Node site is a
process the panel starts, so the package ships the interpreter, npm/npx and the
socket directory the process listens on, and its manifest has **no unit**
(`services: []`). The version is part of the id for the same reason the PHP
series are: one prefix per id, so Node 26 will be `node26`, not a second version
of `node24`.

`openresty` advertises `web-server` like nginx does, so either satisfies
phpMyAdmin's requirement — but the two cannot be installed on the same host,
because both bind 80 and 443. Which one a machine gets is the store's decision;
no manifest can express "not together with nginx".

OpenResty also needed the most packaging care of anything here: Alpine's binary
is built for a system install, with the error log at `/var/log/nginx`, the user
`nginx`, and `lua_package_path` pointing at absolute `/usr/lib/nginx/...` paths.
The package passes `-e` and (as root) `-g 'user saopanel;'` in the wrapper, sets
the Lua path and the five temp paths relative to `-p` in the managed config, and
its build answers a real Lua request through the bundled lualib before it
publishes — a config test alone would not have caught a missing `resty.core`.

### FTP

`pure-ftpd` is the one service here that runs as root, and the manifest says so
with its reason: binding port 21, chrooting each session into the account's home
and switching the worker to that account's uid are privileged operations.
Everything the wrapper can constrain is constrained — no anonymous login, chroot
everyone, a fixed passive range, connection limits — and the contract check
refuses root for every other package.

Accounts are **virtual** (`puredb`, created with the packaged `pure-pw`), not
system accounts: an FTP login is not a shell account. The package ships the
daemon, the account tool and an empty account database; creating accounts and
exposing the ports is the panel's job later. Port 21 and the passive range
30000-30009 are what a host firewall has to allow; the manifest declares no port
because the installer probes declared ports with HTTP and FTP is not HTTP.

The wrapper creates an empty database on first start, so the state every fresh
install is in has been tested. Everything the panel needs to add an account is
then:

    P=/opt/saopanel/apps/pure-ftpd/current
    $P/rootfs/usr/bin/pure-pw useradd <login> -f /opt/saopanel/data/pure-ftpd/pureftpd.passwd \
        -u <site-uid> -g <site-gid> -d /opt/saopanel/www/<site>
    $P/rootfs/usr/bin/pure-pw mkdb /opt/saopanel/data/pure-ftpd/pureftpd.pdb \
        -f /opt/saopanel/data/pure-ftpd/pureftpd.passwd

`useradd` needs the passwd file to exist (the wrapper makes it on first start),
and `mkdb` is what makes the new account visible without a restart. The daemon
must run as root: after a successful password check it calls `setgroups()`, and
a non-root process gets EPERM there and answers 421 to every login.

## Naming

    tag      <app>-v<version>-<build>
             php84-fpm-v8.4.27-sao-r1
    artefact <app>-<version>-<build>-linux-<arch>.tar.gz
    build    sao-r<n> — bump r for every rebuild of the same upstream version,
             never reuse one; a new upstream version restarts at r1.

The build number lives in one place per app, `apps/<app>/build.sh`, and the
release script passes its own value into that build rather than relying on the
default. A release whose tarball name and manifest disagree is refused, not
published — see `apps/lib/release.sh`.

Current state: nginx `sao-r6`, pure-ftpd `sao-r4`, openresty `sao-r3`, and
`sao-r2` for php-fpm (8.3.37), php84-fpm and php85-fpm. Everything else is
sao-r1.

## Base images

There is no single base image. Each package pins the Alpine release that ships
its series and whose image digest could actually be resolved, and nothing moves a
published package to a newer base unless it is being rebuilt for another reason
(a base change is a rebuild, so it needs a new build number and a new release).

| base | packages | why |
| --- | --- | --- |
| `alpine:3.20` | nginx, mariadb, postgresql, redis | what they were published on; moving them would also jump MariaDB to 11.4, PostgreSQL to 17 and Redis to 8.4 |
| `alpine:3.24` | php-fpm (8.3), php84-fpm, php85-fpm, memcached | the newest release whose image digest resolves here, and the one that carries the current PHP patches: 8.3.37, 8.4.28, 8.5.13 |

The constraint the per-package pin exists to express: 8.4 needs 3.21 or newer,
8.5 needs 3.23 or newer. `scripts/check-package-contracts.sh` fails if a series
is pinned to a base that cannot have it, and if any base lacks a `@sha256:`
digest.

CI reads that pin and re-resolves its digest on every run, so a retagged base
changes nothing and there is no second place to change. Moving a package
forward is a deliberate act: bump the digest in that `build.sh`, bump its build
number, and let CI prove the new base. Distro 3.25 ships the same PHP series,
but its Docker image did not resolve from the network this repository was
written on, so 3.24 is the newest base pinned here.

**PHP 8.5 has no opcache** on any base checked (3.23 through 3.25): Alpine does
not package `php85-opcache`, so `php85-fpm` ships without it and its manifest
does not advertise `php85_opcache`. 8.4 and 8.3 still have it.

**PHP 8.6 is not packaged here.** Alpine has no 8.6 in 3.24 or 3.25, and its only
copy today is in `edge/testing` (unstable staging, also without opcache). A
`php86-fpm` package would have to pin a rolling base and enable that repository,
which is a different reliability class from everything else in this repo. The
builder supports it when a stable base ships the series: add `apps/php86-fpm/`
with `PHP_SERIES=86` and that base.

## Building

    APP_ORG=<github-org> apps/php84-fpm/release.sh       # both arches, then the manifest

`apps/<app>/release.sh` builds every architecture, measures the tarballs it just
produced, and renders `dist/apps/<app>.yaml` with those checksums and sizes.
Nothing in the manifest is typed by hand: a checksum that is copied from
somewhere else is a checksum that will disagree with the bytes on the customer's
machine. The version is read from `dist/<app>-version-<arch>.txt`, which every
`build.sh` writes from the binary it just built — so a manifest cannot name a
version the tarball is not.

A single architecture is refused unless `--allow-partial` is passed, and that
flag exists for local drills only.

Re-rendering without building is how CI works, and how a manifest is repaired:

    APP_ORG=<github-org> apps/<app>/release.sh --from-existing

All release scripts are thin: the body they share is `apps/lib/release.sh`. The
new PHP series (8.4, 8.5) are thin too: the packaging they share is
`apps/lib/php-fpm-build.sh`. A rule about checksums, placeholders, missing
architectures or PHP paths is changed there, once.

`apps/php-fpm/build.sh` (8.3) joined that builder at 8.3.37. Until then it was a
standalone recipe, because its published build numbers (8.3.36 sao-r1 … r4) had
to stay reproducible byte for byte; a new upstream version starts a new build
series, which is exactly when a package is allowed to change shape. The old tags
keep the old recipe.

### The package contracts

    sh scripts/check-package-contracts.sh

A static check — it downloads nothing, builds nothing, starts nothing — that
compares what the manifests promise against what the build scripts and
workflows actually do: the staged executable, the runtime account and group,
socket permissions, loopback binding, the phpMyAdmin prefix, the nginx include
glob, each PHP series' own paths and capabilities, the version file a release
reads, the workflow that a tag triggers, and the branch the contract check
watches. It runs on every push to `master`, on every pull request that touches
`apps/**`, `scripts/**` or `.github/workflows/**`, and as a `workflow_call` job
inside every tag build, because a tag push does not trigger the branch check.

## Publishing

Releases are cut by pushing a tag. `.github/workflows/build-<app>.yml` is a
trigger and a handful of inputs; the build itself is
`.github/workflows/build-package.yml`: two architectures on x86 runners (arm64
under qemu, same bytes because every source is pinned by sha256 and the base
image by digest), the contracts check, then a manifest rendered from the
tarballs that were just built.

    REMOTE_URL=git@github.com:<org>/saopanel-apps.git apps/publish.sh
    APP=php84-fpm TAG=php84-fpm-v8.4.27-sao-r1 apps/publish.sh

`publish.sh` refuses a dirty tree (the tag would not describe what is on disk)
and a tag it cannot find, then pushes the branch and the tag. With `TAG` unset
it uses the newest `<app>-v*` tag rather than inventing one.

A mirror to R2 runs when `R2_ENABLED=true` and the `R2_*` secrets exist, so a
blocked GitHub still installs.

### What CI proves per architecture

The native leg builds and runs the package. Where a package says so
(`smoke_skip_arch: arm64`), the cross-arch leg skips the server smoke test: an
emulated `install-db`/`initdb` takes longer than the job allows. What it does
not skip is the part architecture actually breaks — the wrapper, the bundled musl
loader and the packaged binary load and report their own version — so an arm64
tarball is never bytes that were never executed.

## Layout of a package

    nginx        sbin/nginx conf/nginx.conf conf/mime.types conf/fastcgi_params
                 test.conf manifest.json
    openresty    sbin/openresty conf/nginx.conf conf/mime.types conf/fastcgi_params
                 test.conf rootfs/ manifest.json
    node24       sbin/node sbin/npm sbin/npx rootfs/ manifest.json
    php*-fpm     sbin/php sbin/php-fpm rootfs/ etc/php<series>/ manifest.json
    mariadb      sbin/mariadb rootfs/ manifest.json
    postgresql   sbin/postgres sbin/psql sbin/pg_dump sbin/pg_restore
                 rootfs/ manifest.json
    redis        sbin/redis sbin/redis-cli rootfs/ manifest.json
    memcached    sbin/memcached rootfs/ manifest.json
    pure-ftpd    sbin/pure-ftpd rootfs/ manifest.json
    phpmyadmin   payload/ conf/config.inc.php.tmpl conf/nginx/phpmyadmin.conf
                 manifest.json

`sbin/` always holds the executable the manifest names in `runtime.executable`
or the wrapper that starts the service; `rootfs/` is a runtime payload, not a
machine root — no package manager, no shell. `manifest.json` reports the
id/version/build/arch of the build itself, which is what `--from-existing`
verifies against.

## Networks that cannot reach the sources

`build.sh` fetches its sources and verifies each against a pinned sha256. These
overrides exist for hosts that cannot reach them, and none of them weakens the
check:

    SRC_DIR=/path/to/tarballs   # use openssl-3.3.2.tar.gz etc. from here, no network
    SOURCES_MIRROR=https://…    # base URL serving the pinned tarballs under their
                                # upstream names; the last retry goes here
    APK_MIRROR=https://mirrors.aliyun.com   # apk mirror; packages stay signature-checked
    ALPINE_IMAGE=docker.m.daocloud.io/library/alpine:3.23@sha256:469c9ea4…

The digest is the same on every registry (it hashes the manifest list, not a
tag), so a mirror is only a different route to the same bytes.

## Support and licensing

`docs/VERSIONS.md` records each package's upstream version and Alpine base, the
base's end-of-life date, and which series is therefore ageing.
`THIRD_PARTY_LICENSES.md` records the licence of every bundled upstream, whether
its text ships inside the tarball, and which items could not be verified.
