#!/usr/bin/env bash
# =============================================================================
#  PYP (ProtectYourePHP) - installer / updater for the native PHP extension "pyp"
#
#  Finds every PHP installation on the server, builds the extension for each of
#  them, enables it and restarts the matching PHP-FPM services. Run it again to
#  update. Works on:
#    Plesk                /opt/plesk/php/X.Y
#    cPanel (EasyApache)  /opt/cpanel/ea-phpXY      CloudLinux alt-php /opt/alt/phpXY
#    DirectAdmin          /usr/local/phpXY          aaPanel            /www/server/php/XY
#    Debian / Ubuntu      /usr/bin/phpX.Y (ondrej/sury; also HestiaCP, ISPConfig, KeyHelp, ...)
#    RHEL / Alma / Rocky  system PHP or Remi /opt/remi/phpXY
#    anything else        the php in the PATH, or --php=/path/to/php
#
#  Usage:
#    curl -fsSL https://raw.githubusercontent.com/ProtectYourePHP/pyp-ext/main/install.sh | sudo bash
#    sudo bash install.sh [options]
#
#  Options:
#    --list              only show the PHP installations found and their pyp version
#    --php=PATH          only this PHP binary (can be given several times)
#    --version=X.Y.Z     install this extension version (default: latest release)
#    --source=DIR        build from a local source directory (e.g. a git checkout)
#    --prebuilt          use the prebuilt Linux build (x86_64, glibc) instead of compiling
#    --force             reinstall even if the version is already installed
#    --uninstall         remove the extension from the PHP installations found
#    --no-deps           never install compilers or PHP development packages
#    --no-restart        do not restart PHP-FPM / the web server
#    -y, --yes           answer yes to all questions (non-interactive)
#    --dry-run           show what would be done, change nothing
#    -h, --help          this help
#
#  The extension needs PHP 8.1 or newer; older PHP versions are skipped.
# =============================================================================
# No "set -e": every step checks its own result, so one failing PHP version does not stop the others.
set -uo pipefail

REPO="ProtectYourePHP/pyp-ext"
MIN_PHP="8.1"
SCRIPT_VERSION="1.0.2"

# ---------------------------------------------------------------- options
OPT_LIST=0; OPT_FORCE=0; OPT_UNINSTALL=0; OPT_DEPS=1; OPT_RESTART=1; OPT_YES=0; OPT_DRY=0; OPT_PREBUILT=0
OPT_VERSION=""; OPT_SOURCE=""; OPT_PHP=()

usage() { sed -n '2,/^# ====/{/^# ====/d;s/^# \{0,1\}//;p}' "$0" 2>/dev/null || true; }

for arg in "$@"; do
  case "$arg" in
    --list) OPT_LIST=1 ;;
    --force) OPT_FORCE=1 ;;
    --uninstall) OPT_UNINSTALL=1 ;;
    --no-deps) OPT_DEPS=0 ;;
    --no-restart) OPT_RESTART=0 ;;
    --prebuilt) OPT_PREBUILT=1 ;;
    -y|--yes) OPT_YES=1 ;;
    --dry-run) OPT_DRY=1 ;;
    --php=*) OPT_PHP+=("${arg#*=}") ;;
    --version=*) OPT_VERSION="${arg#*=}" ;;
    --source=*) OPT_SOURCE="${arg#*=}" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- output
if [ -t 1 ]; then B=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
else B=""; DIM=""; RED=""; GRN=""; YLW=""; BLU=""; RST=""; fi
step() { printf '\n%s==>%s %s%s%s\n' "$BLU" "$RST" "$B" "$*" "$RST"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '    %s!%s %s\n' "$YLW" "$RST" "$*"; }
err()  { printf '    %s✗%s %s\n' "$RED" "$RST" "$*" >&2; }
die()  { printf '\n%sError:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
run()  { if [ "$OPT_DRY" = 1 ]; then printf '    %s[dry-run]%s %s\n' "$DIM" "$RST" "$*"; else "$@"; fi; }

# Ask a yes/no question; works when the script is piped into bash (reads /dev/tty).
confirm() {
  [ "$OPT_YES" = 1 ] && return 0
  local answer=""
  if [ -r /dev/tty ]; then
    printf '    %s [y/N] ' "$1" > /dev/tty
    read -r answer < /dev/tty || answer=""
  else
    warn "$1 - no terminal to ask, use --yes to agree"
    return 1
  fi
  [[ "$answer" =~ ^[Yy] ]]
}

WORK=""
cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; }
trap cleanup EXIT

# ---------------------------------------------------------------- environment
[ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ] || die "This installer runs on Linux (and macOS). On Windows use the prebuilt DLL, see README."
if [ "$(id -u)" != 0 ] && [ "$OPT_LIST" = 0 ] && [ "$OPT_DRY" = 0 ]; then
  die "Run as root (sudo bash install.sh) - the extension is installed into the PHP directories."
fi

PKG=""
if command -v apt-get >/dev/null 2>&1; then PKG=apt
elif command -v dnf >/dev/null 2>&1; then PKG=dnf
elif command -v yum >/dev/null 2>&1; then PKG=yum
fi

PANEL="none"
if [ -d /opt/psa ] || command -v plesk >/dev/null 2>&1; then PANEL="Plesk"
elif [ -d /usr/local/cpanel ]; then PANEL="cPanel"
elif [ -d /usr/local/directadmin ]; then PANEL="DirectAdmin"
elif [ -d /www/server/panel ]; then PANEL="aaPanel"
elif [ -d /usr/local/hestia ]; then PANEL="HestiaCP"
elif [ -d /usr/local/ispconfig ]; then PANEL="ISPConfig"
elif [ -d /home/keyhelp ] || [ -d /etc/keyhelp ]; then PANEL="KeyHelp"
elif [ -d /usr/local/CyberCP ]; then PANEL="CyberPanel"
fi

download() {  # url target
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 2 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1"
  else die "Neither curl nor wget is installed."; fi
}
fetch() {  # url -> stdout
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 2 "$1"
  else wget -q -O - "$1"; fi
}

# ---------------------------------------------------------------- PHP discovery
# Each entry: php|phpize|php-config|kind|version(X.Y)|ts(nts/ts)
INSTALLS=()

PHPQ=(-d display_errors=stderr -d display_startup_errors=0)
php_minor() { "$1" -n -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null; }
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }   # $1 >= $2

add_php() {  # php kind
  local php="$1" kind="$2" real dir v ts phpize phpconfig
  [ -x "$php" ] || return 0
  real="$(readlink -f "$php" 2>/dev/null || echo "$php")"
  for e in "${INSTALLS[@]:-}"; do [ "${e%%|*}" = "$real" ] && return 0; done
  v="$(php_minor "$real")" || return 0
  [ -n "$v" ] || return 0
  ts="$("$real" -n -r 'echo PHP_ZTS ? "ts" : "nts";' 2>/dev/null || echo nts)"
  dir="$(dirname "$real")"
  phpize=""; phpconfig=""
  # Debian/Ubuntu: /usr/bin/php8.4 -> /usr/bin/phpize8.4, /usr/bin/php-config8.4 (resolved path, not the
  # /usr/bin/php alternatives link, so phpize always matches the PHP version)
  case "$(basename "$real")" in
    php[0-9].[0-9]*) local suf="${real##*/php}"; phpize="$dir/phpize$suf"; phpconfig="$dir/php-config$suf" ;;
    *) phpize="$dir/phpize"; phpconfig="$dir/php-config" ;;
  esac
  [ -x "$phpize" ] || phpize=""
  [ -x "$phpconfig" ] || phpconfig=""
  INSTALLS+=("$real|$phpize|$phpconfig|$kind|$v|$ts")
}

discover() {
  local p
  if [ "${#OPT_PHP[@]}" -gt 0 ]; then
    for p in "${OPT_PHP[@]}"; do [ -x "$p" ] || die "Not an executable PHP binary: $p"; add_php "$p" "custom"; done
    return
  fi
  shopt -s nullglob
  for p in /opt/plesk/php/*/bin/php; do add_php "$p" "plesk"; done
  for p in /opt/cpanel/ea-php*/root/usr/bin/php; do add_php "$p" "cpanel"; done
  for p in /opt/alt/php[0-9]*/usr/bin/php; do add_php "$p" "alt"; done
  for p in /usr/local/php[0-9]*/bin/php; do add_php "$p" "directadmin"; done
  for p in /www/server/php/[0-9]*/bin/php; do add_php "$p" "aapanel"; done
  for p in /opt/remi/php[0-9]*/root/usr/bin/php; do add_php "$p" "remi"; done
  for p in /usr/bin/php[0-9].[0-9] /usr/bin/php[0-9].[0-9][0-9]; do add_php "$p" "debian"; done
  for p in /usr/bin/php /usr/local/bin/php; do add_php "$p" "system"; done
  shopt -u nullglob
  if p="$(command -v php 2>/dev/null)"; then add_php "$p" "system"; fi
}

field() { local IFS='|'; read -r -a _f <<< "$1"; echo "${_f[$2]}"; }
loaded_version() { "$1" "${PHPQ[@]}" -r 'echo phpversion("pyp") ?: "";' 2>/dev/null || true; }

# ---------------------------------------------------------------- extension version + source
latest_version() {
  local v
  v="$(fetch "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$v" ] || v="$(fetch "https://api.github.com/repos/$REPO/tags" 2>/dev/null | sed -n 's/.*"name": *"v\{0,1\}\([0-9][^"]*\)".*/\1/p' | head -1)"
  echo "$v"
}

SRC_DIR=""
get_source() {
  [ -n "$SRC_DIR" ] && return 0
  if [ -n "$OPT_SOURCE" ]; then
    [ -f "$OPT_SOURCE/config.m4" ] || die "No config.m4 in $OPT_SOURCE"
    SRC_DIR="$(cd "$OPT_SOURCE" && pwd)"
    return 0
  fi
  info "Downloading pyp-ext $VERSION source ..."
  download "https://github.com/$REPO/archive/refs/tags/$VERSION.tar.gz" "$WORK/src.tar.gz" \
    || download "https://github.com/$REPO/archive/refs/tags/v$VERSION.tar.gz" "$WORK/src.tar.gz" \
    || die "Could not download version $VERSION of $REPO."
  mkdir -p "$WORK/src" && tar -xzf "$WORK/src.tar.gz" -C "$WORK/src" --strip-components=1 \
    || die "Could not unpack the source archive."
  [ -f "$WORK/src/config.m4" ] || die "The downloaded archive contains no config.m4."
  SRC_DIR="$WORK/src"
}

# ---------------------------------------------------------------- build dependencies
have_compiler() { command -v cc >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1; }

dev_package() {  # kind version -> package name with phpize/php-config
  local kind="$1" v="$2" vv="${2/./}"
  case "$kind:$PKG" in
    plesk:apt) echo "plesk-php$vv-dev" ;;
    plesk:*) echo "plesk-php$vv-devel" ;;
    cpanel:*) echo "ea-php$vv-php-devel" ;;
    alt:*) echo "alt-php$vv-devel" ;;
    remi:*) echo "php$vv-php-devel" ;;
    debian:apt|system:apt) echo "php$v-dev" ;;
    system:dnf|system:yum) echo "php-devel" ;;
    *) echo "" ;;
  esac
}

install_packages() {
  [ "$#" -gt 0 ] || return 0
  [ -n "$PKG" ] || { warn "No apt/dnf/yum found - install manually: $*"; return 1; }
  [ "$OPT_DEPS" = 1 ] || { warn "Missing packages (not installed because of --no-deps): $*"; return 1; }
  confirm "Install the packages: $* ?" || return 1
  local log=/tmp/pyp-install-packages.log rc=0
  info "Installing $* (log: $log) ..."
  if [ "$OPT_DRY" = 1 ]; then run "$PKG" install "$@"; return 0; fi
  case "$PKG" in
    # NEEDRESTART_*: Ubuntu's needrestart would otherwise ask questions after the install (and wait forever)
    apt) { export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
           apt-get update -q && apt-get install -y -q -o Dpkg::Options::=--force-confold "$@"; } < /dev/null > "$log" 2>&1 || rc=$? ;;
    dnf) dnf install -y "$@" < /dev/null > "$log" 2>&1 || rc=$? ;;
    yum) yum install -y "$@" < /dev/null > "$log" 2>&1 || rc=$? ;;
  esac
  if [ "$rc" = 0 ]; then ok "installed $*"; else err "package installation failed - see $log"; fi
  return "$rc"
}

ensure_toolchain() {
  have_compiler && command -v make >/dev/null 2>&1 && command -v autoconf >/dev/null 2>&1 && return 0
  case "$PKG" in
    apt) install_packages build-essential autoconf pkg-config ;;
    dnf|yum) install_packages gcc make autoconf pkgconfig ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- enable / disable
# Writes "extension=pyp.so" into the configuration that the CLI *and* PHP-FPM of this PHP read.
# Asked from PHP itself instead of parsing "php --ini": its output differs between versions
# (PHP 8.5 quotes the paths and rejects -d options in front of --ini).
ini_scan_dir() { "$1" "${PHPQ[@]}" -r 'echo getenv("PHP_INI_SCAN_DIR") !== false ? getenv("PHP_INI_SCAN_DIR") : PHP_CONFIG_FILE_SCAN_DIR;' 2>/dev/null; }
ini_main() { "$1" "${PHPQ[@]}" -r 'echo (string)php_ini_loaded_file();' 2>/dev/null; }

# files (php.ini + scan dir) that already load pyp
pyp_ini_files() {
  local php="$1" scan main
  scan="$(ini_scan_dir "$php")"; main="$(ini_main "$php")"
  { [ -n "$main" ] && [ -f "$main" ] && echo "$main"
    if [ -n "$scan" ] && [ "$scan" != "(none)" ]; then
      local IFS=':'; for d in $scan; do [ -d "$d" ] && ls "$d"/*.ini 2>/dev/null; done
    fi; } | while read -r f; do
      grep -Eqs '^[[:space:]]*extension[[:space:]]*=[[:space:]]*"?([^"]*/)?(php_)?pyp(\.so)?"?[[:space:]]*$' "$f" && echo "$f"
    done
  return 0
}

enable_ext() {  # php kind version
  local php="$1" kind="$2" v="$3" scan main existing

  # Debian/Ubuntu layout (ondrej/sury, HestiaCP, ISPConfig, ...): CLI, FPM and Apache have separate
  # conf.d directories - phpenmod enables the module for all of them, so run it even if the CLI has it
  if [ "$php" = "/usr/bin/php$v" ] && [ -d "/etc/php/$v/mods-available" ] && command -v phpenmod >/dev/null 2>&1; then
    if [ ! -f "/etc/php/$v/mods-available/pyp.ini" ]; then
      run sh -c "printf '; PYP (ProtectYourePHP) native extension\n; priority=80\nextension=pyp.so\n' > /etc/php/$v/mods-available/pyp.ini"
    fi
    run phpenmod -v "$v" pyp
    ok "enabled with phpenmod (cli, fpm and apache2 of PHP $v)"
    return 0
  fi
  existing="$(pyp_ini_files "$php")"
  if [ -n "$existing" ]; then ok "already enabled in $(echo "$existing" | head -1)"; return 0; fi
  scan="$(ini_scan_dir "$php")"; scan="${scan%%:*}"
  if [ -n "$scan" ] && [ "$scan" != "(none)" ] && [ -d "$scan" ]; then
    run sh -c "printf '; PYP (ProtectYourePHP) native extension\nextension=pyp.so\n' > '$scan/pyp.ini'"
    ok "enabled in $scan/pyp.ini"
    return 0
  fi
  main="$(ini_main "$php")"
  if [ -n "$main" ] && [ -f "$main" ]; then
    run sh -c "printf '\n; PYP (ProtectYourePHP) native extension\nextension=pyp.so\n' >> '$main'"
    ok "enabled in $main"
    return 0
  fi
  err "no php.ini or scan directory found - add extension=pyp.so to the php.ini of $php yourself"
  return 1
}

disable_ext() {  # php version
  local php="$1" v="$2" f
  if [ -f "/etc/php/$v/mods-available/pyp.ini" ] && command -v phpdismod >/dev/null 2>&1; then
    run phpdismod -v "$v" pyp; run rm -f "/etc/php/$v/mods-available/pyp.ini"
    ok "disabled with phpdismod (cli, fpm and apache2 of PHP $v)"
  fi
  while read -r f; do
    [ -n "$f" ] || continue
    if [[ "$(basename "$f")" =~ ^([0-9]+-)?pyp\.ini$ ]]; then
      run rm -f "$f"; ok "removed $f"
    else
      run sed -i -E '/^[[:space:]]*extension[[:space:]]*=[[:space:]]*"?([^"]*\/)?(php_)?pyp(\.so)?"?[[:space:]]*$/d' "$f"; ok "removed the pyp line from $f"
    fi
  done < <(pyp_ini_files "$php")
}

# ---------------------------------------------------------------- services
RESTART=()
queue_restart() { local s; for s in "$@"; do [[ " ${RESTART[*]:-} " == *" $s "* ]] || RESTART+=("$s"); done; }

HAS_SYSTEMD=0
[ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && HAS_SYSTEMD=1
# a service exists as systemd unit or as SysV init script
unit_exists() {
  if [ "$HAS_SYSTEMD" = 1 ]; then systemctl list-unit-files --no-legend "$1.service" 2>/dev/null | grep -q . && return 0; fi
  [ -x "/etc/init.d/$1" ]
}
svc() {  # restart|reload name
  if [ "$HAS_SYSTEMD" = 1 ]; then systemctl "$1" "$2" >/dev/null 2>&1 && return 0; fi
  if command -v service >/dev/null 2>&1; then service "$2" "$1" >/dev/null 2>&1 && return 0; fi
  [ -x "/etc/init.d/$2" ] && "/etc/init.d/$2" "$1" >/dev/null 2>&1
}
svc_active() { if [ "$HAS_SYSTEMD" = 1 ]; then systemctl is-active --quiet "$1"; else pgrep -x "$1" >/dev/null 2>&1; fi; }

queue_services() {  # kind version
  local kind="$1" v="$2" vv="${2/./}" c
  local candidates=()
  case "$kind" in
    plesk) candidates=("plesk-php$vv-fpm") ;;
    cpanel) candidates=("ea-php$vv-php-fpm") ;;
    alt) candidates=() ;;   # CloudLinux alt-php runs via LSAPI/CGI: the web server restart below covers it
    directadmin) candidates=("php-fpm$vv") ;;
    aapanel) candidates=("php-fpm-$vv") ;;
    remi) candidates=("php$vv-php-fpm") ;;
    *) candidates=("php$v-fpm" "php-fpm" "php$vv-fpm") ;;
  esac
  for c in "${candidates[@]}"; do unit_exists "$c" && queue_restart "$c"; done
  # Plesk runs a dedicated FPM service per domain when "dedicated FPM pool" is on, e.g.
  # plesk-php81-fpm_shop.example.com_248 - each of them has to be restarted as well
  if [ "$kind" = plesk ] && [ "$HAS_SYSTEMD" = 1 ]; then
    while read -r c; do [ -n "$c" ] && queue_restart "${c%.service}"; done < <(
      systemctl list-units --type=service --state=active --no-legend --plain "plesk-php$vv-fpm_*" 2>/dev/null | awk '{print $1}')
  fi
  # mod_php / FastCGI / LSAPI are part of the web server
  for c in apache2 httpd lsws lshttpd; do unit_exists "$c" && svc_active "$c" && queue_restart "reload:$c"; done
  return 0
}

restart_services() {
  [ "$OPT_RESTART" = 1 ] || { warn "Not restarting services (--no-restart): restart PHP-FPM / the web server yourself."; return 0; }
  [ "${#RESTART[@]}" -gt 0 ] || { info "No PHP-FPM service found to restart."; return 0; }
  step "Restarting services"
  local s
  for s in "${RESTART[@]}"; do
    case "$s" in
      reload:*) s="${s#reload:}"
        if [ "$OPT_DRY" = 1 ]; then run svc reload "$s"; elif svc reload "$s" || svc restart "$s"; then ok "reloaded $s"; else warn "could not reload $s - reload the web server yourself"; fi ;;
      initd:*) s="${s#initd:}"
        if [ "$OPT_DRY" = 1 ]; then run "/etc/init.d/$s" restart; elif "/etc/init.d/$s" restart >/dev/null 2>&1; then ok "restarted $s"; else warn "could not restart $s"; fi ;;
      *) if [ "$OPT_DRY" = 1 ]; then run svc restart "$s"; elif svc restart "$s"; then ok "restarted $s"; else warn "could not restart $s - restart it yourself so PHP-FPM loads the extension"; fi ;;
    esac
  done
  if [ "$PANEL" = Plesk ] && command -v plesk >/dev/null 2>&1; then run plesk bin php_handler --reread >/dev/null 2>&1 || true; ok "Plesk PHP handlers re-read"; fi
}

# ---------------------------------------------------------------- install one PHP
build_for() {  # php phpize phpconfig version
  local php="$1" phpize="$2" phpconfig="$3" v="$4"
  local b="$WORK/build-$4" log="/tmp/pyp-build-php$4.log"
  get_source
  if [ "$OPT_DRY" = 1 ]; then info "[dry-run] phpize, configure, make, make install with $phpconfig"; return 0; fi
  rm -rf "$b" && cp -R "$SRC_DIR" "$b" || { err "cannot copy the source"; return 1; }
  info "Compiling with $phpconfig ..."
  if ( cd "$b" && "$phpize" \
      && ./configure --enable-pyp --with-php-config="$phpconfig" \
      && make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)" \
      && make install ) > "$log" 2>&1; then
    ok "built and installed into $("$phpconfig" --extension-dir)"
    rm -f "$log"
    return 0
  fi
  err "build failed - see $log"
  tail -n 15 "$log" | sed 's/^/      /'
  return 1
}

prebuilt_for() {  # php version ts
  local php="$1" v="$2" ts="$3" arch name dir
  arch="$(uname -m)"
  [ "$arch" = x86_64 ] || { err "prebuilt builds exist only for x86_64 (this is $arch)"; return 1; }
  name="php_pyp-$VERSION-$v-$ts-linux-x86_64"
  info "Downloading prebuilt $name ..."
  download "https://github.com/$REPO/releases/download/$VERSION/$name.tar.gz" "$WORK/$name.tar.gz" \
    || { err "no prebuilt build for PHP $v $ts in release $VERSION"; return 1; }
  tar -xzf "$WORK/$name.tar.gz" -C "$WORK" || { err "cannot unpack $name.tar.gz"; return 1; }
  dir="$("$php" -n -r 'echo ini_get("extension_dir");')"
  [ -d "$dir" ] || { err "extension directory $dir not found"; return 1; }
  run install -m 0755 "$WORK/$name/pyp.so" "$dir/pyp.so"
  ok "installed prebuilt pyp.so into $dir"
}

process() {  # entry
  local e="$1" php phpize phpconfig kind v ts before after
  php="$(field "$e" 0)"; phpize="$(field "$e" 1)"; phpconfig="$(field "$e" 2)"; kind="$(field "$e" 3)"; v="$(field "$e" 4)"; ts="$(field "$e" 5)"
  step "PHP $v ($kind) $php"
  if ! ver_ge "$v" "$MIN_PHP"; then warn "skipped: the extension needs PHP $MIN_PHP or newer"; SUMMARY+=("$v|$kind|-|skipped (PHP < $MIN_PHP)"); return 0; fi
  before="$(loaded_version "$php")"

  if [ "$OPT_UNINSTALL" = 1 ]; then
    disable_ext "$php" "$v"
    local d; d="$("$php" -n -r 'echo ini_get("extension_dir");' 2>/dev/null || true)"
    [ -n "$d" ] && [ -f "$d/pyp.so" ] && run rm -f "$d/pyp.so" && ok "removed $d/pyp.so"
    queue_services "$kind" "$v"
    SUMMARY+=("$v|$kind|${before:--}|uninstalled"); return 0
  fi

  if [ -n "$before" ] && [ "$before" = "$VERSION" ] && [ "$OPT_FORCE" = 0 ]; then
    ok "pyp $before is already installed (use --force to rebuild)"
    SUMMARY+=("$v|$kind|$before|up to date"); return 0
  fi

  local done_install=0
  if [ "$OPT_PREBUILT" = 0 ]; then
    if [ -z "$phpize" ] || [ -z "$phpconfig" ] || ! have_compiler; then
      local pkgs=(); local dp; dp="$(dev_package "$kind" "$v")"
      if { [ -z "$phpize" ] || [ -z "$phpconfig" ]; } && [ -n "$dp" ]; then pkgs+=("$dp"); fi
      [ "${#pkgs[@]}" -gt 0 ] && install_packages "${pkgs[@]}" || true
      ensure_toolchain || true
      # re-detect phpize/php-config after installing the dev package
      local dir; dir="$(dirname "$php")"
      local c
      if [ -z "$phpize" ]; then for c in "$dir/phpize$v" "$dir/phpize"; do [ -x "$c" ] && { phpize="$c"; break; }; done; fi
      if [ -z "$phpconfig" ]; then for c in "$dir/php-config$v" "$dir/php-config"; do [ -x "$c" ] && { phpconfig="$c"; break; }; done; fi
    fi
    if [ -n "$phpize" ] && [ -n "$phpconfig" ] && have_compiler && command -v make >/dev/null 2>&1; then
      build_for "$php" "$phpize" "$phpconfig" "$v" && done_install=1
    else
      warn "cannot compile (phpize/php-config or compiler missing) - trying the prebuilt build"
    fi
  fi
  if [ "$done_install" = 0 ]; then
    prebuilt_for "$php" "$v" "$ts" && done_install=1
  fi
  if [ "$done_install" = 0 ]; then SUMMARY+=("$v|$kind|${before:--}|FAILED"); FAILED=1; return 0; fi

  enable_ext "$php" "$kind" "$v" || { SUMMARY+=("$v|$kind|${before:--}|installed, NOT enabled"); FAILED=1; return 0; }
  queue_services "$kind" "$v"

  if [ "$OPT_DRY" = 1 ]; then SUMMARY+=("$v|$kind|${before:--}|would install $VERSION"); return 0; fi
  after="$(loaded_version "$php")"
  if [ -n "$after" ]; then
    ok "CLI loads pyp $after"
    SUMMARY+=("$v|$kind|${before:--}|$after")
  else
    err "PHP does not load the extension - check: $php -d display_startup_errors=1 -m"
    SUMMARY+=("$v|$kind|${before:--}|FAILED to load"); FAILED=1
  fi
}

# ---------------------------------------------------------------- main
printf '%sPYP extension installer%s %s · panel: %s · package manager: %s\n' "$B" "$RST" "$SCRIPT_VERSION" "$PANEL" "${PKG:-none}"
discover
[ "${#INSTALLS[@]}" -gt 0 ] || die "No PHP installation found. Pass one with --php=/path/to/php."

if [ "$OPT_LIST" = 1 ]; then
  step "PHP installations"
  printf '    %-8s %-12s %-10s %s\n' "PHP" "Type" "pyp" "Binary"
  for e in "${INSTALLS[@]}"; do
    pv="$(loaded_version "$(field "$e" 0)")"
    printf '    %-8s %-12s %-10s %s\n' "$(field "$e" 4)" "$(field "$e" 3)" "${pv:--}" "$(field "$e" 0)"
  done
  exit 0
fi

WORK="$(mktemp -d /tmp/pyp-install.XXXXXX)"
if [ "$OPT_UNINSTALL" = 0 ]; then
  if [ -n "$OPT_VERSION" ]; then VERSION="${OPT_VERSION#v}"
  elif [ -n "$OPT_SOURCE" ]; then VERSION="$(sed -n 's/.*PHP_PYP_VERSION *"\([^"]*\)".*/\1/p' "$OPT_SOURCE/php_pyp.h" | head -1)"
  else VERSION="$(latest_version)"; fi
  [ -n "$VERSION" ] || die "Could not determine the latest pyp-ext version (GitHub not reachable?). Use --version=X.Y.Z."
  info "Extension version: $B$VERSION$RST"
else
  VERSION=""
fi

SUMMARY=(); FAILED=0
for e in "${INSTALLS[@]}"; do process "$e"; done
restart_services

step "Summary"
printf '    %-8s %-12s %-10s %s\n' "PHP" "Type" "Before" "Now"
for s in "${SUMMARY[@]}"; do
  IFS='|' read -r a b c d <<< "$s"
  printf '    %-8s %-12s %-10s %s\n' "$a" "$b" "$c" "$d"
done
echo
if [ "$FAILED" = 1 ]; then
  err "Some PHP installations failed - see the messages above."
  exit 1
fi
info "Check the web server with a phpinfo() page (section \"PYP (ProtectYourePHP) support\") or:"
info "  php -r 'print_r(pyp_ext_info());'"
