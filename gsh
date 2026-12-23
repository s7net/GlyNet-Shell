#!/usr/bin/env bash
# Must keep working on macOS's bash 3.2 and on mawk (no ${x,,}, no [[:space:]] in awk).
set -euo pipefail

APP="gsh"
VERSION="2.0.0"

SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"
GSH_ENV_FILE="$SSH_DIR/.gsh.env"
UNDO_DIR="$SSH_DIR/.gsh-undo"
UNDO_KEEP=20
BIN_DIR="$HOME/bin"
GSH_URL="${GSH_URL:-https://raw.githubusercontent.com/s7net/GlyNet-Shell/refs/heads/main/gsh}"

COMMANDS="add update rm ls sort undo init run check cp backup restore completion self-update version help"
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

run_ssh() { ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$@"; }

# Non-interactive ssh: never prompts, never reads our stdin.
batch_ssh() { run_ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$@"; }

# Print the known_hosts name whose key changed (may be the jump server's), if any.
changed_host_key() {
  ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes \
    -o PreferredAuthentications=none ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$1" exit 2>&1 |
    tr -d '\r' | sed -n 's/^.*[Hh]ost key for \(.*\) has changed and you.*$/\1/p' || true
}

# ssh_session <target> [ssh args / command...]
ssh_session() {
  local target="$1" rc=0 bad
  run_ssh "$@" || rc=$?
  # 255 is ssh's own failure; anything else is the remote command's exit code.
  [[ $rc -eq 255 ]] || exit "$rc"

  bad="$(changed_host_key "$target")"
  [[ -n "$bad" ]] || exit 255
  echo >&2
  echo "⚠️  The SSH host key of $bad has changed." >&2
  echo "This is normal after a reinstall or IP reuse. Otherwise it may be an attack." >&2
  [[ -t 0 ]] || { echo "To accept it: ssh-keygen -R '$bad'" >&2; exit 255; }
  confirm_yn "Remove the old key and retry?" || { echo "❌ Aborted, nothing changed."; exit 255; }
  ssh-keygen -R "$bad" >/dev/null 2>&1 || die "Could not remove the old key of $bad"
  rc=0
  run_ssh "$@" || rc=$?
  exit "$rc"
}

connect_alias() {
  opts_for_alias "$1"
  ssh_session "$@"
}

# connect_direct [user@]address [-p port] [command...]
connect_direct() {
  local target="$1" user out rc
  shift
  opts_for_direct
  if [[ "${1:-}" == "-p" ]]; then
    valid_port "${2:-}"
    SSH_OPTS+=(-p "$2")
    shift 2
  fi
  if [[ "$target" == *@* ]]; then ssh_session "$target" "$@"; fi

  for user in $DIRECT_USERS; do
    echo "🔑 Trying $user@$target ..." >&2
    rc=0
    out="$(batch_ssh "$user@$target" "exit 0" 2>&1)" || rc=$?
    # Cloud images accept root's key only to print "log in as ubuntu" and exit non-zero.
    if [[ $rc -eq 0 ]]; then ssh_session "$user@$target" "$@"; fi
    if [[ $rc -eq 255 && "$out" != *"Permission denied"* && "$out" != *"Too many authentication failures"* ]]; then
      # Unreachable or changed host key: another user will not help.
      ssh_session "$user@$target" "$@"
    fi
  done
  user="${DIRECT_USERS%% *}"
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

cmd_add() {
  local name="${1:-}" host port user identity jump tags work
  [[ -n "$name" ]] || name="$(prompt "Alias name")"
  [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "Invalid name: '$name' (use letters, digits, . _ -)"
  case " $COMMANDS " in *" $name "*) die "'$name' is a gsh command. Pick another name." ;; esac
  if is_host "$name"; then die "'$name' already exists. Use: $APP update $name"; fi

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
  {
    printf '\nHost %s\n  HostName %s\n  User %s\n  Port %s\n  IdentityFile %s\n' \
      "$name" "$host" "$user" "$port" "$(quote_path "$identity")"
    if [[ -n "$jump" ]]; then echo "  ProxyJump $jump"; fi
    if [[ -n "$tags" ]]; then echo "  #gsh-tags: $(clean_tags "$tags")"; fi
    cat <<EOF
  PreferredAuthentications publickey,password
  ServerAliveInterval 30
  ServerAliveCountMax 3
  StrictHostKeyChecking accept-new
EOF
  } >> "$work"
  commit_config "$work"
  echo "✅ Added $name"
  echo
  echo "Run on server (as root) after password login:"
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

# gsh run <@tag|@all|name> <command...>
cmd_run() {
  local hosts h failed="" rc
  [[ $# -ge 2 ]] || die "Usage: $APP run <@tag|@all|name> <command>"
  hosts="$(select_hosts "$1")"
  shift
  while IFS= read -r h; do
    echo "── $h"
    opts_for_alias "$h"
    rc=0
    batch_ssh "$h" "$@" || rc=$?
    if [[ $rc -ne 0 ]]; then echo "❌ $h: exit code $rc" >&2; failed="$failed $h"; fi
  done <<<"$hosts"
  [[ -z "$failed" ]] || die "Failed on:$failed"
}

check_one() {
  local out rc=0
  opts_for_alias "$1"
  out="$(batch_ssh "$1" "exit 0" 2>&1)" || rc=$?
  if [[ $rc -ne 255 ]]; then
    echo "✅ $1"
  elif [[ "$out" == *"Permission denied"* ]]; then
    echo "🔑 $1  reachable, but the key was not accepted"
  else
    echo "❌ $1  $(tr -d '\r' <<<"$out" | awk 'NF {l=$0} END {print l}')"
    return 1
  fi
}

cmd_check() {
  local hosts h dir i=0 bad=0
  hosts="$(select_hosts "${1:-@all}")"
  dir="$(mktemp -d)"
  while IFS= read -r h; do
    i=$((i + 1))
    { check_one "$h" || touch "$dir/failed"; } > "$dir/$(printf '%05d' "$i")" &
    # Small batches: sshd on a shared jump server drops connections above ~10 at once.
    if (( i % 8 == 0 )); then wait; fi
  done <<<"$hosts"
  wait
  cat "$dir"/[0-9]*
  if [[ -e "$dir/failed" ]]; then bad=1; fi
  rm -rf "$dir"
  return "$bad"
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
  if [[ $COMP_CWORD -eq 1 ]]; then words="$(gsh __complete all)"; else words="$(gsh __complete hosts)"; fi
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
  gsh sort
  gsh undo                     Revert the last config change

Many servers:
  gsh run <@tag|@all|name> <command>
  gsh check [@tag|name]        Test which servers are reachable
  gsh cp [-r] <file> <name>:<path>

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
