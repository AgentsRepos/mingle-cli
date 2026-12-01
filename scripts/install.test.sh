#!/bin/sh
# Offline checks for install.sh. The network install is exercised separately.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
install=${root}/install.sh

fail() {
  printf 'install.test: %s\n' "$1" >&2
  exit 1
}

make_uname() {
  dir=$1
  mkdir -p "$dir"
  cat > "${dir}/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -s) printf '%s\n' "$FAKE_OS" ;;
  -m) printf '%s\n' "$FAKE_MACHINE" ;;
  *) printf '%s\n' "$FAKE_OS" ;;
esac
EOF
  chmod 755 "${dir}/uname"
}

expect_reject() {
  label=$1
  os=$2
  machine=$3
  bin=$(mktemp -d)
  make_uname "$bin"
  set +e
  out=$(FAKE_OS="$os" FAKE_MACHINE="$machine" PATH="${bin}:${PATH}" sh "$install" 2>&1)
  code=$?
  set -e
  rm -rf "$bin"
  [ "$code" -ne 0 ] || fail "${label} exited 0: ${out}"
  printf '%s\n' "$out" | grep -q 'only Linux amd64 and arm64 are supported' || fail "${label} missing support error: ${out}"
  printf 'ok %s\n' "$label"
}

sh -n "$install"
expect_reject "darwin" Darwin x86_64
expect_reject "linux-i686" Linux i686
expect_reject "linux-armv7" Linux armv7l

work=$(mktemp -d)
bin=$(mktemp -d)
make_uname "$bin"
cat > "${bin}/sudo" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "${bin}/sudo"
cat > "${bin}/curl" <<'EOF'
#!/bin/sh
out=
url=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -H) shift 2 ;;
    -fsSL) shift ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "$CURL_LOG"
case "$url" in
  */releases/latest) cat "$API_BODY" ;;
  *)
    base=${url##*/}
    if [ -n "$out" ] && [ -f "${FIXTURE_DIR}/$base" ]; then
      cp "${FIXTURE_DIR}/$base" "$out"
      exit 0
    fi
    printf 'unexpected download %s\n' "$url" >&2
    exit 1
    ;;
esac
EOF
chmod 755 "${bin}/curl"

pkg_dir=${work}/pkg
mkdir -p "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/runtime" \
  "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/payload/dist/cli"
printf '%s\n' '#!/bin/sh' 'echo 0.4.16' > "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/mingle-cli"
printf '%s\n' '#!/bin/sh' 'echo service' > "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/mingle-cli-service"
printf 'node\n' > "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/runtime/node"
printf 'console\n' > "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/payload/dist/cli/main.js"
chmod 755 "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/mingle-cli" \
  "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/mingle-cli-service" \
  "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64/runtime/node"
tar -C "$pkg_dir" -czf "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64.tar.gz" mingle-cli-0.4.16-1-linux-amd64
printf 'deb\n' > "$pkg_dir/mingle-cli_0.4.16-1_amd64.deb"
(
  cd "$pkg_dir"
  sha256sum mingle-cli-0.4.16-1-linux-amd64.tar.gz mingle-cli_0.4.16-1_amd64.deb > SHA256SUMS
)
api=${work}/api.json
cat > "$api" <<'EOF'
{
  "tag_name": "v0.4.16-1",
  "assets": [
    {"browser_download_url": "https://example.test/releases/download/v0.4.16-1/SHA256SUMS"},
    {"browser_download_url": "https://example.test/releases/download/v0.4.16-1/mingle-cli-0.4.16-1-linux-amd64.tar.gz"},
    {"browser_download_url": "https://example.test/releases/download/v0.4.16-1/mingle-cli_0.4.16-1_amd64.deb"}
  ]
}
EOF

local_dir=${work}/local
mkdir -p "$local_dir"
cp "$pkg_dir/SHA256SUMS" "$pkg_dir/mingle-cli-0.4.16-1-linux-amd64.tar.gz" "$local_dir/"
log=${work}/curl.log
: > "$log"
home=${work}/home
mkdir -p "$home"
(
  cd "$local_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="$log" FIXTURE_DIR="$pkg_dir" \
    HOME="$home" PATH="${bin}:${PATH}" \
    sh "$install"
)
grep -q 'releases/latest' "$log" || fail "local install did not ask which release is current"
if grep -q 'linux-amd64.tar.gz' "$log"; then
  fail "local install downloaded the archive: $(cat "$log")"
fi
got=$("$home/.local/bin/mingle-cli")
[ "$got" = "0.4.16" ] || fail "local launcher printed ${got}"
got_service=$("$home/.local/bin/mingle-cli-service")
[ "$got_service" = "service" ] || fail "service helper printed ${got_service}"
printf 'ok local archive\n'

dl=${work}/download
mkdir -p "$dl"
log2=${work}/curl-download.log
: > "$log2"
(
  cd "$dl"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="$log2" FIXTURE_DIR="$pkg_dir" \
    PATH="${bin}:${PATH}" \
    sh "$install" --download
)
[ -f "$dl/SHA256SUMS" ] || fail "download mode did not save SHA256SUMS"
[ -f "$dl/mingle-cli-0.4.16-1-linux-amd64.tar.gz" ] || fail "download mode did not save the archive"
[ -f "$dl/mingle-cli_0.4.16-1_amd64.deb" ] || fail "download mode did not save the deb"
[ ! -e "$dl/install.sh" ] || fail "download mode wrote install.sh"
[ ! -e "$dl/.local" ] || fail "download mode installed files"
printf 'ok download mode\n'

ok_bin=${work}/bin-ok
mkdir -p "$ok_bin"
cat > "${ok_bin}/sudo" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
exit 0
EOF
chmod 755 "${ok_bin}/sudo"
cat > "${ok_bin}/dpkg" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$DPKG_LOG"
exit 0
EOF
chmod 755 "${ok_bin}/dpkg"
id_bin=${work}/bin-id
mkdir -p "$id_bin"
cat > "${id_bin}/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
  printf '%s\n' 0
  exit 0
fi
exec /usr/bin/id "$@"
EOF
chmod 755 "${id_bin}/id"

print_dir=${work}/print-latest
mkdir -p "$print_dir"
logp=${work}/curl-print.log
: > "$logp"
got=$(
  cd "$print_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="$logp" FIXTURE_DIR="$pkg_dir" \
    PATH="${bin}:${PATH}" \
    sh "$install" --print-latest
)
[ "$got" = "v0.4.16-1" ] || fail "print-latest printed ${got}"
grep -q 'releases/latest' "$logp" || fail "print-latest did not ask for the release"
if grep -E -q 'tar\.gz|\.deb' "$logp"; then
  fail "print-latest downloaded a package: $(cat "$logp")"
fi
[ ! -e "$print_dir/.local" ] || fail "print-latest installed files"
printf 'ok print-latest\n'

set +e
bad=$(FAKE_OS=Linux FAKE_MACHINE=x86_64 PATH="${bin}:${PATH}" sh "$install" --print-latest --user 2>&1)
code=$?
set -e
[ "$code" -ne 0 ] || fail "print-latest --user exited 0: ${bad}"
printf '%s\n' "$bad" | grep -q 'only prints the release tag' || fail "print-latest --user: ${bad}"
printf 'ok print-latest rejects install flags\n'

set +e
bad=$(FAKE_OS=Linux FAKE_MACHINE=x86_64 PATH="${bin}:${PATH}" sh "$install" --user --system 2>&1)
code=$?
set -e
[ "$code" -ne 0 ] || fail "--user --system exited 0: ${bad}"
printf '%s\n' "$bad" | grep -q 'pass only one' || fail "--user --system: ${bad}"
printf 'ok conflicting modes\n'

user_home=${work}/user-home
mkdir -p "$user_home"
user_dir=${work}/user-mode
mkdir -p "$user_dir"
sudo_log=${work}/sudo-user.log
: > "$sudo_log"
(
  cd "$user_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="${work}/curl-user.log" FIXTURE_DIR="$pkg_dir" \
    HOME="$user_home" SUDO_LOG="$sudo_log" PATH="${ok_bin}:${bin}:${PATH}" \
    sh "$install" --user
)
[ ! -s "$sudo_log" ] || fail "--user called sudo: $(cat "$sudo_log")"
[ -x "$user_home/.local/bin/mingle-cli" ] || fail "--user did not install under ~/.local"
got=$("$user_home/.local/bin/mingle-cli")
[ "$got" = "0.4.16" ] || fail "--user launcher printed ${got}"
printf 'ok --user ignores sudo\n'

set +e
sys_out=$(FAKE_OS=Linux FAKE_MACHINE=x86_64 PATH="${bin}:${PATH}" sh "$install" --system 2>&1)
code=$?
set -e
[ "$code" -ne 0 ] || fail "--system without root exited 0: ${sys_out}"
printf '%s\n' "$sys_out" | grep -q 'system install requires root' || fail "--system message: ${sys_out}"
printf '%s\n' "$sys_out" | grep -q -- '--system' || fail "--system did not name the flag: ${sys_out}"
printf 'ok --system refuses without root\n'

set +e
loc_out=$(FAKE_OS=Linux FAKE_MACHINE=x86_64 PATH="${bin}:${PATH}" sh "$install" --system-local 2>&1)
code=$?
set -e
[ "$code" -ne 0 ] || fail "--system-local without root exited 0: ${loc_out}"
printf '%s\n' "$loc_out" | grep -q 'system install requires root' || fail "--system-local message: ${loc_out}"
printf 'ok --system-local refuses without root\n'

sys_dir=${work}/system-mode
mkdir -p "$sys_dir"
dpkg_log=${work}/dpkg.log
: > "$dpkg_log"
sudo_sys=${work}/sudo-system.log
: > "$sudo_sys"
(
  cd "$sys_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="${work}/curl-system.log" FIXTURE_DIR="$pkg_dir" \
    SUDO_LOG="$sudo_sys" DPKG_LOG="$dpkg_log" \
    PATH="${id_bin}:${ok_bin}:${bin}:${PATH}" \
    sh "$install" --system
)
grep -q -- '-i ' "$dpkg_log" || fail "--system did not run dpkg: $(cat "$dpkg_log")"
[ ! -s "$sudo_sys" ] || fail "--system as root called sudo: $(cat "$sudo_sys")"
printf 'ok --system uses dpkg when root\n'

local_prefix=${work}/sys-prefix
loc_dir=${work}/system-local
mkdir -p "$loc_dir"
dpkg_local=${work}/dpkg-local.log
: > "$dpkg_local"
(
  cd "$loc_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="${work}/curl-local.log" FIXTURE_DIR="$pkg_dir" \
    DPKG_LOG="$dpkg_local" \
    MINGLE_CLI_SYSTEM_PREFIX="$local_prefix" \
    PATH="${id_bin}:${ok_bin}:${bin}:${PATH}" \
    sh "$install" --system-local
)
[ ! -s "$dpkg_local" ] || fail "--system-local called dpkg: $(cat "$dpkg_local")"
[ -x "$local_prefix/bin/mingle-cli" ] || fail "--system-local did not install the launcher"
[ -x "$local_prefix/bin/mingle-cli-service" ] || fail "--system-local did not install the helper"
printf 'ok --system-local keeps the archive prefix\n'

auto_dir=${work}/auto-sudo
mkdir -p "$auto_dir"
auto_home=${work}/auto-home
mkdir -p "$auto_home"
auto_sudo=${work}/sudo-auto.log
: > "$auto_sudo"
(
  cd "$auto_dir"
  FAKE_OS=Linux FAKE_MACHINE=x86_64 \
    API_BODY="$api" CURL_LOG="${work}/curl-auto.log" FIXTURE_DIR="$pkg_dir" \
    HOME="$auto_home" SUDO_LOG="$auto_sudo" \
    PATH="${ok_bin}:${bin}:${PATH}" \
    sh "$install"
)
grep -q 'dpkg' "$auto_sudo" || fail "auto mode with passwordless sudo did not use sudo for dpkg: $(cat "$auto_sudo")"
[ ! -e "$auto_home/.local/bin/mingle-cli" ] || fail "auto mode installed a user prefix beside sudo"
printf 'ok auto mode still uses passwordless sudo\n'

rm -rf "$work" "$bin"
printf 'install.test: ok\n'
