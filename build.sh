#!/usr/bin/env bash
# Build PHP (cli, fpm) and FrankenPHP from craft.yml with static-php-cli v3,
# smoke test the result and package it as one tarball that mise can install.
#
# Usage: ./build.sh [php-version]        e.g. ./build.sh 8.5  or  ./build.sh 8.5.13
#
# Environment:
#   PHP_VERSION   PHP version or branch to build (default: first argument, else craft.yml's)
#   LIBC          gnu  (default) static libraries, dynamically linked against glibc >= GLIBC_VERSION,
#                      so the shared extensions (xdebug, pcov) can be loaded
#                 musl fully static binary that runs anywhere, no shared extensions
#   GLIBC_VERSION oldest glibc the gnu build supports (default: 2.17)
#   SPC_VERSION   static-php-cli release to use, e.g. 3.0.0 (default: nightly)
#   WORK_DIR      where spc keeps downloads/, source/, buildroot/ (default: ./dist)
#   OUT_DIR       where the tarball is written (default: ./out)
#   CLEAN         when set, wipe WORK_DIR (except the spc binary and pkgroot/) first
#
# Outputs (also appended to $GITHUB_OUTPUT in GitHub Actions):
#   version  the exact PHP version that was built, e.g. 8.5.13
#   archive  path to php-<version>-linux-<arch>.tar.gz

set -o errexit -o nounset -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-${ROOT_DIR}/dist}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/out}"
PHP_VERSION="${PHP_VERSION:-${1:-}}"
LIBC="${LIBC:-gnu}"
GLIBC_VERSION="${GLIBC_VERSION:-2.17}"
SPC_VERSION="${SPC_VERSION:-nightly}"

os="$(uname -s | tr '[:upper:]' '[:lower:]')"
arch="$(uname -m)"
[ "${arch}" = "arm64" ] && arch="aarch64"
if [ "${os}" != "linux" ]; then
	echo "Only Linux is supported for now (got ${os})." >&2
	exit 1
fi

# Always name an explicit target: the "native" one bakes in the build host's
# CPU features (AVX-512, SHA-NI, ...) and crashes with "Illegal instruction"
# on older machines.
case "${LIBC}" in
gnu)
	export SPC_TARGET="${SPC_TARGET:-${arch}-linux-gnu.${GLIBC_VERSION}}"
	# PHP >= 8.6 uses epoll_pwait2() when the build headers declare it, but it only
	# exists since glibc 2.35: tell configure (autoconf cache variable) it's missing
	export ac_cv_have_decl_epoll_pwait2=no
	;;
musl) export SPC_TARGET="${SPC_TARGET:-${arch}-linux-musl}" ;;
*)
	echo "LIBC must be gnu or musl, got ${LIBC}." >&2
	exit 1
	;;
esac

if [ -n "${CLEAN:-}" ]; then
	rm -rf "${WORK_DIR}/buildroot" "${WORK_DIR}/source" "${WORK_DIR}/downloads" "${WORK_DIR}/stage"
fi
mkdir -p "${WORK_DIR}" "${OUT_DIR}"

group() { [ -n "${GITHUB_ACTIONS:-}" ] && echo "::group::$*" || echo "==> $*"; }
endgroup() { [ -n "${GITHUB_ACTIONS:-}" ] && echo "::endgroup::" || true; }

# --- spc -------------------------------------------------------------------
spc="${WORK_DIR}/spc"
if [ ! -x "${spc}" ]; then
	curl -fsSL --retry 5 -o "${spc}" \
		"https://dl.static-php.dev/v3/spc-bin/${SPC_VERSION}/spc-${os}-${arch}"
	chmod +x "${spc}"
fi
"${spc}" --version

# --- render craft.yml ------------------------------------------------------
craft="${WORK_DIR}/craft.yml"
awk -v ver="${PHP_VERSION}" -v libc="${LIBC}" '
	/^php-version:/ && ver != "" { print "php-version: \"" ver "\""; next }
	# musl: drop shared-extensions, whether inline or a block list
	/^shared-extensions:/ && libc == "musl" { dropping = 1; next }
	dropping && /^ *- / { next }
	{ dropping = 0 }
	/php86-only:begin/ { skip = (ver != "" && ver !~ /^8\.6/); if (skip) next }
	/php86-only:end/   { if (skip) { skip = 0; next } }
	skip { next }
	{ print }
' "${ROOT_DIR}/craft.yml" >"${craft}"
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
PHP_VERSION="$(yaml_value php-version)"
shared_exts="$(yaml_list shared-extensions)"
echo "Building PHP ${PHP_VERSION} for ${SPC_TARGET}"

# --- build -----------------------------------------------------------------
cd "${WORK_DIR}"
group "Build environment"
"${spc}" doctor --auto-fix
if [[ ",$(yaml_list sapi)," == *,frankenphp,* ]]; then
	"${spc}" install-pkg go-xcaddy
fi
endgroup

group "spc craft"
"${spc}" craft "${craft}"
endgroup

# --- package ---------------------------------------------------------------
buildroot="${WORK_DIR}/buildroot"
version="$("${buildroot}/bin/php" -r 'echo PHP_VERSION;')"
name="php-${version}-${os}-${arch}"
stage="${WORK_DIR}/stage/${name}"
rm -rf "${stage}"
mkdir -p "${stage}/bin" "${stage}/libexec" "${stage}/lib/php/extensions" "${stage}/etc/php/conf.d" "${stage}/share"

install -m 0755 "${buildroot}/bin/php" "${stage}/libexec/php"
install -m 0755 "${ROOT_DIR}/stubs/php" "${stage}/bin/php"
for f in php-fpm frankenphp; do
	if [ -x "${buildroot}/bin/${f}" ]; then install -m 0755 "${buildroot}/bin/${f}" "${stage}/bin/${f}"; fi
done
install -m 0644 "${ROOT_DIR}/stubs/conf.d/00-cli.ini" "${stage}/etc/php/conf.d/"
for ext in ${shared_exts//,/ }; do
	install -m 0755 "${buildroot}/modules/${ext}.so" "${stage}/lib/php/extensions/${ext}.so"
	install -m 0644 "${ROOT_DIR}/stubs/conf.d/20-${ext}.ini" "${stage}/etc/php/conf.d/"
done
if [ -d "${buildroot}/license" ]; then cp -R "${buildroot}/license" "${stage}/share/licenses"; fi
if [ -f "${buildroot}/build-manifest.json" ]; then cp "${buildroot}/build-manifest.json" "${stage}/share/"; fi
cp "${craft}" "${stage}/share/craft.yml"
{
	echo "PHP: ${version}"
	echo "Target: ${SPC_TARGET}"
	echo "static-php-cli: $("${spc}" --version 2>/dev/null | head -n1)"
	echo "Shared extensions: ${shared_exts:-none}"
	echo "Built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	[ -n "${GITHUB_SHA:-}" ] && echo "Commit: ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/commit/${GITHUB_SHA}"
} >"${stage}/share/build-info.txt"

archive="${OUT_DIR}/${name}.tar.gz"
tar -C "${stage}" -czf "${archive}" bin libexec lib etc share
ls -lh "${archive}"

# --- smoke test ------------------------------------------------------------
group "Smoke test"
"${ROOT_DIR}/smoke-test.sh" "${archive}" "${craft}"
endgroup

if [ -n "${GITHUB_OUTPUT:-}" ]; then
	{
		echo "version=${version}"
		echo "archive=${archive}"
	} >>"${GITHUB_OUTPUT}"
fi
