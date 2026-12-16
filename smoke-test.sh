#!/usr/bin/env bash
# Smoke test a packaged build: unpack it like mise would and exercise it.
#
# Usage: ./smoke-test.sh <php-x.y.z-linux-arch.tar.gz> <rendered craft.yml>

set -o errexit -o nounset -o pipefail

tarball="${1:?usage: smoke-test.sh <tarball> <craft.yml>}"
craft="${2:?usage: smoke-test.sh <tarball> <craft.yml>}"

prefix="$(mktemp -d)"
trap 'rm -rf "${prefix}"' EXIT
tar -xzf "${tarball}" -C "${prefix}"
php="${prefix}/bin/php"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}
ok() { echo "ok - $*"; }
yaml_value() { sed -n "s/^$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *\$/\1/p" "${craft}"; }
# A top-level key as a comma-separated string, written either inline ("a,b") or as a block list (- a)
yaml_list() {
	awk -v key="$1" '
		index($0, key ":") == 1 {
			v = substr($0, length(key) + 2); gsub(/"|^ +| +$/, "", v)
			if (v != "") { print v; found = 1; exit }
			inlist = 1; next
		}
		inlist && /^ *- / { x = $0; sub(/^ *- */, "", x); sub(/ *#.*/, "", x); gsub(/"/, "", x); out = out (out != "" ? "," : "") x; next }
		inlist && /^ *(#.*)?$/ { next }
		inlist { exit }
		END { if (!found && out != "") print out }
	' "${craft}"
}

# Keep the user's environment from leaking into the checks
unset PHP_INI_SCAN_DIR PHPRC XDEBUG_MODE XDEBUG_CONFIG

startup="$("${php}" -v 2>&1)" || fail "php -v failed: ${startup}"
if grep -qiE 'warning|error|cannot load|unable to load' <<<"${startup}"; then
	fail "PHP printed problems on startup: ${startup}"
fi
ok "$(head -n1 <<<"${startup}")"

[ "$("${php}" -r 'echo PHP_ZTS;')" = 1 ] || fail "expected a thread-safe (ZTS) build"
ok "ZTS"

missing="$("${php}" -r '
	$missing = [];
	foreach (explode(",", $argv[1]) as $ext) {
		$loaded = match ($ext) {
			"opcache" => extension_loaded("Zend OPcache"),
			"mbregex" => function_exists("mb_ereg"),
			"password-argon2" => defined("PASSWORD_ARGON2ID"),
			default => extension_loaded($ext),
		};
		if (!$loaded) $missing[] = $ext;
	}
	echo implode(",", $missing);
' "$(yaml_list extensions)")"
[ -z "${missing}" ] || fail "extensions missing: ${missing}"
ok "all craft.yml extensions are loaded"

shared="$(yaml_list shared-extensions)"
if [[ ",${shared}," == *,xdebug,* ]]; then
	[ -n "$("${php}" -r 'echo phpversion("xdebug");')" ] || fail "xdebug is not loaded"
	[ -z "$("${php}" -r 'echo implode(",", xdebug_info("mode"));')" ] || fail "xdebug should be off by default"
	modes="$(XDEBUG_MODE=debug,coverage "${php}" -r '$m = xdebug_info("mode"); sort($m); echo implode(",", $m);')"
	[ "${modes}" = "coverage,debug" ] || fail "XDEBUG_MODE=debug,coverage gave modes [${modes}]"
	ok "xdebug $("${php}" -r 'echo phpversion("xdebug");') loads, off by default, XDEBUG_MODE works"
fi
if [[ ",${shared}," == *,pcov,* ]]; then
	[ "$("${php}" -d pcov.enabled=1 -r 'echo (int) ini_get("pcov.enabled");')" = 1 ] || fail "pcov is not loaded"
	ok "pcov loads"
fi

# Child processes started from PHP_BINARY (libexec/php, not the wrapper) with the
# environment filtered through $_ENV, as Laravel's `artisan serve` does, must still
# load the shared extensions without warnings
if [ -n "${shared}" ]; then
	child="$("${php}" -r '
		$env = getenv();
		foreach (array_keys($_ENV) as $key) {
			if (!in_array($key, ["PATH", "PHP_INI_SCAN_DIR"], true)) unset($env[$key]);
		}
		$p = proc_open([PHP_BINARY, "-r", "echo implode(\",\", array_filter(explode(\",\", \$argv[1]), fn(\$e) => !extension_loaded(\$e)));", $argv[1]],
			[1 => ["pipe", "w"], 2 => ["redirect", 1]], $pipes, null, $env);
		echo stream_get_contents($pipes[1]);
		exit(proc_close($p));
	' "${shared}" 2>&1)" || fail "child PHP process failed: ${child}"
	[ -z "${child}" ] || fail "child PHP process with a filtered environment: ${child}"
	ok "shared extensions load in child processes (artisan serve)"
fi

has() { [ "$("${php}" -r 'echo (int) extension_loaded($argv[1]);' "$1")" = 1 ]; }

if has pdo_sqlite; then
	"${php}" -r '
		$db = new PDO("sqlite::memory:");
		$db->exec("create table t (name text)");
		$db->exec("insert into t values (\"php-craft\")");
		exit($db->query("select name from t")->fetchColumn() === "php-craft" ? 0 : 1);
	' || fail "PDO SQLite does not work"
	ok "PDO SQLite"
fi

if has intl; then
	"${php}" -r 'exit((new NumberFormatter("en_US", NumberFormatter::CURRENCY))->formatCurrency(1, "USD") === "\$1.00" ? 0 : 1);' ||
		fail "intl does not work"
	ok "intl"
fi

# HTTPS must use the system CA certificates (OPENSSLDIR) and reject untrusted ones
https_check() {
	for _ in 1 2 3; do
		"${php}" -r "$1" "$2" && return 0
		sleep 10
	done
	return 1
}
https_check 'exit(@file_get_contents($argv[1]) !== false ? 0 : 1);' https://repo.packagist.org/packages.json ||
	fail "HTTPS via streams failed for a trusted site"
if has curl; then
	https_check '$c = curl_init($argv[1]); curl_setopt($c, CURLOPT_RETURNTRANSFER, true); exit(curl_exec($c) !== false ? 0 : 1);' https://repo.packagist.org/packages.json ||
		fail "HTTPS via curl failed for a trusted site"
fi
"${php}" -r 'exit(@file_get_contents($argv[1]) === false ? 0 : 1);' https://untrusted-root.badssl.com/ ||
	fail "HTTPS via streams accepted an untrusted certificate"
ok "HTTPS uses the system CA store"

if [ -x "${prefix}/bin/php-fpm" ]; then
	"${prefix}/bin/php-fpm" -v >/dev/null || fail "php-fpm -v failed"
	ok "php-fpm"
fi
if [ -x "${prefix}/bin/frankenphp" ]; then
	"${prefix}/bin/frankenphp" version || fail "frankenphp version failed"
	ok "frankenphp"
fi

# A gnu build must not need a newer glibc than its target promises
target="$(sed -n 's/^Target: //p' "${prefix}/share/build-info.txt")"
if [[ "${target}" == *-gnu.* ]] && command -v objdump >/dev/null; then
	want="${target##*-gnu.}"
	for bin in "${prefix}/libexec/php" "${prefix}"/bin/php-fpm "${prefix}"/bin/frankenphp "${prefix}"/lib/php/extensions/*.so; do
		[ -e "${bin}" ] || continue
		need="$(objdump -T "${bin}" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -uV | tail -n1)"
		[ "$(printf '%s\n%s\n' "${need}" "${want}" | sort -V | tail -n1)" = "${want}" ] ||
			fail "$(basename "${bin}") needs glibc ${need}, target is ${want}"
	done
	ok "glibc baseline ${want}"
fi

echo "All smoke tests passed."
