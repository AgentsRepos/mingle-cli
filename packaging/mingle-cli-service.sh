#!/bin/sh
# Packaging helper installed beside mingle-cli. Not an upstream Mingle command.
#
#   run      systemd ExecStart: prepend tool paths, then exec
#            mingle-cli start --no-open with the bundled Node runtime
#   env      print the PATH and OAR_DSH_BIN that run would use
#   start    systemctl --user start, then print the console URL
#   stop     systemctl --user stop
#   restart  systemctl --user restart, then print the new console URL
#   status   systemctl --user status, plus the console URL when it is up
#   daemon-reload
#            systemctl --user daemon-reload. Does not start or enable.
#   update   install the latest published AgentsRepos/mingle-cli package
#            through install.sh (SHA256SUMS), then daemon-reload and restart.
#            Does not enable. Does not download earayu/Mingle.
#
# start、stop、restart、status、daemon-reload 在调用 systemctl --user 之前补齐空的
# XDG_RUNTIME_DIR 与 DBUS_SESSION_BUS_ADDRESS。已经设置的值不覆盖。
# 运行时目录或总线套接字不存在时只打印说明并退出，不执行 enable-linger，
# 也不 enable 单元。start、stop、restart、status 不会自动 daemon-reload。
# update 在安装成功后会补齐用户总线、daemon-reload，再 restart。
# 已经是最新已发布包装时不重装、不重启。run 不改这两个变量，也不调用 systemctl：
# systemd 的 ExecStart 已带上环境。
#
# start leaves an already running user unit alone. restart waits until the
# new process is listening and its admin token differs from the previous one.
# The URL is read from $MINGLE_HOME/runtime.json, or ~/.mingle/runtime.json.
# This helper does not run `mingle open` and does not enable the unit.
#
# PACKAGE_VERSION is this packaging revision (upstreamVersion-packagingRevision).
# mingle-cli --version prints only the upstream version, so update does not use it.
set -eu

PACKAGE_VERSION=0.4.16-2
INSTALLER_URL=https://raw.githubusercontent.com/AgentsRepos/mingle-cli/main/install.sh

USER_UNIT=mingle-cli
WAIT_SECONDS=90

usage() {
  cat <<'EOF'
Usage: mingle-cli-service <command>

Packaging helper for the mingle-cli systemd units. This is not an
upstream Mingle command, and it does not enable the unit.

  run       prepare PATH and OAR_DSH_BIN, then run mingle-cli start --no-open
            (systemd ExecStart). Extra arguments are passed through.
  env       print the PATH and OAR_DSH_BIN that run would use
  start     start the user unit if it is stopped, then print the console URL
  stop      stop the user unit
  restart   restart the user unit, then print the new console URL
  status    show the user unit status and, when listening, the console URL
  daemon-reload
            run systemctl --user daemon-reload so the user manager reloads
            unit files that changed on disk. This does not start, stop, or
            enable the unit.
  update    install the latest published mingle-cli package from this
            repository (AgentsRepos/mingle-cli) by running install.sh, which
            checks that release's SHA256SUMS. This does not download an
            earayu/Mingle archive and does not rebuild upstream source.
            ~/.local/bin is updated with install.sh --user and does not use
            sudo. /usr/bin uses install.sh --system (the .deb when it is
            published). /usr/local/bin uses install.sh --system-local so the
            archive stays under /usr/local and dpkg is not run. A system
            update that is not already root runs sudo and says so. If sudo
            is missing or fails, update stops and does not fall back to
            ~/.local. If this packaging version is already the latest
            published release, update says so and does not replace files or
            restart. If this build is newer than the published release, it
            does not downgrade. After a newer package is installed, update
            runs daemon-reload and then restart. restart prints the console
            URL, including #token=. update does not enable the unit.
  -h, --help
            show this help

start, stop, restart, status, and daemon-reload call systemctl --user.
update calls systemctl --user only after a newer package has been installed,
and then only for daemon-reload and restart.
If XDG_RUNTIME_DIR is unset or empty and /run/user/<uid> exists, it is set
to that directory. If DBUS_SESSION_BUS_ADDRESS is unset or empty and
$XDG_RUNTIME_DIR/bus is a socket, it is set to unix:path=$XDG_RUNTIME_DIR/bus.
Values that are already set are kept. If the runtime directory or bus
socket is missing, the command stops and tells you to run:
sudo loginctl enable-linger "$USER"
Do not run systemctl --user as root. The helper does not run enable-linger
and does not enable the unit. run does not change those two variables.
start, stop, restart, and status do not run daemon-reload. After a unit
file changes on disk, run daemon-reload, then start or restart. update is
the command that does both after it installs a newer package.
Releases through v0.4.16-1 do not include update. Until v0.4.16-2 is
published, upgrade once with install.sh.
EOF
}

resolve_self_dir() {
  source=$0
  while [ -L "$source" ]; do
    linkdir=$(CDPATH= cd -- "$(dirname -- "$source")" && pwd)
    source=$(readlink -- "$source")
    case $source in
      /*) ;;
      *) source=$linkdir/$source ;;
    esac
  done
  CDPATH= cd -- "$(dirname -- "$source")" && pwd
}

path_contains() {
  needle=$1
  rest=$2
  [ -n "$needle" ] || return 1
  [ -n "$rest" ] || return 1
  while [ -n "$rest" ]; do
    case $rest in
      "$needle"|"$needle":*) return 0 ;;
    esac
    case $rest in
      *:*) rest=${rest#*:} ;;
      *) return 1 ;;
    esac
  done
  return 1
}

add_dir() {
  dir=$1
  [ -n "$dir" ] || return 0
  [ -d "$dir" ] || return 0
  case $dir in
    *:*) return 0 ;;
  esac
  if path_contains "$dir" "$front"; then
    return 0
  fi
  if [ -n "$front" ]; then
    front=$front:$dir
  else
    front=$dir
  fi
}

trim() {
  text=$1
  while :; do
    case $text in
      [[:space:]]*) text=${text#?} ;;
      *[[:space:]]) text=${text%?} ;;
      *) break ;;
    esac
  done
  printf '%s' "$text"
}

service_home() {
  if [ -n "${HOME:-}" ]; then
    printf '%s\n' "$HOME"
    return 0
  fi
  entry=$(getent passwd "$(id -u)" 2>/dev/null || true)
  [ -n "$entry" ] || return 1
  rest=$entry
  n=0
  while [ "$n" -lt 5 ]; do
    rest=${rest#*:}
    n=$((n + 1))
  done
  home=${rest%%:*}
  [ -n "$home" ] || return 1
  printf '%s\n' "$home"
}

prepare_service_env() {
  if [ -n "${HOME:-}" ]; then
    home=$HOME
  else
    home=$(service_home) || {
      echo "mingle-cli-service: HOME is not set for this account" >&2
      exit 1
    }
    HOME=$home
    export HOME
  fi
  case $home in
    */) home=${home%/} ;;
  esac
  [ -n "$home" ] || {
    echo "mingle-cli-service: HOME is not set for this account" >&2
    exit 1
  }

  old_path=${PATH:-}
  front=""
  add_dir "$home/.local/share/mise/shims"
  add_dir "$home/.local/share/mise/installs/node/latest/bin"
  add_dir "$home/.local/bin"

  search_path=$old_path
  if [ -n "$front" ]; then
    if [ -n "$search_path" ]; then
      search_path=$front:$search_path
    else
      search_path=$front
    fi
  fi

  npm_bin=$(PATH="$search_path" command -v npm 2>/dev/null || true)
  if [ -n "$npm_bin" ]; then
    npm_out=$(PATH="$search_path" npm config get prefix 2>/dev/null || true)
    npm_prefix=""
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(trim "$line")
      [ -n "$line" ] || continue
      npm_prefix=$line
    done <<EOF
$npm_out
EOF
    case $npm_prefix in
      /*)
        case $npm_prefix in
          *[![:print:]]*|*:*) ;;
          *)
            add_dir "${npm_prefix%/}/bin"
            ;;
        esac
        ;;
    esac
  fi

  merged=$front
  saved_ifs=$IFS
  IFS=:
  set -f
  # shellcheck disable=SC2086
  for entry in $old_path; do
    if [ -n "$entry" ] && path_contains "$entry" "$front"; then
      continue
    fi
    if [ -n "$merged" ]; then
      merged=$merged:$entry
    else
      merged=$entry
    fi
  done
  set +f
  IFS=$saved_ifs
  PATH=$merged
  export PATH

  if [ -n "${OAR_DSH_BIN:-}" ]; then
    export OAR_DSH_BIN
    return 0
  fi
  found=$(command -v dsh 2>/dev/null || true)
  case $found in
    /*)
      OAR_DSH_BIN=$found
      export OAR_DSH_BIN
      ;;
  esac
}

# 测试把 MINGLE_CLI_SERVICE_RUNTIME_DIR 设成绝对路径，用来代替 /run/user/UID。
# 这不是用户配置。相对路径一律忽略。
user_runtime_candidate() {
  case ${MINGLE_CLI_SERVICE_RUNTIME_DIR:-} in
    /*)
      printf '%s\n' "$MINGLE_CLI_SERVICE_RUNTIME_DIR"
      ;;
    *)
      printf '%s\n' "/run/user/$(id -u)"
      ;;
  esac
}

# 只补空白变量。两枚变量都有值时返回 0，否则返回 1。这里不打印错误。
apply_user_bus() {
  bus_candidate=$(user_runtime_candidate)
  if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "$bus_candidate" ]; then
    XDG_RUNTIME_DIR=$bus_candidate
    export XDG_RUNTIME_DIR
  fi
  bus_runtime=${XDG_RUNTIME_DIR:-}
  if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "$bus_runtime" ] && [ -S "${bus_runtime}/bus" ]; then
    DBUS_SESSION_BUS_ADDRESS=unix:path=$bus_runtime/bus
    export DBUS_SESSION_BUS_ADDRESS
  fi
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]
}

# systemctl --user 专用。run 不调用。root 直接拒绝；目录或套接字不可用时说明下一步。
require_user_bus() {
  bus_uid=$(id -u)
  if [ "$bus_uid" -eq 0 ]; then
    cat >&2 <<'EOF'
mingle-cli-service: do not run systemctl --user as root.
A root shell has no session bus for the account that owns the user unit.
Run mingle-cli-service as that user. To keep that user's services after logout:

  sudo loginctl enable-linger "$USER"

This helper does not run enable-linger, and it does not enable the unit.
EOF
    return 1
  fi
  if apply_user_bus; then
    return 0
  fi
  bus_candidate=$(user_runtime_candidate)
  bus_runtime=${XDG_RUNTIME_DIR:-$bus_candidate}
  cat >&2 <<EOF
mingle-cli-service: cannot connect to the user service bus from this shell.
systemctl --user needs XDG_RUNTIME_DIR and DBUS_SESSION_BUS_ADDRESS.
XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-<unset>}
DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-<unset>}
The runtime directory checked was ${bus_candidate}. The bus socket checked was ${bus_runtime}/bus.
Do not run systemctl --user as root. A root shell has no session bus for your account.
Enable linger for your user, then start the user manager if the directory is still missing:

  sudo loginctl enable-linger "\$USER"
  sudo systemctl start user@${bus_uid}

This helper does not run those commands, and it does not enable the mingle-cli unit.
EOF
  return 1
}

user_systemctl() {
  command -v systemctl >/dev/null 2>&1 || {
    echo "mingle-cli-service: systemctl not found" >&2
    exit 127
  }
  require_user_bus || exit 1
  SYSTEMD_PAGER=cat systemctl --user "$@"
}

require_no_args() {
  if [ "$#" -gt 1 ]; then
    echo "mingle-cli-service: $1 takes no arguments" >&2
    usage >&2
    exit 2
  fi
}

runtime_file() {
  if [ -n "${MINGLE_HOME:-}" ]; then
    printf '%s\n' "${MINGLE_HOME%/}/runtime.json"
    return 0
  fi
  if [ -n "${HOME:-}" ]; then
    printf '%s\n' "${HOME%/}/.mingle/runtime.json"
    return 0
  fi
  return 1
}

runtime_fields() {
  rt_url=
  rt_token=
  file=$(runtime_file) || return 1
  [ -f "$file" ] || return 1
  text=$(cat "$file" 2>/dev/null || true)
  [ -n "$text" ] || return 1
  rt_url=$(printf '%s\n' "$text" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  rt_token=$(printf '%s\n' "$text" | sed -n 's/.*"adminToken"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  [ -n "$rt_url" ] && [ -n "$rt_token" ] || return 1
  case $rt_token in
    *[!A-Za-z0-9_-]*) return 1 ;;
  esac
  case $rt_url in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
}

runtime_token() {
  runtime_fields || return 1
  printf '%s\n' "$rt_token"
}

parse_host_port() {
  rest=$1
  case $rest in
    http://*) rest=${rest#http://} ;;
    https://*) rest=${rest#https://} ;;
    *) return 1 ;;
  esac
  rest=${rest%%#*}
  rest=${rest%%/*}
  case $rest in
    *:*)
      rt_host=${rest%:*}
      rt_port=${rest##*:}
      ;;
    *) return 1 ;;
  esac
  case $rt_host in
    ""|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  case $rt_port in
    ""|*[!0-9]*) return 1 ;;
  esac
}

tcp_open() {
  host=$1
  port=$2
  case $host in
    ""|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  case $port in
    ""|*[!0-9]*) return 1 ;;
  esac
  command -v bash >/dev/null 2>&1 || return 1
  if command -v timeout >/dev/null 2>&1; then
    if MINGLE_PROBE_HOST=$host MINGLE_PROBE_PORT=$port timeout 1 bash -c 'exec 3<>"/dev/tcp/${MINGLE_PROBE_HOST}/${MINGLE_PROBE_PORT}"' >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  if MINGLE_PROBE_HOST=$host MINGLE_PROBE_PORT=$port bash -c 'exec 3<>"/dev/tcp/${MINGLE_PROBE_HOST}/${MINGLE_PROBE_PORT}"' >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

live_console_url() {
  runtime_fields || return 1
  parse_host_port "$rt_url" || return 1
  tcp_open "$rt_host" "$rt_port" || return 1
  base=${rt_url%/}
  printf '%s\n' "${base}/#token=${rt_token}"
}

wait_console() {
  previous=$1
  deadline=$(( $(date +%s) + WAIT_SECONDS ))
  while :; do
    if user_systemctl is-active --quiet "$USER_UNIT"; then
      url=$(live_console_url || true)
      if [ -n "$url" ]; then
        token=${url##*#token=}
        if [ -z "$previous" ] || [ "$token" != "$previous" ]; then
          printf 'console: %s\n' "$url"
          return 0
        fi
      fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "mingle-cli-service: timed out waiting for the console URL" >&2
      return 1
    fi
    sleep 0.2
  done
}

cmd_start() {
  was_active=0
  if user_systemctl is-active --quiet "$USER_UNIT"; then
    was_active=1
  fi
  previous=
  if [ "$was_active" -eq 0 ]; then
    previous=$(runtime_token || true)
  fi
  user_systemctl start "$USER_UNIT"
  wait_console "$previous"
}

cmd_restart() {
  previous=$(runtime_token || true)
  user_systemctl restart "$USER_UNIT"
  wait_console "$previous"
}

cmd_status() {
  set +e
  user_systemctl --no-pager --full status "$USER_UNIT"
  code=$?
  set -e
  if user_systemctl is-active --quiet "$USER_UNIT"; then
    url=$(live_console_url || true)
    if [ -n "$url" ]; then
      printf 'console: %s\n' "$url"
    fi
  fi
  exit "$code"
}

cmd_run() {
  self_dir=$1
  shift
  prepare_service_env
  launcher=$self_dir/mingle-cli
  if [ ! -x "$launcher" ]; then
    echo "mingle-cli-service: launcher not found: $launcher" >&2
    exit 127
  fi
  exec "$launcher" start --no-open "$@"
}

# 测试把 MINGLE_CLI_SERVICE_INSTALL_ROOT 设成绝对路径，用来代替“脚本装在哪个 bin 目录”。
# 这不是用户配置。相对路径直接拒绝。未设置时用脚本自身所在目录。
installed_bin_dir() {
  case ${MINGLE_CLI_SERVICE_INSTALL_ROOT:-} in
    "")
      resolve_self_dir
      ;;
    /*)
      dir=$MINGLE_CLI_SERVICE_INSTALL_ROOT
      while :; do
        case $dir in
          */) dir=${dir%/} ;;
          *) break ;;
        esac
      done
      [ -n "$dir" ] || {
        echo "mingle-cli-service: MINGLE_CLI_SERVICE_INSTALL_ROOT is empty" >&2
        exit 2
      }
      printf '%s\n' "$dir"
      ;;
    *)
      echo "mingle-cli-service: MINGLE_CLI_SERVICE_INSTALL_ROOT must be an absolute path" >&2
      exit 2
      ;;
  esac
}

classify_install() {
  bin_dir=$(installed_bin_dir)
  home=$(service_home 2>/dev/null || true)
  case $home in
    */) home=${home%/} ;;
  esac
  install_kind=unknown
  install_flag=
  case $bin_dir in
    /usr/bin)
      install_kind=system
      install_flag=--system
      ;;
    /usr/local/bin)
      install_kind=system
      install_flag=--system-local
      ;;
    *)
      if [ -n "$home" ] && [ "$bin_dir" = "$home/.local/bin" ]; then
        install_kind=user
        install_flag=--user
      fi
      ;;
  esac
}

pkg_split() {
  pkg_text=$1
  case $pkg_text in
    v*) pkg_text=${pkg_text#v} ;;
  esac
  case $pkg_text in
    *.*.*-*) ;;
    *) return 1 ;;
  esac
  pkg_rev=${pkg_text##*-}
  pkg_base=${pkg_text%-*}
  case $pkg_rev in
    ""|*[!0-9]*) return 1 ;;
  esac
  case $pkg_base in
    *.*.*) ;;
    *) return 1 ;;
  esac
  pkg_major=${pkg_base%%.*}
  pkg_rest=${pkg_base#*.}
  pkg_minor=${pkg_rest%%.*}
  pkg_patch=${pkg_rest#*.}
  case $pkg_major in ""|*[!0-9]*) return 1 ;; esac
  case $pkg_minor in ""|*[!0-9]*) return 1 ;; esac
  case $pkg_patch in ""|*[!0-9]*|*.*) return 1 ;; esac
}

pkg_num() {
  n=$1
  while :; do
    case $n in
      0) break ;;
      0*) n=${n#0} ;;
      *) break ;;
    esac
  done
  [ -n "$n" ] || n=0
  printf '%s' "$n"
}

# stdout is newer, older, or same: how $1 compares with $2.
# return 1 when either value is not <upstream>-<revision>.
pkg_relation() {
  pkg_split "$1" || return 1
  a_major=$(pkg_num "$pkg_major")
  a_minor=$(pkg_num "$pkg_minor")
  a_patch=$(pkg_num "$pkg_patch")
  a_rev=$(pkg_num "$pkg_rev")
  pkg_split "$2" || return 1
  b_major=$(pkg_num "$pkg_major")
  b_minor=$(pkg_num "$pkg_minor")
  b_patch=$(pkg_num "$pkg_patch")
  b_rev=$(pkg_num "$pkg_rev")
  if [ "$a_major" -ne "$b_major" ]; then
    if [ "$a_major" -gt "$b_major" ]; then printf 'newer\n'; else printf 'older\n'; fi
    return 0
  fi
  if [ "$a_minor" -ne "$b_minor" ]; then
    if [ "$a_minor" -gt "$b_minor" ]; then printf 'newer\n'; else printf 'older\n'; fi
    return 0
  fi
  if [ "$a_patch" -ne "$b_patch" ]; then
    if [ "$a_patch" -gt "$b_patch" ]; then printf 'newer\n'; else printf 'older\n'; fi
    return 0
  fi
  if [ "$a_rev" -ne "$b_rev" ]; then
    if [ "$a_rev" -gt "$b_rev" ]; then printf 'newer\n'; else printf 'older\n'; fi
    return 0
  fi
  printf 'same\n'
}

resolve_installer() {
  if [ -n "${MINGLE_CLI_INSTALL_SH:-}" ]; then
    case $MINGLE_CLI_INSTALL_SH in
      /*)
        if [ ! -f "$MINGLE_CLI_INSTALL_SH" ]; then
          echo "mingle-cli-service: MINGLE_CLI_INSTALL_SH not found: $MINGLE_CLI_INSTALL_SH" >&2
          exit 1
        fi
        printf '%s\n' "$MINGLE_CLI_INSTALL_SH"
        return 0
        ;;
      *)
        echo "mingle-cli-service: MINGLE_CLI_INSTALL_SH must be an absolute path" >&2
        exit 2
        ;;
    esac
  fi
  self=$(resolve_self_dir)
  if [ -f "$self/install.sh" ]; then
    printf '%s\n' "$self/install.sh"
    return 0
  fi
  case $self in
    */bin)
      bundled=${self%/bin}/lib/mingle-cli/install.sh
      if [ -f "$bundled" ]; then
        printf '%s\n' "$bundled"
        return 0
      fi
      ;;
  esac
  command -v curl >/dev/null 2>&1 || {
    echo "mingle-cli-service: install.sh is not bundled with this copy, and curl is not available to fetch it." >&2
    exit 1
  }
  install_tmp=$(mktemp)
  printf '%s\n' "mingle-cli-service: this copy does not include install.sh. Fetching ${INSTALLER_URL}." >&2
  printf '%s\n' "mingle-cli-service: that is the same installer as the documented one-line install. Package files are still checked with the release SHA256SUMS." >&2
  curl -fsSL -o "$install_tmp" "$INSTALLER_URL" || {
    echo "mingle-cli-service: could not download install.sh" >&2
    exit 1
  }
  first=$(sed -n '1p' "$install_tmp" || true)
  case $first in
    "#!"*) ;;
    *)
      echo "mingle-cli-service: downloaded install.sh does not start with a shell shebang" >&2
      exit 1
      ;;
  esac
  if ! grep -q 'SHA256SUMS' "$install_tmp"; then
    echo "mingle-cli-service: downloaded install.sh does not verify SHA256SUMS" >&2
    exit 1
  fi
  printf '%s\n' "$install_tmp"
}

run_installer() {
  if [ "$install_kind" = user ]; then
    home=$(service_home) || {
      echo "mingle-cli-service: HOME is not set, so the user-prefix install was not changed" >&2
      exit 1
    }
    case $home in
      */) home=${home%/} ;;
    esac
    printf '%s\n' "mingle-cli-service: updating the user install under ${home}/.local"
    printf '%s\n' "mingle-cli-service: running install.sh --user. sudo is not used."
    env -u MINGLE_CLI_DOWNLOAD sh "$installer" --user
    return 0
  fi
  printf '%s\n' "mingle-cli-service: updating the system install at ${bin_dir}."
  if [ "$install_flag" = --system-local ]; then
    printf '%s\n' "mingle-cli-service: install.sh --system-local checks SHA256SUMS and unpacks the archive under /usr/local. dpkg is not used, so a second copy is not added in /usr."
  else
    printf '%s\n' "mingle-cli-service: install.sh --system checks SHA256SUMS, then installs the .deb with dpkg when that package is listed and dpkg is available. Otherwise it unpacks the archive under /usr/local."
  fi
  printf '%s\n' "mingle-cli-service: the systemd unit is not enabled."
  if [ "$(id -u)" -eq 0 ]; then
    env -u MINGLE_CLI_DOWNLOAD sh "$installer" "$install_flag"
    return 0
  fi
  if ! command -v sudo >/dev/null 2>&1; then
    cat >&2 <<EOF
mingle-cli-service: sudo is required to update the system install and was not found.
mingle-cli-service: the install was not changed. A user-prefix copy was not created.
mingle-cli-service: re-run as root: sh ${installer} ${install_flag}
EOF
    exit 1
  fi
  printf '%s\n' "mingle-cli-service: requesting sudo to run install.sh ${install_flag}. A password prompt is expected when this account has no cached sudo credential."
  if ! sudo -- env -u MINGLE_CLI_DOWNLOAD sh "$installer" "$install_flag"; then
    cat >&2 <<EOF
mingle-cli-service: sudo install.sh ${install_flag} failed.
mingle-cli-service: the system install was not changed. A user-prefix install was not used instead.
EOF
    exit 1
  fi
}

cmd_update() {
  install_tmp=
  trap 'if [ -n "${install_tmp:-}" ]; then rm -f "$install_tmp"; fi' EXIT
  classify_install
  if [ "$install_kind" = unknown ]; then
    cat >&2 <<'EOF'
mingle-cli-service: this copy is not a user install ($HOME/.local/bin) or a system install (/usr/bin or /usr/local/bin).
mingle-cli-service: not installing another copy, and not modifying this directory.
mingle-cli-service: an unpacked archive is not upgraded in place. Install the latest published mingle-cli package with install.sh.
EOF
    exit 1
  fi
  installer=$(resolve_installer)
  published_text=$(sh "$installer" --print-latest) || {
    echo "mingle-cli-service: could not read the latest published mingle-cli release" >&2
    exit 1
  }
  published=$(trim "$published_text")
  case $published in
    *'
'*)
      echo "mingle-cli-service: unexpected release tag: ${published}" >&2
      exit 1
      ;;
  esac
  case $published in
    v[0-9]*|[0-9]*) ;;
    *)
      echo "mingle-cli-service: unexpected release tag: ${published}" >&2
      exit 1
      ;;
  esac
  relation=$(pkg_relation "$PACKAGE_VERSION" "$published") || {
    echo "mingle-cli-service: cannot compare installed ${PACKAGE_VERSION} with published tag ${published}" >&2
    echo "mingle-cli-service: not changing the install. The published tag is not a packaging version, so update will not guess. Run install.sh yourself to reinstall; that replaces this install with whatever release install.sh selects." >&2
    exit 1
  }
  case $relation in
    same)
      cat <<EOF
mingle-cli-service: already at the latest published mingle-cli release ${published}.
mingle-cli-service: installed packaging version is ${PACKAGE_VERSION}. Leaving the current files in place.
mingle-cli-service: not reinstalling, and not restarting. mingle-cli --version only prints the upstream version, so it is not used for this check.
EOF
      return 0
      ;;
    newer)
      cat <<EOF
mingle-cli-service: this install is mingle-cli ${PACKAGE_VERSION}, which is newer than the latest published release ${published}.
mingle-cli-service: not downgrading, and not restarting.
mingle-cli-service: reinstalling the published release would replace this newer packaging with the older published package. That is why it was skipped.
mingle-cli-service: this compares packaging versions of AgentsRepos/mingle-cli. It does not download earayu/Mingle.
EOF
      return 0
      ;;
    older) ;;
    *)
      echo "mingle-cli-service: cannot compare installed ${PACKAGE_VERSION} with published tag ${published}" >&2
      exit 1
      ;;
  esac

  printf '%s\n' "mingle-cli-service: installed packaging version is ${PACKAGE_VERSION}; latest published release is ${published}."
  printf '%s\n' "mingle-cli-service: this updates the AgentsRepos/mingle-cli package. It does not download an earayu/Mingle archive and does not rebuild upstream source."
  run_installer
  printf '%s\n' "mingle-cli-service: package install succeeded. Reloading the user manager, then restarting the user unit."
  printf '%s\n' "mingle-cli-service: this does not enable the unit."
  if [ "$(id -u)" -eq 0 ]; then
    cat >&2 <<'EOF'
mingle-cli-service: the package update finished, but this shell is root.
mingle-cli-service: the user unit was not reloaded or restarted. Run these as the account that owns it:
  mingle-cli-service daemon-reload
  mingle-cli-service restart
EOF
    exit 1
  fi
  user_systemctl daemon-reload
  cmd_restart
}

main() {
  cmd=${1:-}
  case $cmd in
    -h|--help|help)
      usage
      ;;
    "")
      usage >&2
      exit 2
      ;;
    env)
      require_no_args "$@"
      prepare_service_env
      # 能补上就打印。目录或套接字不存在时仍只报告 PATH 与 OAR_DSH_BIN。
      apply_user_bus || true
      printf 'PATH=%s\n' "$PATH"
      printf 'OAR_DSH_BIN=%s\n' "${OAR_DSH_BIN:-}"
      if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
        printf 'XDG_RUNTIME_DIR=%s\n' "$XDG_RUNTIME_DIR"
      fi
      if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        printf 'DBUS_SESSION_BUS_ADDRESS=%s\n' "$DBUS_SESSION_BUS_ADDRESS"
      fi
      ;;
    run)
      shift
      cmd_run "$(resolve_self_dir)" "$@"
      ;;
    start)
      require_no_args "$@"
      cmd_start
      ;;
    stop)
      require_no_args "$@"
      user_systemctl stop "$USER_UNIT"
      ;;
    restart)
      require_no_args "$@"
      cmd_restart
      ;;
    status)
      require_no_args "$@"
      cmd_status
      ;;
    daemon-reload)
      require_no_args "$@"
      user_systemctl daemon-reload
      ;;
    update)
      require_no_args "$@"
      cmd_update
      ;;
    *)
      echo "mingle-cli-service: unknown command: $cmd" >&2
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
