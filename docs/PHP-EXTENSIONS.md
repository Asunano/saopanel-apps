# PHP extensions

A PHP package here is one tarball with a fixed set of extensions inside it. The
panel does not install extensions: it downloads the tarball, checks the
checksum, unpacks it and runs the wrapper in it. This file records what each
series carries, why each extension is there, and what it takes to add or remove
one.

## What is in the package

Three groups. The first two are `.so` files under
`rootfs/usr/lib/php<series>/modules/` with a matching `etc/php<series>/conf.d/`
ini each; the third is compiled into the interpreter itself and cannot be
removed without rebuilding PHP.

**Compiled in** — from `php83 -m` on the pinned base, no package needed:

    Core date filter hash json libxml pcre random readline Reflection SPL
    standard zlib

**The frame** — the pool and the stack application code needs before a framework
starts:

| extension | why it is here |
| --- | --- |
| `opcache` | 8.3 and 8.4 install it as a package; 8.5 compiles it into the interpreter — see the 8.5 note below |
| `curl` `openssl` | every installer, HTTP client and payment SDK |
| `mbstring` `intl` `iconv` | UTF-8 and locale handling; frameworks refuse to boot without `mbstring` |
| `dom` `simplexml` `xml` `pdo` `mysqlnd` | the XML and database floor |
| `mysqli` `pdo_mysql` | mysql and mariadb, both of which this repo packages |
| `sqlite3` | SQLite itself (PDO's driver is separate, see below) |
| `gd` | thumbnails: JPEG, PNG, WebP, AVIF and FreeType, from the base's libgd |
| `zip` `fileinfo` `tokenizer` `session` `ctype` `sodium` | required by essentially every framework and by WP |

**The site set** — added in `sao-r2`, each entry because something people
actually deploy asks for it by name. With it `php -m` lists 54 modules on 8.3
and 56 on 8.5 (which adds `lexbor` and `uri`):

| extension | what requires it |
| --- | --- |
| `xmlreader` `xmlwriter` | phpspreadsheet 5.x and PHPUnit declare `ext-xmlreader`/`ext-xmlwriter`; Nextcloud's system requirements list XMLReader and XMLWriter |
| `exif` | WordPress and Nextcloud read EXIF to orient uploaded photos; without it uploads come out sideways and the WP site-health page reports it missing |
| `bcmath` | `moneyphp/money` and most money/elective e-commerce packages declare `ext-bcmath`; Nextcloud recommends it |
| `pdo_sqlite` | `sqlite3.so` alone gives PDO no SQLite driver |
| `phar` | `composer.phar`, `wp-cli` and `phpunit.phar` are phars; without it the packaged `php` cannot run them |
| `pgsql` `pdo_pgsql` | `postgresql` is packaged here as a service — without these, PHP cannot use it |
| `pecl-redis` | `redis` is packaged here as a service; this is its client |
| `pecl-memcached` | the same for `memcached` |
| `pecl-igbinary` | serializer for both clients; halves the bytes a cached object occupies |
| `pecl-apcu` | the userland object cache WordPress and Nextcloud plugins expect |
| `pecl-imagick` | recommended by WordPress and Nextcloud for image work; `gd` still covers the common case. Comes with the `imagemagick-jpeg` and `imagemagick-webp` coders — Alpine splits the coders out and the extension's own dependency does not pull them, so without those two lines imagick would have no JPEG at all |
| `pcntl` `posix` | queue workers and long-running CLI scripts |
| `sockets` | libraries that open sockets instead of going through curl |
| `gettext` | i18n in older CMSes |
| `xsl` | XSLT-based templating |
| `soap` | legacy payment and ERP integrations |

`msgpack` and `mysqlnd` appear in `php -m` without being named here: `apk`
pulls them in as dependencies of the memcached and mysqli clients. They are not
advertised as capabilities, because a capability has to describe something this
package promises, and a dependency can disappear in the next Alpine rebuild.

## Why the set is fixed at build time

The panel's install path is: download one tarball, verify its sha256, unpack it
into a version directory, point `current/` at it, start the unit. It never runs
a package manager, and the rootfs it ships carries neither `apk` nor a shell. An
"install extension" button would therefore have to grow one of those back, and
would immediately face four problems:

* **Dependency closure.** `imagick.so` needs `libMagickCore`/`libMagickWand`,
  `pdo_pgsql` needs `libpq`, `intl` needs three ICU libraries. At build time
  `apk` resolves that and the build copies all of `/usr/lib`; at runtime nothing
  does.
  The `pdo` and `mysqlnd` modules already in this package are here because `apk`
  pulled them in, not because a build line names them.
* **Nothing verifies the bytes.** Every `.so` in the tarball is covered by the
  tarball's checksum. A downloaded one is not, and the process that loads it is
  the one running site code.
* **ABI.** A `.so` is bound to the `ZEND_MODULE_API_NO` of the series it was
  compiled against; 8.3's `imagick.so` in an 8.4 tree either refuses to load or
  crashes a worker.
* **Upgrades.** `current/` is a symlink to a version directory. Anything written
  into the tree by hand is in the *old* directory after an upgrade and silently
  stops being used.

Adding an extension to the package is one line of `apk` and one line of
verification, and every user of the next build gets it. That is the intended
path.

## Adding an extension

`apps/lib/php-fpm-build.sh` is the only file that needs to change for all three
series:

1. add `"php${SERIES}-<pkg>"` to the `apk add` list;
2. add the module name to the verification loop below it — that loop is what
   stops a manifest from advertising a capability the binary cannot deliver;
3. add the name to the `extensions` array in the `manifest.json` heredoc, and
   the corresponding `php<series>_<ext>` to `capabilities` in the three
   `apps/php*-fpm/manifest.yaml.tmpl`;
4. bump `BUILD` in `apps/<app>/build.sh` and `apps/<app>/release.sh` (`sao-r2`
   → `sao-r3`). The payload changed, so it is a new build series — re-tagging
   would leave two different tarballs claiming the same name and checksum;
5. `sh scripts/check-package-contracts.sh` and build.

Some extensions do not ship an ini of their own or need a directive beside the
`extension=` line (`opcache` is configured in the generated `php.ini`,
`imagick` needs the policy path — see below).

## Turning one off

Two things to know before editing a tree by hand:

* Every ini in `etc/php<series>/conf.d/` is copied from the Alpine package at
  build time. Commenting out `extension=...` there and reloading
  (`systemctl reload saopanel-php-fpm`, `reload_signal: USR2`) works today, and
  stops working at the next upgrade, when `current/` points at a new tree.
* A tree that has been edited is no longer the tree the checksum describes. If
  the panel ever needs per-site extension switches, the durable shape is a
  second scan directory the package does not own — the wrapper sets
  `PHP_INI_SCAN_DIR` to one path today, and `PHP_INI_SCAN_DIR` takes a
  colon-separated list — with the state in `/opt/saopanel/state/` (the directory
  the manifests already `keep`) rendered by the panel. The `.so` still comes
  from the tarball; only the switch is runtime state.

## ImageMagick: three paths and a policy

ImageMagick is the one dependency here that assumes a chroot. Its coders are
loadable modules under `/usr/lib/ImageMagick-<version>/modules-Q16HDRI/coders`,
and that path, the filter path and the config directory are all compiled in as
absolutes. This package is not a chroot — it is a tree under
`/opt/saopanel/apps/<id>/current` — so on the target those paths do not exist,
and imagick would load, list itself in `php -m`, and then fail every image — the
tarball carries 125 coder modules that nothing would find. The build resolves
the versioned directory once and both wrappers export:

    MAGICK_CONFIGURE_PATH     $ROOT/etc/php<series>/ImageMagick
    MAGICK_CODER_MODULE_PATH  $ROOT/rootfs/usr/lib/ImageMagick-<version>/modules-Q16HDRI/coders
    MAGICK_FILTER_MODULE_PATH $ROOT/rootfs/usr/lib/ImageMagick-<version>/modules-Q16HDRI/filters

`MAGICK_CODER_MODULE_PATH` **replaces** the compiled-in path rather than adding
to it, which is why the build's last check encodes a JPEG through the packaged
wrapper instead of trusting `php -m`: with a wrong path the coder table comes up
empty and nothing else in the build notices.

The policy is the other half. ImageMagick reads `policy.xml` from
`MAGICK_CONFIGURE_PATH` at class init, and with no policy file it permits every
coder and every delegate — for a process decoding uploads from strangers that is
the MVG/MSL execution row plus the URL coders (SSRF). The package ships a
deliberately restrictive file at `etc/php<series>/ImageMagick/policy.xml`: all
delegates refused, the executing and remote coders refused, resource ceilings
close to `php.ini`'s `memory_limit`.

Three consequences worth knowing before loosening it:

* the delegate binaries (ghostscript, ffmpeg, libheif's tooling) are not in the
  package, so PDF, PS and HEIC did not work before either — refusing them
  removes no functionality that existed, and a site that needs them needs the
  delegate package plus a policy edit;
* `clear_env = yes` in the pool drops the wrapper's environment before workers
  start, which is why the pool config declares the three `env[...]` lines
  itself. Setting them only in the wrapper would leave the web workers with no
  policy and no coders while the CLI had both;
* Alpine splits ImageMagick's coders into `imagemagick-jpeg`, `-webp`, `-tiff`,
  `-heic`, `-svg`, `-pdf` and friends, and `php<series>-pecl-imagick` does not
  depend on any of them. This package takes `-jpeg` and `-webp` (what a site
  actually generates); the others are a one-line addition each if a site needs
  them.

## The 8.5 opcache question

Alpine ships no `php85-opcache` **package** on any base this repo pins, which is
what the build and the manifest comments say — and that much is still true.
`sao-r2` measured what the module list actually contains, and the conclusion
those comments draw from it does not hold:

    $ sbin/php -m | grep -i opcache
    Zend OPcache
    $ ls rootfs/usr/lib/php85/modules/opcache.so
    no opcache.so

opcache in 8.5 is **compiled into the interpreter**, not shipped as a shared
module, so the package has it whether or not a package exists. What it does not
have is the tuning `php.ini` the other series get: the build deletes the
`opcache.*` lines when there is no opcache package to install, so 8.5 runs on
PHP's defaults (128M shared memory instead of the 32M the other series ask for).

Nothing here is wrong at runtime — the defaults are sane — but two things are
now known to be inaccurate and are left for a deliberate decision rather than
folded into an extension change:

* `php85-fpm` can advertise `php85_opcache` (the binary delivers it), and
  `scripts/check-package-contracts.sh:722` asserts the opposite;
* `php85-fpm` should get the same `opcache.memory_consumption` the other series
  set, which means the `sed` that removes those lines has to become a probe
  (`php85 -m | grep -q 'Zend OPcache'`) instead of a per-version switch.

## The CLI wrapper

`sbin/php` is the same shape as `sbin/php-fpm`: the bundled musl loader, the
bundled library path, the packaged ini directory and extension directory. Use it
for `composer`, `wp-cli`, `artisan` and cron jobs. It reads the same `php.ini`,
so the 128M `memory_limit` applies — composer on a large dependency tree wants
`-d memory_limit=-1`:

    P=/opt/saopanel/apps/php-fpm/current
    "$P/sbin/php" -v
    "$P/sbin/php" -m | grep imagick
    "$P/sbin/php" -d memory_limit=-1 composer.phar install
    "$P/sbin/php" "$P/…/composer.phar" --version
