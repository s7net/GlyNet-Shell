#!/usr/bin/env bash
# Must keep working on macOS's bash 3.2 and on mawk (no ${x,,}, no [[:space:]] in awk).
set -euo pipefail

APP="gsh"
VERSION="2.2.0"

SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"
GSH_ENV_FILE="$SSH_DIR/.gsh.env"
UNDO_DIR="$SSH_DIR/.gsh-undo"
UNDO_KEEP=20
KEYS_FILE="$SSH_DIR/.gsh-keys" # servers where the key is installed or was declined
SAVED_FILE="$SSH_DIR/.gsh-commands" # name<TAB>target<TAB>command
BIN_DIR="$HOME/bin"
GSH_URL="${GSH_URL:-https://raw.githubusercontent.com/s7net/GlyNet-Shell/refs/heads/main/gsh}"

COMMANDS="add update rm ls sort undo init run check cp pub key pull tunnel save do forget backup restore completion self-update version help"
DIRECT_USERS="root ubuntu admin"

mkdir -p "$SSH_DIR" "$BIN_DIR"
chmod 700 "$SSH_DIR"
touch "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"

# Defaults (overridden by ~/.ssh/.gsh.env)
DEFAULT_IDENTITY="$HOME/.ssh/id_ed25519"
SETUP_SSH_URL="https://scripts.glynet.org/setup-ssh.sh"
TG_BOT_TOKEN=""
TG_CHAT_ID=""
BACKUP_ZIP_PASS=""
RESOLVE_HOST_BEFORE_CONNECT="1"
RESOLVE_PREFER="ipv4" # ipv4|ipv6|any

if [[ -f "$GSH_ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$GSH_ENV_FILE"
fi

# gsh 1.x saved secrets as a literal $'\n<secret>'; recover the real value.
unmangle() {
  local v="$1"
  if [[ "$v" == "\$'\\n"*"'" ]]; then
    v="${v#"\$'\\n"}"
    v="${v%"'"}"
  fi
  printf '%s' "$v"
}
TG_BOT_TOKEN="$(unmangle "$TG_BOT_TOKEN")"
BACKUP_ZIP_PASS="$(unmangle "$BACKUP_ZIP_PASS")"

# ---------- helpers ----------

has_cmd() { command -v "$1" >/dev/null 2>&1; }
die() { echo "❌ $*" >&2; exit 1; }
expand_tilde() { case "$1" in "~/"*) printf '%s' "$HOME/${1#"~/"}" ;; *) printf '%s' "$1" ;; esac; }

prompt() {
  local label="$1" default="${2:-}" v
  read -r -p "$label${default:+ [$default]}: " v
  printf '%s\n' "${v:-$default}"
}

prompt_secret() {
  local label="$1" default="${2:-}" v
  read -r -s -p "$label${default:+ [set]}: " v
  echo >&2 # stdout is captured by the caller
  printf '%s\n' "${v:-$default}"
}

confirm_yn() {
  local ans
  while true; do
    read -r -p "$1 (y/n): " ans || return 1
    case "$ans" in
      [Yy]|[Yy][Ee][Ss]) return 0 ;;
      [Nn]|[Nn][Oo]) return 1 ;;
      *) echo "Please answer y or n." ;;
    esac
  done
}

save_gsh_env() {
  local k
  (
    umask 077
    for k in DEFAULT_IDENTITY SETUP_SSH_URL TG_BOT_TOKEN TG_CHAT_ID BACKUP_ZIP_PASS \
      RESOLVE_HOST_BEFORE_CONNECT RESOLVE_PREFER; do
      printf '%s=%q\n' "$k" "${!k}"
    done > "$GSH_ENV_FILE"
  )
  chmod 600 "$GSH_ENV_FILE"
}

# ---------- ~/.ssh/config editing ----------
# Tags live inside the Host block as a comment:  "  #gsh-tags: iran web"

replace_config() {
  # A symlinked config (dotfiles repo) must stay a symlink.
  if [[ -L "$SSH_CONFIG" ]]; then
    cat "$1" > "$SSH_CONFIG"
    rm -f "$1"
  else
    chmod 600 "$1"
    mv "$1" "$SSH_CONFIG"
  fi
}

# Install a new config, keeping the old one for `gsh undo`.
commit_config() {
  local new="$1" files last=0 n
  if cmp -s "$new" "$SSH_CONFIG"; then rm -f "$new"; return 0; fi
  mkdir -p "$UNDO_DIR"
  chmod 700 "$UNDO_DIR"
  files=("$UNDO_DIR"/config.*)
  if [[ -e "${files[0]}" ]]; then
    last="${files[${#files[@]}-1]##*.}"
    n=$(( ${#files[@]} - UNDO_KEEP + 1 ))
    while (( n > 0 )); do n=$((n - 1)); rm -f "${files[$n]}"; done
  fi
  cp -p "$SSH_CONFIG" "$UNDO_DIR/config.$(printf '%06d' $((10#$last + 1)))"
  replace_config "$new"
}

work_copy() {
  local w
  w="$(mktemp "$SSH_DIR/.gsh-tmp.XXXXXX")"
  cat "$SSH_CONFIG" > "$w"
  echo "$w"
}

# block_edit rm <file> <name>  |  block_edit set <file> <name> <key> <value>
# An empty value removes the key. Every other line is kept as is.
block_edit() {
  local file="$2" out
  out="$(mktemp "$SSH_DIR/.gsh-tmp.XXXXXX")"
  MODE="$1" NAME="$3" KEY="${4:-}" VAL="${5:-}" awk '
    BEGIN { mode=ENVIRON["MODE"]; name=ENVIRON["NAME"]; key=ENVIRON["KEY"]; val=ENVIRON["VAL"] }
    { kw=tolower($1) }
    kw=="host" || kw=="match" {
      printf "%s", pending; pending=""
      hit = (kw=="host" && NF==2 && $2==name)
      if (hit && mode=="rm") next
      print
      if (hit && val!="") print "  " key " " val
      next
    }
    hit && mode=="rm" {
      # Blank lines and unindented comments may belong to the next block.
      if ($0 ~ /^[ \t]*$/ || $0 ~ /^#/) pending = pending $0 "\n"; else pending=""
      next
    }
    hit { k=$0; sub(/^[ \t]+/, "", k); sub(/[ \t=].*$/, "", k); if (tolower(k)==tolower(key)) next }
    { print }
    END { printf "%s", pending }
  ' "$file" | cat -s > "$out"
  mv "$out" "$file"
}

block_get() {
  NAME="$1" KEY="$2" awk '
    BEGIN { name=ENVIRON["NAME"]; key=tolower(ENVIRON["KEY"]) }
    { kw=tolower($1) }
    kw=="host" || kw=="match" { hit=(kw=="host" && NF==2 && $2==name); next }
    hit && !done {
      line=$0; sub(/^[ \t]+/, "", line); k=line; sub(/[ \t=].*$/, "", k)
      if (tolower(k)==key) { v=substr(line, length(k)+1); sub(/^[ \t=]+/, "", v); print v; done=1 }
    }
  ' "$SSH_CONFIG"
}

# list_hosts [tag]
list_hosts() {
  TAG="${1:-}" awk '
    BEGIN { tag=ENVIRON["TAG"] }
    tolower($1)=="match" { n=0 }
    tolower($1)=="host" {
      n=0
      for (i=2; i<=NF; i++) if ($i !~ /[*?!\[]/) { names[++n]=$i; if (tag=="") print $i }
    }
    tag!="" && $1=="#gsh-tags:" {
      for (i=2; i<=NF; i++) if ($i==tag) for (j=1; j<=n; j++) print names[j]
    }
  ' "$SSH_CONFIG" | sort -fu
}

list_tags() { awk '$1=="#gsh-tags:" { for (i=2; i<=NF; i++) print "@" $i }' "$SSH_CONFIG" | sort -fu; }

is_host() { list_hosts | grep -qxF -e "$1"; }

# A block we can edit: "Host <name>" alone on its line.
own_block() {
  NAME="$1" awk 'tolower($1)=="host" && NF==2 && $2==ENVIRON["NAME"] {f=1} END {exit !f}' "$SSH_CONFIG"
}

require_block() {
  own_block "$1" && return 0
  is_host "$1" && die "'$1' shares its Host line with other names. Edit ~/.ssh/config by hand."
  die "No such server: $1"
}

# "@tag", "@all" or a server name -> server names
select_hosts() {
  local out
  case "$1" in
    @all) out="$(list_hosts)" ;;
    @*) out="$(list_hosts "${1#@}")" ;;
    *) is_host "$1" || die "No such server: $1"; out="$1" ;;
  esac
  [[ -n "$out" ]] || die "No servers match $1"
  echo "$out"
}

valid_host() { [[ -n "$1" && "$1" != -* && "$1" != *[[:space:]]* ]] || die "Invalid host: '$1'"; }
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 > 0 && 10#$1 < 65536 )) || die "Invalid port: '$1'"; }
valid_user() { [[ -n "$1" && "$1" != -* && "$1" != *[[:space:]]* ]] || die "Invalid user: '$1'"; }

quote_path() { case "$1" in \"*) printf '%s' "$1" ;; *" "*) printf '"%s"' "$1" ;; *) printf '%s' "$1" ;; esac; }

# ---------- connecting ----------

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ipv6() { [[ "$1" =~ ^[0-9A-Fa-f:.]+$ && "$1" == *:*:* ]]; }
is_ip() { is_ipv4 "$1" || is_ipv6 "$1"; }

resolve_fresh_ip() {
  local ips=""
  if has_cmd getent; then
    ips="$(getent ahosts "$1" 2>/dev/null | awk '{print $1}' || true)"
  fi
  if [[ -z "$ips" ]] && has_cmd host; then
    ips="$(host "$1" 2>/dev/null | awk '/ has (IPv6 )?address / {print $NF}' || true)"
  fi
  awk -v p="$2" '
    !d && $1!="" && (p=="ipv4" ? $1 !~ /:/ : p=="ipv6" ? $1 ~ /:/ : 1) { print $1; d=1 }
  ' <<<"$ips"
}

SSH_OPTS=()

# Fill SSH_OPTS for a configured alias (fresh DNS lookup when enabled).
opts_for_alias() {
  local info hostname jump ip
  SSH_OPTS=()
  [[ "$RESOLVE_HOST_BEFORE_CONNECT" == "1" ]] || return 0
  info="$(ssh -G "$1" 2>/dev/null || true)"
  hostname="$(awk '$1=="hostname"{print $2}' <<<"$info")"
  jump="$(awk '($1=="proxyjump" || $1=="proxycommand") && $2!="none"{print $2}' <<<"$info")"
  # Behind a jump server the name must be resolved there, not here.
  if [[ -z "$hostname" || -n "$jump" ]] || is_ip "$hostname"; then return 0; fi
  ip="$(resolve_fresh_ip "$hostname" "$RESOLVE_PREFER")"
  [[ -n "$ip" ]] || return 0
  SSH_OPTS=(-o "HostName=$ip" -o "HostKeyAlias=$hostname" -o CheckHostIP=yes)
}

# Fill SSH_OPTS for an address that is not in the config.
opts_for_direct() {
  local id
  id="$(expand_tilde "$DEFAULT_IDENTITY")"
  SSH_OPTS=(-o StrictHostKeyChecking=accept-new)
  if [[ -f "$id" ]]; then
    SSH_OPTS+=(-i "$id" -o IdentitiesOnly=yes)
  else
    echo "⚠️  Default key not found: $id (using ssh defaults)" >&2
  fi
}

# Fill SSH_OPTS and TARGET for an alias, user@address or bare IP (user root).
opts_for() {
  TARGET="$1"
  valid_host "$1"
  if is_host "$1" || is_host "${1#*@}"; then
    opts_for_alias "$1"
  elif [[ "$1" == *@* ]] || is_ip "$1"; then
    if [[ "$1" != *@* ]]; then TARGET="${DIRECT_USERS%% *}@$1"; fi
    opts_for_direct
  else
    die "No such server: $1"
  fi
}

run_ssh() { ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$@"; }

# Non-interactive ssh: never prompts, never reads our stdin.
batch_ssh() { run_ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$@"; }

# Print the known_hosts name whose key changed (may be the jump server's), if any.
changed_host_key() {
  ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes \
    -o PreferredAuthentications=none ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$1" exit 2>&1 |
    tr -d '\r' | sed -n 's/^.*[Hh]ost key for \(.*\) has changed and you.*$/\1/p' || true
}

OFFER=() # user, address, port of an unsaved server

# After a successful direct login, offer to save the server.
offer_save() {
  local name work id=""
  [[ ${#OFFER[@]} -eq 3 && "$1" -ne 255 && -t 0 && -t 1 ]] || return 0
  if dump_servers | awk -F '\037' -v u="${OFFER[0]}" -v h="${OFFER[1]}" -v p="${OFFER[2]}" \
    '$2==h && $3==u && $4==p {f=1} END {exit !f}'; then return 0; fi
  echo
  while true; do
    read -r -p "💾 Save ${OFFER[0]}@${OFFER[1]} as (Enter = skip): " name || return 0
    [[ -n "$name" ]] || return 0
    if (valid_new_name "$name"); then break; fi
  done
  id="$(expand_tilde "$DEFAULT_IDENTITY")"
  [[ -f "$id" ]] || id=""
  work="$(work_copy)"
  write_block "$name" "${OFFER[1]}" "${OFFER[0]}" "${OFFER[2]}" "$id" "" "" >> "$work"
  commit_config "$work"
  echo "✅ Saved. Next time: $APP $name"
}

# Private key used for a target: its IdentityFile in the config, else the default key.
identity_for() {
  local id
  id="$(block_get "${1#*@}" IdentityFile | tr -d '"')"
  expand_tilde "${id:-$DEFAULT_IDENTITY}"
}

# install_key <target> <public key file> [ssh options...]
# The key goes over stdin; a password prompt reads the terminal directly.
install_key() {
  local target="$1" pub="$2"
  shift 2
  # shellcheck disable=SC2016
  run_ssh "$@" -o PreferredAuthentications=publickey,keyboard-interactive,password "$target" "sh -c '"'
    umask 077
    key=$(cat)
    f=$HOME/.ssh/authorized_keys
    mkdir -p "$HOME/.ssh" && touch "$f" || exit 1
    set -- $key
    if grep -qF -e "$2" "$f"; then exit 0; fi
    if [ -n "$(tail -c 1 "$f")" ]; then echo >> "$f"; fi
    echo "$key" >> "$f" || exit 1
    if command -v restorecon >/dev/null 2>&1; then restorecon -RF "$HOME/.ssh"; fi
    exit 0
  '"'" < "$pub"
}

# Asking for the key on exit. The login is kept open as a shared connection,
# so checking and installing the key does not need the password again.
MUX_DIR="" MUX_OPTS=() KEY_ID="" KEY_PUB=""

mux_close() {
  [[ -n "$MUX_DIR" ]] || return 0
  ssh -o "ControlPath=$MUX_DIR/s" -O exit gsh >/dev/null 2>&1 || true
  rm -rf "$MUX_DIR"
  MUX_DIR="" MUX_OPTS=()
}

# Call before an interactive login; does nothing if this server was settled earlier.
key_offer_prepare() {
  local pub
  MUX_OPTS=() KEY_PUB=""
  [[ $# -eq 1 && -t 0 && -t 1 ]] || return 0
  pub="$(identity_for "$1").pub"
  [[ -f "$pub" ]] || return 0
  # user@host:port plus the key itself, so a new key is offered again
  KEY_ID="$(ssh -G ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$1" 2>/dev/null | awk '
    $1=="user" {u=$2} $1=="hostname" {h=$2} $1=="hostkeyalias" {a=$2} $1=="port" {p=$2}
    END { print u "@" (a=="" || a=="none" ? h : a) ":" p }') $(awk 'NR==1 {print $2}' "$pub")"
  if grep -qxF -e "$KEY_ID" "$KEYS_FILE" 2>/dev/null; then return 0; fi
  KEY_PUB="$pub"
  # /tmp, because socket paths are limited to about 100 characters
  MUX_DIR="$(mktemp -d /tmp/gsh.XXXXXX)"
  trap mux_close EXIT
  MUX_OPTS=(-o ControlMaster=yes -o "ControlPath=$MUX_DIR/s" -o ControlPersist=300)
}

# Call after the login ended normally.
key_offer() {
  local target="$1" ans rc=0 mux
  [[ -n "$KEY_PUB" ]] || return 0
  mux=(-o ControlMaster=no -o "ControlPath=$MUX_DIR/s")
  # shellcheck disable=SC2016
  run_ssh "${mux[@]}" -o BatchMode=yes -o ConnectTimeout=8 "$target" "sh -c '"'
    set -- $(cat)
    grep -qF -e "$2" "$HOME/.ssh/authorized_keys" 2>/dev/null || exit 10
  '"'" < "$KEY_PUB" >/dev/null 2>&1 || rc=$?
  if [[ $rc -eq 0 ]]; then echo "$KEY_ID" >> "$KEYS_FILE"; return 0; fi
  [[ $rc -eq 10 ]] || return 0 # not a normal shell account, or the connection is gone
  echo
  read -r -p "🔑 Your key is not on this server. Install it? (y = yes, n = not now, never): " ans || return 0
  case "$ans" in
    [Yy]|[Yy][Ee][Ss])
      if install_key "$target" "$KEY_PUB" "${mux[@]}"; then
        echo "$KEY_ID" >> "$KEYS_FILE"
        if batch_ssh -o ControlPath=none -i "${KEY_PUB%.pub}" "$target" "exit 0" >/dev/null 2>&1; then
          echo "✅ Key installed. Next login needs no password."
        else
          echo "⚠️  Key copied, but login with it did not work. Check PubkeyAuthentication on the server, or the key's passphrase." >&2
        fi
      else
        echo "❌ Could not install the key." >&2
      fi ;;
    [Nn][Ee][Vv][Ee][Rr]) echo "$KEY_ID" >> "$KEYS_FILE" ;;
  esac
}

login_done() { # <exit code> <target>
  if [[ "$1" -ne 255 ]]; then
    key_offer "$2"
    offer_save "$1"
  fi
  mux_close
}

# ssh_session <target> [ssh args / command...]
ssh_session() {
  local target="$1" rc=0 bad
  key_offer_prepare "$@"
  run_ssh ${MUX_OPTS[@]+"${MUX_OPTS[@]}"} "$@" || rc=$?
  # 255 is ssh's own failure; anything else is the remote command's exit code.
  login_done "$rc" "$target"
  [[ $rc -eq 255 ]] || exit "$rc"

  bad="$(changed_host_key "$target")"
  [[ -n "$bad" ]] || exit 255
  echo >&2
  echo "⚠️  The SSH host key of $bad has changed." >&2
  echo "This is normal after a reinstall or IP reuse. Otherwise it may be an attack." >&2
  [[ -t 0 ]] || { echo "To accept it: ssh-keygen -R '$bad'" >&2; exit 255; }
  confirm_yn "Remove the old key and retry?" || { echo "❌ Aborted, nothing changed."; exit 255; }
  ssh-keygen -R "$bad" >/dev/null 2>&1 || die "Could not remove the old key of $bad"
  # Probably a reinstalled server, so the key has to be checked again.
  if [[ -n "$KEY_ID" && -f "$KEYS_FILE" ]]; then
    grep -vxF -e "$KEY_ID" "$KEYS_FILE" > "$KEYS_FILE.tmp" || true
    mv "$KEYS_FILE.tmp" "$KEYS_FILE"
  fi
  key_offer_prepare "$@"
  rc=0
  run_ssh ${MUX_OPTS[@]+"${MUX_OPTS[@]}"} "$@" || rc=$?
  login_done "$rc" "$target"
  exit "$rc"
}

connect_alias() {
  opts_for_alias "$1"
  ssh_session "$@"
}

# connect_direct [user@]address [-p port] [command...]
connect_direct() {
  local target="$1" user out rc port=22
  shift
  opts_for_direct
  if [[ "${1:-}" == "-p" ]]; then
    valid_port "${2:-}"
    port="$2"
    SSH_OPTS+=(-p "$port")
    shift 2
  fi
  if [[ "$target" == *@* ]]; then
    if [[ $# -eq 0 ]]; then OFFER=("${target%@*}" "${target##*@}" "$port"); fi
    ssh_session "$target" "$@"
  fi

  for user in $DIRECT_USERS; do
    echo "🔑 Trying $user@$target ..." >&2
    rc=0
    if [[ $# -eq 0 ]]; then OFFER=("$user" "$target" "$port"); fi
    out="$(batch_ssh "$user@$target" "exit 0" 2>&1)" || rc=$?
    # Cloud images accept root's key only to print "log in as ubuntu" and exit non-zero.
    if [[ $rc -eq 0 ]]; then ssh_session "$user@$target" "$@"; fi
    if [[ $rc -eq 255 && "$out" != *"Permission denied"* && "$out" != *"Too many authentication failures"* ]]; then
      # Unreachable or changed host key: another user will not help.
      ssh_session "$user@$target" "$@"
    fi
  done
  user="${DIRECT_USERS%% *}"
  if [[ $# -eq 0 ]]; then OFFER=("$user" "$target" "$port"); fi
  echo "No user accepted the key. Trying $user with a password." >&2
  ssh_session "$user@$target" "$@"
}

cmd_connect() {
  local target="$1"
  case "$target" in -*) die "Unknown option: $target" ;; esac
  if ! is_host "$target"; then
    if is_ip "$target"; then connect_direct "$@"; fi
    if [[ "$target" == *@* ]] && ! is_host "${target#*@}"; then connect_direct "$@"; fi
  fi
  connect_alias "$@"
}

cmd_pick() {
  local all shown q n choice
  all="$(list_hosts)"
  if [[ -z "$all" || ! -t 0 || ! -t 1 ]]; then usage; return 0; fi
  if has_cmd fzf; then
    choice="$(fzf --height=40% --reverse --prompt="ssh> " <<<"$all")" || return 0
    connect_alias "$choice"
  fi
  shown="$all"
  while true; do
    awk '{printf "%3d) %s\n", NR, $0}' <<<"$shown"
    read -r -p "Number, or text to search (Enter = all, q = quit): " q || return 0
    [[ "$q" != "q" ]] || return 0
    if is_host "$q"; then connect_alias "$q"; fi
    if [[ "$q" =~ ^[0-9]+$ ]]; then
      choice="$(awk -v n="$q" 'NR==n+0' <<<"$shown")"
      if [[ -n "$choice" ]]; then connect_alias "$choice"; fi
    fi
    shown="$(grep -iF -e "$q" <<<"$all" || true)"
    if [[ -z "$shown" ]]; then echo "No match for '$q'."; shown="$all"; continue; fi
    n="$(grep -c '' <<<"$shown")"
    if [[ "$n" -eq 1 ]]; then connect_alias "$shown"; fi
  done
}

# ---------- commands ----------

cmd_init() {
  DEFAULT_IDENTITY="$(expand_tilde "$(prompt "Default identity path" "$DEFAULT_IDENTITY")")"
  SETUP_SSH_URL="$(prompt "Setup script URL" "$SETUP_SSH_URL")"
  TG_BOT_TOKEN="$(prompt_secret "Telegram bot token (optional)" "$TG_BOT_TOKEN")"
  TG_CHAT_ID="$(prompt "Telegram chat_id (optional)" "$TG_CHAT_ID")"
  BACKUP_ZIP_PASS="$(prompt_secret "Backup password (optional)" "$BACKUP_ZIP_PASS")"
  RESOLVE_HOST_BEFORE_CONNECT="$(prompt "Resolve hostname before connect? (1/0)" "$RESOLVE_HOST_BEFORE_CONNECT")"
  RESOLVE_PREFER="$(prompt "Resolve prefer (ipv4/ipv6/any)" "$RESOLVE_PREFER")"
  save_gsh_env
  echo "✅ Saved: $GSH_ENV_FILE"
}

valid_new_name() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "Invalid name: '$1' (use letters, digits, . _ -)"
  case " $COMMANDS " in *" $1 "*) die "'$1' is a gsh command. Pick another name." ;; esac
  if is_host "$1"; then die "'$1' already exists. Use: $APP update $1"; fi
}

# write_block <name> <host> <user> <port> <identity> <jump> <tags>   (last three may be empty)
write_block() {
  printf '\nHost %s\n  HostName %s\n' "$1" "$2"
  if [[ -n "$3" ]]; then echo "  User $3"; fi
  echo "  Port $4"
  if [[ -n "$5" ]]; then echo "  IdentityFile $(quote_path "$5")"; fi
  if [[ -n "$6" ]]; then echo "  ProxyJump $6"; fi
  if [[ -n "$7" ]]; then echo "  #gsh-tags: $(clean_tags "$7")"; fi
  cat <<EOF
  PreferredAuthentications publickey,password
  ServerAliveInterval 30
  ServerAliveCountMax 3
  StrictHostKeyChecking accept-new
EOF
}

cmd_add() {
  local name="${1:-}" host port user identity jump tags work
  [[ -n "$name" ]] || name="$(prompt "Alias name")"
  valid_new_name "$name"

  host="$(prompt "IP / Host")"; valid_host "$host"
  port="$(prompt "Port" "22")"; valid_port "$port"
  user="$(prompt "User" "root")"; valid_user "$user"
  identity="$(expand_tilde "$(prompt "Identity file" "$DEFAULT_IDENTITY")")"
  jump="$(prompt "Jump server (alias or user@host, optional)")"
  tags="$(prompt "Tags (space separated, optional)")"
  if [[ -n "$jump" ]]; then valid_host "$jump"; fi

  if [[ ! -f "${identity}.pub" ]]; then
    die "Public key missing → ${identity}.pub
Generate: ssh-keygen -t ed25519 -f \"$identity\""
  fi

  work="$(work_copy)"
  write_block "$name" "$host" "$user" "$port" "$identity" "$jump" "$tags" >> "$work"
  commit_config "$work"
  echo "✅ Added $name"
  echo
  echo "Install your key (asks for the password once): $APP key $name"
  echo "Or run on the server as root:"
  echo "curl -fsSL $SETUP_SSH_URL | bash -s -- '$(cat "${identity}.pub")'"
  echo
}

clean_tags() { tr ',@' '  ' <<<"$1" | awk '{$1=$1; print}'; }

cmd_update() {
  local name="${1:-}" work host port user identity jump tags v
  [[ -n "$name" ]] || name="$(prompt "Host name to update")"
  require_block "$name"
  host="$(block_get "$name" HostName)"
  port="$(block_get "$name" Port)"
  user="$(block_get "$name" User)"
  identity="$(block_get "$name" IdentityFile)"
  jump="$(block_get "$name" ProxyJump)"
  tags="$(block_get "$name" "#gsh-tags:")"

  echo "Enter keeps the current value."
  work="$(work_copy)"
  # shellcheck disable=SC2064
  trap "rm -f '$work'" EXIT
  v="$(prompt "IP / Host" "$host")"
  if [[ "$v" != "$host" ]]; then valid_host "$v"; block_edit set "$work" "$name" HostName "$v"; fi
  v="$(prompt "Port" "$port")"
  if [[ "$v" != "$port" ]]; then valid_port "$v"; block_edit set "$work" "$name" Port "$v"; fi
  v="$(prompt "User" "$user")"
  if [[ "$v" != "$user" ]]; then valid_user "$v"; block_edit set "$work" "$name" User "$v"; fi
  v="$(prompt "Identity file" "$identity")"
  if [[ "$v" != "$identity" ]]; then
    block_edit set "$work" "$name" IdentityFile "$(quote_path "$(expand_tilde "$v")")"
  fi
  v="$(prompt "Jump server ('none' to remove)" "$jump")"
  if [[ "$v" != "$jump" ]]; then
    valid_host "$v"
    if [[ "$v" == none ]]; then v=""; fi
    block_edit set "$work" "$name" ProxyJump "$v"
  fi
  v="$(prompt "Tags ('none' to remove)" "$tags")"
  if [[ "$v" != "$tags" ]]; then
    if [[ "$v" == none ]]; then v=""; fi
    block_edit set "$work" "$name" "#gsh-tags:" "$(clean_tags "$v")"
  fi
  commit_config "$work"
  echo "✅ Updated $name"
}

cmd_rm() {
  local name="${1:-}" work
  [[ -n "$name" ]] || die "Usage: $APP rm <name>"
  require_block "$name"
  work="$(work_copy)"
  block_edit rm "$work" "$name"
  commit_config "$work"
  echo "✅ Removed $name (revert with: $APP undo)"
}

cmd_undo() {
  local files last tmp
  files=("$UNDO_DIR"/config.*)
  [[ -e "${files[0]}" ]] || die "Nothing to undo."
  last="${files[${#files[@]}-1]}"
  tmp="$(mktemp "$SSH_DIR/.gsh-tmp.XXXXXX")"
  cat "$last" > "$tmp"
  replace_config "$tmp"
  rm -f "$last"
  echo "✅ Reverted the last change to ~/.ssh/config"
}

# gsh ls [-q] [@tag|name]
cmd_ls() {
  local quiet=0 names
  if [[ "${1:-}" == "-q" ]]; then quiet=1; shift; fi
  if [[ -n "${1:-}" ]]; then names="$(select_hosts "$1")"; else names="$(list_hosts)"; fi
  if [[ -z "$names" ]]; then echo "No servers yet. Add one: $APP add <name>" >&2; return 0; fi
  if [[ $quiet -eq 1 ]]; then echo "$names"; return 0; fi

  NAMES="$names" awk '
    function val(  v) { v=$0; sub(/^[ \t]*[^ \t=]+[ \t=]+/, "", v); gsub(/"/, "", v); return v }
    function put(col, v,  j) { for (j=1; j<=n; j++) if (!((cur[j], col) in d)) d[cur[j], col]=v }
    function row(r,  c, line) {
      for (c=1; c<=7; c++) line = line sprintf("%-" (w[c]+2) "s", cell[r, c])
      sub(/ +$/, "", line); print line
    }
    { split($1, kv, "="); kw=tolower(kv[1]) }
    kw=="match" { n=0; next }
    kw=="host" { n=0; for (i=2; i<=NF; i++) if ($i !~ /[*?!\[]/) cur[++n]=$i; next }
    kw=="hostname" { put(2, val()) }
    kw=="user" { put(3, val()) }
    kw=="port" { put(4, val()) }
    kw=="proxyjump" { put(5, val()) }
    kw=="identityfile" { v=val(); sub(/.*\//, "", v); put(6, v) }
    kw=="#gsh-tags:" { v=val(); gsub(/[ \t]+/, ",", v); put(7, v) }
    END {
      split("NAME HOST USER PORT JUMP KEY TAGS", head, " ")
      total=split(ENVIRON["NAMES"], name, "\n")
      for (r=0; r<=total; r++) for (c=1; c<=7; c++) {
        if (r==0) v=head[c]
        else if (c==1) v=name[r]
        else if ((name[r], c) in d) v=d[name[r], c]
        else v = (c==4 ? "22" : "-")
        cell[r, c]=v
        if (length(v)>w[c]) w[c]=length(v)
      }
      for (r=0; r<=total; r++) row(r)
      printf "\n%d server(s)\n", total
    }
  ' "$SSH_CONFIG"
}

# One line per editable server: name, host, user, port, jump, tags (separated by \037)
dump_servers() {
  awk '
    function val(  v) { v=$0; sub(/^[ \t]*[^ \t=]+[ \t=]+/, "", v); sub(/[ \t\r]+$/, "", v); return v }
    function flush() { if (name!="") printf "%s\037%s\037%s\037%s\037%s\037%s\n", name, h, u, (p=="" ? 22 : p), j, t; name="" }
    { split($1, kv, "="); kw=tolower(kv[1]) }
    kw=="host" || kw=="match" {
      flush(); h=u=p=j=t=""
      if (kw=="host" && NF==2 && $2 !~ /[*?!\[]/) name=$2
      next
    }
    kw=="hostname" && h=="" { h=val() }
    kw=="user" && u=="" { u=val() }
    kw=="port" && p=="" { p=val() }
    kw=="proxyjump" && j=="" { j=val() }
    kw=="#gsh-tags:" && t=="" { t=val() }
    END { flush() }
  ' "$SSH_CONFIG"
}

# Sort neighbouring named hosts. "Host *" and "Match" blocks stay put,
# because ssh uses the first match and moving them would change settings.
cmd_sort() {
  local work
  work="$(mktemp "$SSH_DIR/.gsh-tmp.XXXXXX")"
  LC_ALL=C awk '
    function flush() {
      sub(/^\001+/, "", block); sub(/\001*$/, "\001\001", block) # one blank line between blocks
      if (block!="\001\001") printf "%d\t%s\t%s\n", group, key, block
      block=""
    }
    BEGIN { group=0; key="" }
    { kw=tolower($1) }
    kw=="host" || kw=="match" {
      if (!seen) { block=block pending; pending="" }
      seen=1
      flush()
      fixed = (kw=="match" || $0 ~ /[*?!\[]/)
      if (fixed || wasfixed || !group) group++
      wasfixed=fixed; key=$2
      block=pending $0 "\001"; pending=""
      next
    }
    /^[ \t]*$/ || /^#/ { pending=pending $0 "\001"; next }
    { block=block pending $0 "\001"; pending="" }
    END { block=block pending; flush() }
  ' "$SSH_CONFIG" | LC_ALL=C sort -s -t "$(printf '\t')" -k1,1n -k2,2f | cut -f3- |
    awk '{ gsub(/\001/, "\n"); printf "%s", $0 }' | cat -s > "$work"
  commit_config "$work"
  echo "✅ Sorted ~/.ssh/config (revert with: $APP undo)"
}

# fan_out <function> <hosts> [args...]: call it for 8 hosts at a time, print output in order.
# Small batches, because sshd on a shared jump server drops connections above ~10 at once.
# Names of failed hosts end up in FAILED.
FAILED=""
fan_out() {
  local fn="$1" hosts="$2" h dir i=0
  shift 2
  dir="$(mktemp -d)"
  while IFS= read -r h; do
    i=$((i + 1))
    { "$fn" "$h" "$@" || echo " $h" > "$dir/fail.$i"; } > "$dir/out.$i" 2>&1 &
    if (( i % 8 == 0 )); then wait; fan_out_print "$dir" "$((i - 7))" "$i"; fi
  done <<<"$hosts"
  wait
  fan_out_print "$dir" "$((i - i % 8 + 1))" "$i"
  rm -rf "$dir"
}
fan_out_print() {
  local n
  for (( n = $2; n <= $3; n++ )); do
    cat "$1/out.$n"
    if [[ -e "$1/fail.$n" ]]; then FAILED="$FAILED$(cat "$1/fail.$n")"; fi
  done
}

run_one() {
  local h="$1" rc=0
  shift
  echo "── $h"
  opts_for_alias "$h"
  batch_ssh "$h" "$@" || rc=$?
  if [[ $rc -ne 0 ]]; then echo "❌ $h: exit code $rc" >&2; fi
  return "$rc"
}

# gsh run [-p] <@tag|@all|name> <command...>
cmd_run() {
  local hosts h parallel=0
  if [[ "${1:-}" == "-p" ]]; then parallel=1; shift; fi
  [[ $# -ge 2 ]] || die "Usage: $APP run [-p] <@tag|@all|name> <command>"
  hosts="$(select_hosts "$1")"
  shift
  if [[ $parallel -eq 1 ]]; then
    fan_out run_one "$hosts" "$@"
  else
    while IFS= read -r h; do
      run_one "$h" "$@" || FAILED="$FAILED $h"
    done <<<"$hosts"
  fi
  [[ -z "$FAILED" ]] || die "Failed on:$FAILED"
}

check_one() {
  local out rc=0
  opts_for_alias "$1"
  out="$(batch_ssh "$1" "exit 0" 2>&1)" || rc=$?
  if [[ $rc -ne 255 ]]; then
    echo "✅ $1"
  elif [[ "$out" == *"Permission denied"* ]]; then
    echo "🔑 $1  reachable, but the key was not accepted (fix: $APP key $1)"
  else
    echo "❌ $1  $(tr -d '\r' <<<"$out" | awk 'NF {l=$0} END {print l}')"
    return 1
  fi
}

cmd_check() {
  local hosts
  hosts="$(select_hosts "${1:-@all}")"
  fan_out check_one "$hosts"
  [[ -z "$FAILED" ]]
}

# ---------- saved commands ----------

saved_get() { NAME="$1" awk -F '\t' '$1==ENVIRON["NAME"] {print $2 "\t" $3}' "$SAVED_FILE" 2>/dev/null || true; }

# Rewrite the file without <name>, adding the optional new line.
saved_put() {
  local tmp
  tmp="$(mktemp "$SSH_DIR/.gsh-tmp.XXXXXX")"
  if [[ -f "$SAVED_FILE" ]]; then NAME="$1" awk -F '\t' '$1!=ENVIRON["NAME"]' "$SAVED_FILE" > "$tmp"; fi
  if [[ -n "${2:-}" ]]; then printf '%s\n' "$2" >> "$tmp"; fi
  mv "$tmp" "$SAVED_FILE"
}

cmd_save() {
  local name="${1:-}" target="${2:-}" command
  [[ $# -ge 3 ]] || die "Usage: $APP save <name> <server|@tag> <command>"
  shift 2
  command="$*"
  [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "Invalid name: '$name' (use letters, digits, . _ -)"
  [[ "$command" != *$'\n'* && "$command" != *$'\t'* ]] || die "The command must be one line without tabs."
  select_hosts "$target" >/dev/null
  if [[ -n "$(saved_get "$name")" ]]; then
    confirm_yn "'$name' is already saved. Replace it?" || die "Not changed."
  fi
  saved_put "$name" "$name"$'\t'"$target"$'\t'"$command"
  echo "✅ Saved. Run it with: $APP do $name"
}

# gsh do [name] [extra args...]
cmd_do() {
  local line target command arg
  if [[ $# -eq 0 ]]; then
    [[ -s "$SAVED_FILE" ]] || die "No saved commands. Add one: $APP save <name> <server|@tag> <command>"
    awk -F '\t' '{printf "%s  (%s)\n    %s\n", $1, $2, $3}' "$SAVED_FILE"
    return 0
  fi
  line="$(saved_get "$1")"
  [[ -n "$line" ]] || die "No saved command: $1   (list: $APP do)"
  shift
  target="${line%%$'\t'*}"
  command="${line#*$'\t'}"
  for arg in "$@"; do command="$command $(printf '%q' "$arg")"; done
  select_hosts "$target" >/dev/null
  if [[ "$target" == @* ]]; then cmd_run "$target" "$command"; return; fi
  # With a terminal, prompts work and Ctrl-C also stops the remote command.
  if [[ -t 0 && -t 1 ]]; then connect_alias "$target" -t "$command"; fi
  connect_alias "$target" "$command"
}

cmd_forget() {
  [[ -n "${1:-}" ]] || die "Usage: $APP forget <name>"
  [[ -n "$(saved_get "$1")" ]] || die "No saved command: $1"
  saved_put "$1"
  echo "✅ Forgot $1"
}

# ---------- key, tunnel, pull ----------

# Print the default public key, and nothing else, so it can be piped.
cmd_pub() {
  local id
  id="$(expand_tilde "$DEFAULT_IDENTITY")"
  [[ -f "$id.pub" ]] || die "Public key missing → $id.pub
Generate: ssh-keygen -t ed25519 -f \"$id\""
  cat "$id.pub"
}

# gsh key <name|user@address> [-p port]
cmd_key() {
  local id TARGET
  [[ -n "${1:-}" ]] || die "Usage: $APP key <name|user@address> [-p port]"
  id="$(identity_for "$1")"
  [[ -f "$id.pub" ]] || die "Public key missing → $id.pub
Generate: ssh-keygen -t ed25519 -f \"$id\""
  opts_for "$1"
  if [[ "${2:-}" == "-p" ]]; then valid_port "${3:-}"; SSH_OPTS+=(-p "$3"); fi

  install_key "$TARGET" "$id.pub" || die "Could not install the key on $TARGET"

  if batch_ssh -i "$id" "$TARGET" "exit 0" >/dev/null 2>&1; then
    echo "✅ Key installed, login without a password works: $TARGET"
  else
    die "The key was copied, but the server does not accept it. Check PubkeyAuthentication in its sshd_config."
  fi
}

# gsh tunnel <name|user@address> <[host:]port> [local port]
cmd_tunnel() {
  local TARGET dest="${2:-}" port lport
  [[ $# -ge 2 ]] || die "Usage: $APP tunnel <server> <[host:]port> [local port]"
  port="${dest##*:}"
  if [[ "$dest" == *:* ]]; then dest="${dest%:*}"; else dest="localhost"; fi
  lport="${3:-$port}"
  valid_host "$dest"; valid_port "$port"; valid_port "$lport"
  opts_for "$1"
  echo "🔌 127.0.0.1:$lport → $dest:$port on $1   (Ctrl-C to close)"
  ssh_session "$TARGET" -N -o ExitOnForwardFailure=yes -L "127.0.0.1:$lport:$dest:$port"
}

# gsh pull <server>: copy the server list from another machine's ~/.ssh/config.
# Only host, user, port, jump and tags are taken: options such as ProxyCommand
# would let that machine run commands here. Private keys are never copied.
cmd_pull() {
  local src="${1:-}" TARGET tmp work id jump="" plan="" new=0 changed=0 same=0 took=0
  local S=$'\037' name host user port rjump tags l lhost luser lport ljump ltags
  [[ -n "$src" ]] || die "Usage: $APP pull <server>"
  opts_for "$src"
  tmp="$(mktemp)"
  work="$(work_copy)"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp' '$work'" EXIT
  run_ssh -n "$TARGET" 'cat ~/.ssh/config' > "$tmp" || die "Could not read ~/.ssh/config on $src"

  while IFS="$S" read -r name host user port rjump tags; do
    [[ "$name" != "$src" ]] || continue
    if ! [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ && "$host" =~ ^[A-Za-z0-9_:][A-Za-z0-9._:-]*$ &&
      "$user" =~ ^([A-Za-z0-9_][A-Za-z0-9._-]*)?$ && "$port" =~ ^[0-9]{1,5}$ &&
      "$rjump" =~ ^([A-Za-z0-9_][A-Za-z0-9._:@,-]*)?$ && "$tags" != *[[:cntrl:]]* ]]; then
      echo "⚠️  Skipped $(printf '%q' "$name"): unusual or missing values" >&2
      continue
    fi
    l="$(dump_servers | NAME="$name" awk -F '\037' '$1==ENVIRON["NAME"] {print; exit}')"
    if [[ -z "$l" ]]; then
      if is_host "$name"; then same=$((same + 1)); continue; fi # shares a Host line here
      case " $COMMANDS " in *" $name "*) echo "⚠️  '$name' is also a gsh command. Connect with: $APP -- $name" >&2 ;; esac
      new=$((new + 1))
      echo "  + $name  ${user:+$user@}$host:$port"
      plan="${plan}new$S$name$S$host$S$user$S$port$S$rjump$S$tags"$'\n'
      continue
    fi
    IFS="$S" read -r _ lhost luser lport ljump ltags <<<"$l"
    # A value missing over there is not a reason to drop ours.
    user="${user:-$luser}"; rjump="${rjump:-$ljump}"; tags="${tags:-$ltags}"
    if [[ "$host$S$user$S$port$S$rjump$S$tags" == "$lhost$S$luser$S$lport$S$ljump$S$ltags" ]]; then
      same=$((same + 1)); continue
    fi
    changed=$((changed + 1))
    echo "  ~ $name"
    echo "      here:  $luser@$lhost:$lport${ljump:+  jump=$ljump}${ltags:+  tags=$ltags}"
    echo "      $src:  $user@$host:$port${rjump:+  jump=$rjump}${tags:+  tags=$tags}"
    plan="${plan}set$S$name$S$host$S$user$S$port$S$rjump$S$tags"$'\n'
  done < <(SSH_CONFIG="$tmp"; dump_servers)

  echo "$new new, $changed different, $same the same"
  [[ -n "$plan" ]] || { echo "✅ Nothing to do."; return 0; }
  if [[ $new -gt 0 ]]; then
    if confirm_yn "Add the $new new server(s)?"; then
      if confirm_yn "Connect to them through $src (needed if their firewall only allows it)?"; then jump="$src"; fi
    else
      new=0
    fi
  fi
  id="$(expand_tilde "$DEFAULT_IDENTITY")"
  [[ -f "$id" ]] || id=""
  local action
  while IFS="$S" read -r -u 3 action name host user port rjump tags; do
    if [[ "$action" == new ]]; then
      [[ $new -gt 0 ]] || continue
      write_block "$name" "$host" "$user" "$port" "$id" "${rjump:-$jump}" "$tags" >> "$work"
    elif [[ "$action" == set ]]; then
      confirm_yn "Use the version from $src for '$name'?" || continue
      block_edit set "$work" "$name" "#gsh-tags:" "$tags"
      block_edit set "$work" "$name" ProxyJump "$rjump"
      block_edit set "$work" "$name" Port "$port"
      block_edit set "$work" "$name" User "$user"
      block_edit set "$work" "$name" HostName "$host"
    else
      continue
    fi
    took=$((took + 1))
  done 3<<<"$plan"
  commit_config "$work"
  echo "✅ $took server(s) changed"
  if [[ $took -gt 0 ]]; then echo "Revert with: $APP undo"; fi
}

# gsh cp <scp args...>
cmd_cp() {
  local arg remote="" count=0
  [[ $# -ge 2 ]] || die "Usage: $APP cp [-r] <file> <name>:<path>   (or the reverse)"
  for arg in "$@"; do
    case "$arg" in
      -*|/*|./*|../*) ;;
      *:*) remote="${arg%%:*}"; count=$((count + 1)) ;;
    esac
  done
  [[ $count -gt 0 ]] || die "No server given. Write it as <name>:<path>"
  SSH_OPTS=()
  # Options apply to every host in one scp call, so only add them when there is just one.
  if [[ $count -eq 1 ]]; then
    if is_host "$remote" || is_host "${remote#*@}"; then
      opts_for_alias "$remote"
    elif [[ "$remote" == *@* ]] || is_ip "$remote"; then
      opts_for_direct
    fi
  fi
  exec scp ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$@"
}

# ---------- backup ----------
# Archive: tar.gz of .ssh and bin, encrypted with AES-256. Decrypt by hand with:
#   openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 600000 -in FILE | tar xz

crypt() { GSH_PASS="$1" openssl enc "${@:2}" -aes-256-cbc -md sha256 -pbkdf2 -iter 600000 -pass env:GSH_PASS; }

tg_send_file() {
  local file="$1" caption="$2"
  if [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]]; then
    echo "ℹ️  Telegram not configured (set it via: $APP init)"
    return 2
  fi
  has_cmd curl || { echo "❌ curl not found. Can't send to Telegram." >&2; return 2; }
  # The URL holds the token, so pass it on stdin to keep it out of `ps`.
  printf 'url = "https://api.telegram.org/bot%s/sendDocument"\n' "$TG_BOT_TOKEN" |
    curl -fsS -K - --form-string "chat_id=$TG_CHAT_ID" --form-string "caption=$caption" \
      -F "document=@$file" >/dev/null
}

cmd_backup() {
  local pass="$BACKUP_ZIP_PASS" ts file
  has_cmd openssl || die "openssl is required for backups."
  [[ -n "$pass" ]] || pass="$(prompt_secret "Backup password (required)")"
  [[ -n "$pass" ]] || die "Password required."

  ts="$(date +%Y%m%d-%H%M%S)"
  file="$HOME/gsh-backup-$ts.tar.gz.enc"
  # Sockets (ssh ControlMaster) cannot be archived.
  if ! (umask 077; cd "$HOME" && find -H .ssh bin ! -type d ! -type s -print0 |
    tar --null -czf - -T - | crypt "$pass" -salt > "$file"); then
    rm -f "$file"
    die "Backup failed."
  fi
  echo "✅ Backup created: $file"

  if tg_send_file "$file" "GSH backup $ts"; then
    rm -f "$file"
    echo "✅ Sent to Telegram, local copy deleted"
  else
    echo "ℹ️  Not sent to Telegram, kept the local copy"
  fi
}

# extract_backup <file> <dir> <password>
extract_backup() {
  local p
  case "$1" in
    *.zip) # made by gsh 1.x, which could also store the password mangled
      has_cmd unzip || die "unzip is required for old .zip backups."
      for p in "$3" "\$'\\n$3'" $'\n'"$3"; do
        if unzip -q -o -P "$p" "$1" -d "$2" 2>/dev/null; then return 0; fi
      done
      return 1 ;;
    *) crypt "$3" -d -in "$1" 2>/dev/null | tar -xzf - -C "$2" 2>/dev/null ;;
  esac
}

cmd_restore() {
  local file="${1:-}" pass="$BACKUP_ZIP_PASS" ts tmp root d
  [[ -n "$file" ]] || die "Usage: $APP restore <backup file>"
  [[ -f "$file" ]] || die "File not found: $file"
  umask 077
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT

  if [[ -z "$pass" ]] || ! extract_backup "$file" "$tmp" "$pass"; then
    if [[ -n "$pass" ]]; then echo "The saved password did not work." >&2; fi
    pass="$(prompt_secret "Backup password")"
    [[ -n "$pass" ]] || die "Password required."
    extract_backup "$file" "$tmp" "$pass" || die "Wrong password or damaged file. Nothing was changed."
  fi

  root="$tmp"
  if [[ -d "$tmp/home" ]]; then root="$tmp/home"; fi
  [[ -d "$root/.ssh" ]] || die "This is not a gsh backup. Nothing was changed."

  ts="$(date +%Y%m%d-%H%M%S)"
  for d in .ssh bin; do
    [[ -d "$root/$d" ]] || continue
    if [[ -e "$HOME/$d" ]]; then
      mv "$HOME/$d" "$HOME/$d.bak.$ts"
      echo "✅ Moved current ~/$d → ~/$d.bak.$ts"
    fi
    mkdir -p "$HOME/$d"
    cp -a "$root/$d/." "$HOME/$d/"
  done
  chmod 700 "$HOME/.ssh"
  echo "✅ Restore complete."
}

# ---------- misc ----------

cmd_self_update() {
  local self="${BASH_SOURCE[0]}" dir tmp new
  if [[ -L "$self" ]]; then die "$self is a symlink. Update the file it points to."; fi
  dir="$(cd "$(dirname "$self")" && pwd)"
  self="$dir/$(basename "$self")"
  [[ ! -e "$dir/.git" ]] || die "Running from a git checkout. Use git pull."
  [[ -w "$dir" ]] || die "No write access to $dir. Try: sudo $APP self-update"
  tmp="$(mktemp "$dir/.gsh-update.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" EXIT
  if has_cmd curl; then curl -fsSL "$GSH_URL" > "$tmp" || die "Download failed."
  elif has_cmd wget; then wget -qO- "$GSH_URL" > "$tmp" || die "Download failed."
  else die "curl or wget required."; fi
  # The last line proves the download is complete.
  if [[ "$(tail -n 1 "$tmp")" != 'main "$@"' ]] || ! bash -n "$tmp"; then
    die "The downloaded file is damaged. Nothing was changed."
  fi
  if cmp -s "$tmp" "$self"; then echo "✅ Already up to date ($VERSION)"; return 0; fi
  new="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$tmp")"
  chmod 755 "$tmp"
  mv "$tmp" "$self"
  echo "✅ Updated: $VERSION → ${new:-unknown}"
}

cmd_completion() {
  case "${1:-}" in
    bash) cat <<'EOF'
_gsh() {
  local cur="${COMP_LINE:0:COMP_POINT}" words
  cur="${cur##* }"
  if [[ $COMP_CWORD -eq 1 ]]; then words="$(gsh __complete all)"
  elif [[ "${COMP_WORDS[1]}" == do || "${COMP_WORDS[1]}" == forget ]]; then words="$(gsh __complete saved)"
  else words="$(gsh __complete hosts)"; fi
  COMPREPLY=($(compgen -W "$words" -- "$cur"))
  # bash splits words at "@", so it must not be repeated in the reply
  if [[ "$cur" == @* && "$COMP_WORDBREAKS" == *@* ]]; then COMPREPLY=("${COMPREPLY[@]#@}"); fi
}
complete -o default -F _gsh gsh
EOF
      ;;
    zsh) cat <<'EOF'
_gsh() {
  local -a words_
  if (( CURRENT == 2 )); then
    words_=(${(f)"$(gsh __complete all)"})
  elif [[ $words[2] == (do|forget) ]]; then
    words_=(${(f)"$(gsh __complete saved)"})
  else
    words_=(${(f)"$(gsh __complete hosts)"})
    _files
  fi
  compadd -a words_
}
(( $+functions[compdef] )) || { autoload -Uz compinit && compinit; }
compdef _gsh gsh
EOF
      ;;
    *) die "Usage: $APP completion <bash|zsh>" ;;
  esac
}

cmd_complete_words() {
  if [[ "${1:-}" == saved ]]; then cut -f1 "$SAVED_FILE" 2>/dev/null || true; return 0; fi
  if [[ "${1:-}" == all ]]; then tr ' ' '\n' <<<"$COMMANDS"; fi
  list_hosts
  echo "@all"
  list_tags
}

usage() {
  cat <<EOF
GlyNet Shell (gsh) $VERSION

Connect:
  gsh                          Pick a server from a list
  gsh <name> [command]         Connect, or run one command
  gsh user@address [-p port]   Connect with the default key, no setup needed
  gsh <ip> [-p port]           Same, trying users: $DIRECT_USERS
  gsh -- <name>                Connect to a server named like a gsh command

Servers:
  gsh add|update|rm <name>
  gsh ls [-q] [@tag]           List details (-q: names only)
  gsh pub                      Print the default public key
  gsh key <name>               Install your public key (asks for the password once)
  gsh pull <server>            Copy the server list from another machine
  gsh sort
  gsh undo                     Revert the last config change

Many servers:
  gsh run [-p] <@tag|@all|name> <command>   (-p: in parallel)
  gsh check [@tag|name]        Test which servers are reachable
  gsh cp [-r] <file> <name>:<path>
  gsh tunnel <name> <[host:]port> [local port]

Saved commands:
  gsh save <name> <server|@tag> <command>
  gsh do [name] [extra args]   Run it (no name: list all)
  gsh forget <name>

Backup:
  gsh backup
  gsh restore <file>

Other:
  gsh init                     Settings (~/.ssh/.gsh.env)
  gsh completion <bash|zsh>
  gsh self-update
  gsh version
EOF
}

main() {
  local cmd="${1:-}"
  if [[ $# -gt 0 ]]; then shift; fi
  case "$cmd" in
    "") cmd_pick ;;
    add) cmd_add "$@" ;;
    update) cmd_update "$@" ;;
    rm) cmd_rm "$@" ;;
    ls) cmd_ls "$@" ;;
    sort) cmd_sort ;;
    undo) cmd_undo ;;
    init) cmd_init ;;
    run) cmd_run "$@" ;;
    check) cmd_check "$@" ;;
    cp) cmd_cp "$@" ;;
    pub) cmd_pub ;;
    key) cmd_key "$@" ;;
    pull) cmd_pull "$@" ;;
    tunnel) cmd_tunnel "$@" ;;
    save) cmd_save "$@" ;;
    do) cmd_do "$@" ;;
    forget) cmd_forget "$@" ;;
    backup) cmd_backup ;;
    restore) cmd_restore "$@" ;;
    completion) cmd_completion "$@" ;;
    self-update) cmd_self_update ;;
    version|--version) echo "$APP $VERSION" ;;
    __complete) cmd_complete_words "$@" ;;
    help|-h|--help) usage ;;
    --) [[ $# -gt 0 ]] || die "Usage: $APP -- <name>"; connect_alias "$@" ;;
    *) cmd_connect "$cmd" "$@" ;;
  esac
}

main "$@"
