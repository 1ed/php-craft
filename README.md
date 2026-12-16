# php-craft

Prebuilt PHP for Linux, made to be installed with [mise](https://mise.jdx.dev): one download instead of a compile, with lots of extensions.

Each release is one tarball with:

- `php`: the CLI, thread-safe (ZTS)
- `php-fpm`
- `frankenphp`: FrankenPHP with Caddy (plus the Mercure, Vulcain and cbrotli modules)
- Xdebug and PCOV as shared extensions, loaded but off by default

The binaries come from [static-php-cli](https://github.com/crazywhalecc/static-php-cli) `spc craft` with [`craft.yml`](craft.yml). All libraries are linked in statically and only glibc is linked dynamically, so they run on any x86_64 distribution with glibc 2.17 or newer, and they can still load `.so` extensions.

## Installation

Point mise's `php` tool at this repository:

```sh
mise tool-alias set php github:1ed/php-craft
```

Then install and use PHP like any other mise tool:

```sh
mise use --global php@8.5
php -v
```

Projects that pin PHP in `mise.toml` get these builds too:

```toml
[tools]
php = "8.5"
```

If you don't want to alias `php`, use the backend directly: `mise use github:1ed/php-craft@8.5`.

mise verifies the GitHub build attestation of each download automatically.

### Composer

Composer isn't bundled. Install it as a separate mise tool from its GitHub releases:

```toml
[tool_alias]
composer = "github:composer/composer"

[tools]
php = "8.5"
composer = { version = "latest", bin = "composer" }
```

Composer releases a single `composer.phar`, and `bin = "composer"` installs it as `composer`. Without that option, only a `composer.phar` command is installed. The phar starts with `#!/usr/bin/env php`, so it runs on whichever PHP version mise has active.

### Symfony CLI

The [Symfony CLI](https://github.com/symfony-cli/symfony-cli) releases Linux binaries on GitHub, so the github backend installs it too:

```toml
[tool_alias]
symfony = "github:symfony-cli/symfony-cli"

[tools]
symfony = "latest"
```

The Symfony CLI finds PHP on `PATH`, so `symfony php` and `symfony local:server:start` use the PHP that mise has active, and the local server runs it through the bundled `php-fpm` (check with `symfony local:php:list`).

### Laravel CLI

The [Laravel CLI](https://laravel.com/docs/installation) (`laravel`) releases Linux binaries on GitHub, in [laravel/cli-releases](https://github.com/laravel/cli-releases), so the github backend installs it:

```toml
[tool_alias]
laravel = "github:laravel/cli-releases"

[tools]
laravel = "latest"
```

Check it with `laravel --version`, which should print `Laravel CLI`. If something else answers, an older `laravel` command (the Composer `laravel/installer` package, or Herd) comes earlier on `PATH`; `which -a laravel` lists every one.

## Configuration

The binaries have no compiled-in `php.ini` path. To add your own settings, use the standard environment variables, for example in `mise.toml`:

```toml
[env]
PHPRC = "{{config_root}}/php.ini"              # a php.ini file, or a directory containing one
PHP_INI_SCAN_DIR = "{{config_root}}/php.d"     # extra *.ini files
```

`bin/php` is a small wrapper that adds the bundled `etc/php/conf.d` (CLI defaults, Xdebug, PCOV) in front of `PHP_INI_SCAN_DIR`, so your own scan directory is still read. The CLI defaults to `memory_limit=-1` and `variables_order=GPCS`, the value from PHP's own `php.ini-development` and `php.ini-production`. `$_ENV` stays empty, and `getenv()` still returns every variable. This is what lets tools that restart PHP with a filtered `$_ENV`, such as Laravel's `artisan serve`, keep Xdebug and PCOV working.

### Xdebug

Xdebug is loaded but off. To enable it, set `XDEBUG_MODE`:

```sh
XDEBUG_MODE=coverage vendor/bin/phpunit --coverage-text
```

To enable it for a project, use `mise.toml`:

```toml
[env]
XDEBUG_MODE = "debug"
```

### PCOV

PCOV is loaded but disabled. To enable it, run `php -d pcov.enabled=1 vendor/bin/phpunit --coverage-text`.

### php-fpm and FrankenPHP

Only `bin/php` reads the bundled `conf.d`. `php-fpm` and `frankenphp` start with PHP's defaults plus whatever you configure through `PHPRC` / `PHP_INI_SCAN_DIR` or their own config files.

## Extensions

The full list is in [`craft.yml`](craft.yml) (`extensions:`). Each release also lists them in its notes and in `share/build-info.txt` / `share/craft.yml` inside the tarball.

To add an extension, edit `craft.yml` and open a pull request. CI builds and smoke tests the change. See the [static-php-cli extension list](https://static-php.dev/en/guide/extensions) for what's supported.

## How releases are built

The [Build workflow](.github/workflows/build.yml) runs daily on GitHub-hosted runners. For each PHP branch it builds (8.5 and 8.6 by default), it:

1. looks up the newest release on php.net and skips it if `v<version>` is already released here
2. runs [`build.sh`](build.sh), which downloads `spc`, renders `craft.yml` for that version and runs `spc craft`. spc verifies the PHP tarball against php.net's SHA-256.
3. packages the tarball and runs [`smoke-test.sh`](smoke-test.sh) on it: startup warnings, every extension in `craft.yml`, Xdebug/PCOV, PDO SQLite, intl, HTTPS with the system CA store (and rejecting an untrusted one), php-fpm, FrankenPHP and the glibc baseline
4. attests build provenance and publishes a GitHub release with the tarball and `SHA256SUMS`

The release of the highest stable version is marked as Latest, which is what `php@latest` resolves to in mise. A new patch of an older branch (say 8.5.14 after 8.6.0) doesn't take the flag.

Published releases are not rebuilt automatically.

To build and publish by hand:

```sh
gh workflow run build.yml -f branches="8.5 8.6"
gh workflow run build.yml -f branches=8.7.0alpha1   # pre-releases by exact version
```

Pushes and pull requests that touch the build files only build and smoke test, without releasing.

### Rebuilding a released version

To ship a fix for a version that is already released, such as a new extension or a patched library, rebuild it and replace the files of its release:

```sh
gh workflow run build.yml -f branches=8.5 -f existing=replace
```

The tag stays the same (`v8.5.13`). The tarball, `SHA256SUMS` and attestation are replaced, and the release notes record the rebuild. mise caches installs by version, so existing installs need `mise install --force php@8.5.13`, and projects with a `mise.lock` need `mise lock` to update the checksum. Until then, `mise install --locked` fails on the checksum mismatch.

`-f existing=build` rebuilds and smoke tests without touching the release.

### Building locally

```sh
./build.sh 8.5            # LIBC=musl for a fully static binary (no Xdebug/PCOV)
```

The first run installs the toolchain into `dist/pkgroot`. The tarball lands in `out/`.

## Release layout

```
bin/php                       # wrapper: runs libexec/php with etc/php/conf.d
bin/php-fpm
bin/frankenphp
libexec/php                   # the PHP CLI binary
lib/php/extensions/xdebug.so
lib/php/extensions/pcov.so
etc/php/conf.d/00-cli.ini
etc/php/conf.d/20-xdebug.ini
etc/php/conf.d/20-pcov.ini
share/build-info.txt
share/build-manifest.json
share/craft.yml               # the exact build definition
share/licenses/               # licenses of PHP and every bundled library
```

## Credits

The craft.yml is based on [FrankenPHP's static build](https://github.com/php/frankenphp/blob/main/craft.yml). The release layout and mise setup were inspired by [nunomaduro/static-php-builds](https://github.com/nunomaduro/static-php-builds).

## License

The build scripts and configuration in this repository are released under the [MIT License](LICENSE). The released binaries contain PHP, its extensions and the bundled libraries, each under its own license; those licenses are included in every tarball under `share/licenses/`.
