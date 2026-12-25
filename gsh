#!/usr/bin/env bash
# Must keep working on macOS's bash 3.2 and on mawk (no ${x,,}, no [[:space:]] in awk).
set -euo pipefail

APP="gsh"
VERSION="2.3.0"

SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"
GSH_ENV_FILE="$SSH_DIR/.gsh.env"
UNDO_DIR="$SSH_DIR/.gsh-undo"
UNDO_KEEP=20
KEYS_FILE="$SSH_DIR/.gsh-keys" # login questions that were already answered
SESSIONS_DIR="$SSH_DIR/.gsh-sessions" # one file per kept session: pid<TAB>port<TAB>started<TAB>target
SAVED_FILE="$SSH_DIR/.gsh-commands" # name<TAB>target<TAB>command
BIN_DIR="$HOME/bin"
GSH_URL="${GSH_URL:-https://raw.githubusercontent.com/s7net/GlyNet-Shell/refs/heads/main/gsh}"

COMMANDS="add update rm ls sort undo init run check cp pub key rotate hostname sessions resume pull tunnel save do forget backup restore completion self-update version help"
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
KEEP_SESSIONS="1"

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
      RESOLVE_HOST_BEFORE_CONNECT RESOLVE_PREFER KEEP_SESSIONS; do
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
  SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3)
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

# ---------- interactive login ----------
# The login itself is a shared background connection. The questions, the shell and
# a reconnect all run over it, so the password is asked only once.
MUX_DIR="" SERVER_ID=""

mux_close() {
  [[ -n "$MUX_DIR" ]] || return 0
  ssh -o "ControlPath=$MUX_DIR/s" -O exit gsh >/dev/null 2>&1 || true
  rm -rf "${MUX_DIR:?}"
  MUX_DIR=""
}

mux_open() {
  mux_close
  # /tmp, because socket paths are limited to about 100 characters
  MUX_DIR="$(mktemp -d /tmp/gsh.XXXXXX)"
  trap mux_close EXIT
  run_ssh -f -N -o ControlMaster=yes -o "ControlPath=$MUX_DIR/s" -o ControlPersist=300 "$1"
}

mux_ssh() { run_ssh -o ControlMaster=no -o "ControlPath=$MUX_DIR/s" "$@"; }

answered() { grep -qxF -e "$1" "$KEYS_FILE" 2>/dev/null; }
remember() { answered "$1" || echo "$1" >> "$KEYS_FILE"; }

# If the login failed because the host key changed, offer to forget the old key.
accept_changed_key() {
  local bad
  bad="$(changed_host_key "$1")"
  [[ -n "$bad" ]] || return 1
  echo >&2
  echo "⚠️  The SSH host key of $bad has changed." >&2
  echo "This is normal after a reinstall or IP reuse. Otherwise it may be an attack." >&2
  [[ -t 0 ]] || { echo "To accept it: ssh-keygen -R '$bad'" >&2; return 1; }
  confirm_yn "Remove the old key and retry?" || { echo "❌ Aborted, nothing changed."; return 1; }
  ssh-keygen -R "$bad" >/dev/null 2>&1 || die "Could not remove the old key of $bad"
  # Probably a reinstalled server, so ask the login questions again.
  if [[ -n "$SERVER_ID" && -f "$KEYS_FILE" ]]; then
    awk -v id="$SERVER_ID" '$1!=id' "$KEYS_FILE" > "$KEYS_FILE.tmp"
    mv "$KEYS_FILE.tmp" "$KEYS_FILE"
  fi
}

login() {
  mux_open "$1" && return 0
  accept_changed_key "$1" && mux_open "$1"
}

ask_key() {
  local target="$1" pub id ans rc=0
  pub="$(identity_for "$target").pub"
  [[ -f "$pub" ]] || return 0
  id="$SERVER_ID $(awk 'NR==1 {print $2}' "$pub")" # a new key is offered again
  if answered "$id"; then return 0; fi
  # shellcheck disable=SC2016
  mux_ssh -o BatchMode=yes "$target" "sh -c '"'
    set -- $(cat)
    grep -qF -e "$2" "$HOME/.ssh/authorized_keys" 2>/dev/null || exit 10
  '"'" < "$pub" >/dev/null 2>&1 || rc=$?
  if [[ $rc -eq 0 ]]; then remember "$id"; return 0; fi
  [[ $rc -eq 10 ]] || return 0 # not a normal shell account
  read -r -p "🔑 Your key is not on this server. Install it? (y = yes, n = not now, never): " ans || return 0
  case "$ans" in
    [Yy]|[Yy][Ee][Ss])
      if ! install_key "$target" "$pub" -o ControlMaster=no -o "ControlPath=$MUX_DIR/s"; then
        echo "❌ Could not install the key." >&2
        return 0
      fi
      remember "$id"
      if batch_ssh -o ControlPath=none -i "${pub%.pub}" "$target" "exit 0" >/dev/null 2>&1; then
        echo "✅ Key installed. Next login needs no password."
      else
        echo "⚠️  Key copied, but login with it did not work. Check PubkeyAuthentication on the server, or the key's passphrase." >&2
      fi ;;
    [Nn][Ee][Vv][Ee][Rr]) remember "$id" ;;
  esac
}

valid_hostname() {
  local part='[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?'
  [[ ${#1} -le 64 && "$1" =~ ^$part(\.$part)*$ ]]
}

# set_hostname <target> <validated name> [ssh options...]
set_hostname() {
  local target="$1" name="$2" tty=()
  shift 2
  if [[ -t 0 && -t 1 ]]; then tty=(-t); fi # sudo may ask for a password
  # sudo gets slow and prints warnings when the name is missing from /etc/hosts.
  run_ssh ${tty[@]+"${tty[@]}"} "$@" "$target" "sh -c '
    s=; [ \$(id -u) = 0 ] || s=sudo
    \$s hostnamectl set-hostname $name || exit 1
    grep -qwF -e $name /etc/hosts || echo 127.0.1.1 $name | \$s tee -a /etc/hosts >/dev/null
  '"
}

# ask_hostname <server name> <current hostname>: once per server, whatever the answer
ask_hostname() {
  local id="$SERVER_ID hostname $1"
  if [[ "$2" == "$1" ]] || answered "$id" || ! is_host "$1" || ! valid_hostname "$1"; then return 0; fi
  remember "$id"
  confirm_yn "🏷  The hostname here is '$2'. Change it to '$1'?" || return 0
  if set_hostname "$1" "$1" -o ControlMaster=no -o "ControlPath=$MUX_DIR/s"; then
    echo "✅ Hostname is now $1"
  else
    echo "❌ Could not change it. Try later: $APP hostname $1" >&2
  fi
}

# ----- kept sessions: the shell runs inside tmux on the server -----

# Command for the server. A private tmux socket, no config, no status bar and no
# prefix key, so it feels like a plain shell and the user's own tmux still works.
keep_command() { # new|resume <id>
  # shellcheck disable=SC2016
  local pre='infocmp "$TERM" >/dev/null 2>&1 || { TERM=xterm-256color; export TERM; }; '
  if [[ "$1" == resume ]]; then
    printf "sh -c '%s'" "${pre}tmux -L gsh has-session -t $2 2>/dev/null || exit 97; exec tmux -u -L gsh attach-session -d -t $2"
  else
    printf "sh -c '%s'" "${pre}exec tmux -u -L gsh -f /dev/null start-server \\; set -g status off \\; set -g prefix None \\; set -g mouse off \\; set -s escape-time 10 \\; set -g history-limit 50000 \\; set -g default-terminal screen-256color \\; set -g terminal-overrides \",*:smcup@:rmcup@\" \\; new-session -s $2 \"exec env -u TMUX -u TMUX_PANE \\\"\\\$SHELL\\\" -l\""
  fi
}

session_state() { if kill -0 "$1" 2>/dev/null; then echo open; else echo dropped; fi; }

# One line per kept session: id, state, port, started, target
list_sessions() {
  local f pid port started target
  for f in "$SESSIONS_DIR"/*; do
    [[ -f "$f" ]] || continue
    IFS=$'\t' read -r pid port started target < "$f" || continue
    printf '%s\t%s\t%s\t%s\t%s\n' "${f##*/}" "$(session_state "$pid")" "$port" "$started" "$target"
  done
}

session_write() { # <id> <port> <started> <target>
  mkdir -p "$SESSIONS_DIR"
  chmod 700 "$SESSIONS_DIR"
  printf '%s\t%s\t%s\t%s\n' "$$" "$2" "$3" "$4" > "$SESSIONS_DIR/$1"
}

session_forget() { rm -f "${SESSIONS_DIR:?}/${1:?}"; }

# interactive <target> <port or -> [session id to resume]
interactive() {
  local target="$1" port="$2" sid="${3:-}" mode=plain rc started probe tmux_ok can_name current old
  if [[ -n "$sid" ]]; then mode=resume; fi
  SERVER_ID="$(ssh -G ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$target" 2>/dev/null | awk '
    $1=="user" {u=$2} $1=="hostname" {h=$2} $1=="hostkeyalias" {a=$2} $1=="port" {p=$2}
    END { print u "@" (a=="" || a=="none" ? h : a) ":" p }')"

  if [[ $mode == plain ]]; then
    old="$(list_sessions | T="$target" P="$port" awk -F '\t' '$2=="dropped" && $5==ENVIRON["T"] && $3==ENVIRON["P"] {l=$1 "\t" $4} END {print l}')"
    if [[ -n "$old" ]] && confirm_yn "⏸  You have a dropped session here from ${old#*$'\t'}. Continue it?"; then
      sid="${old%%$'\t'*}"; mode=resume
    fi
  fi

  login "$target" || exit 255

  if [[ $mode == plain ]]; then
    ask_key "$target"
    # Devices without a normal shell do not answer, and get a plain login.
    # shellcheck disable=SC2016
    probe="$(mux_ssh -o BatchMode=yes "$target" "sh -c '"'
      t=no; command -v tmux >/dev/null 2>&1 && t=yes
      h=no
      if command -v hostnamectl >/dev/null 2>&1 && [ ! -d /usr/local/cpanel ]; then
        case " $(id -u) $(id -nG) " in " 0 "*|*" sudo "*|*" wheel "*|*" admin "*) h=yes ;; esac
      fi
      echo "gsh-probe $t $h $(hostname)"
    '"'" </dev/null 2>/dev/null | sed -n 's/^gsh-probe //p' || true)"
    read -r tmux_ok can_name current <<<"$probe" || true
    if [[ "$can_name" == yes ]]; then ask_hostname "$target" "$current"; fi
    if [[ "$KEEP_SESSIONS" == 1 && "$tmux_ok" == yes ]]; then
      mode=new; sid="g$(date +%s)-$$"
    elif [[ "$KEEP_SESSIONS" == 1 && "$tmux_ok" == no ]]; then
      echo "ℹ️  No tmux on this server, so a dropped connection cannot be continued." >&2
    fi
  fi

  started="$(date '+%m-%d %H:%M')"
  if [[ $mode == resume ]]; then started="$(cut -f3 "$SESSIONS_DIR/$sid")"; fi
  while [[ $mode != plain ]]; do
    session_write "$sid" "$port" "$started" "$target"
    rc=0; SECONDS=0
    mux_ssh -t "$target" "$(keep_command "$mode" "$sid")" || rc=$?
    if [[ $rc -eq 255 ]]; then
      mode=resume
      echo
      echo "🔌 Connection lost. Your programs are still running on the server."
      while true; do
        read -r -p "Enter = reconnect, q = later (with: $APP resume): " probe || exit 255
        [[ "$probe" != q ]] || exit 255
        if login "$target"; then break; fi
      done
      continue
    fi
    # Another window may have taken this session over; then it is not ours to forget.
    if [[ "$(cut -f1 "$SESSIONS_DIR/$sid" 2>/dev/null)" == "$$" ]]; then session_forget "$sid"; fi
    if [[ $rc -eq 97 && $mode == resume ]]; then die "That session no longer exists on the server (closed, or the server restarted)."; fi
    # tmux could not start: do not lock the user out
    if [[ $rc -ne 0 && $mode == new && $SECONDS -lt 3 ]]; then mode=plain; continue; fi
    finish_login "$rc"
  done
  rc=0
  mux_ssh "$target" || rc=$?
  finish_login "$rc"
}

finish_login() {
  mux_close
  offer_save "$1"
  exit "$1"
}

# gsh sessions [kill <number>]
cmd_sessions() {
  local all line sid port target TARGET rc=0
  all="$(list_sessions)"
  if [[ "${1:-}" == kill ]]; then
    [[ "${2:-}" =~ ^[0-9]+$ ]] || die "Usage: $APP sessions kill <number>"
    line="$(awk -v n="$2" 'NR==n+0' <<<"$all")"
    [[ -n "$line" ]] || die "No session number $2"
    IFS=$'\t' read -r sid _ port _ target <<<"$line"
    opts_for "$target"
    if [[ "$port" != - ]]; then SSH_OPTS+=(-p "$port"); fi
    run_ssh "$TARGET" "tmux -L gsh kill-session -t $sid" </dev/null || rc=$?
    [[ $rc -ne 255 ]] || die "Could not reach $target, session kept in the list."
    session_forget "$sid"
    echo "✅ Closed the session on $target"
    return 0
  fi
  if [[ -z "$all" ]]; then echo "No kept sessions."; return 0; fi
  awk -F '\t' '{printf "%3d) %-8s %s  %s%s\n", NR, $2, $4, $5, ($3=="-" ? "" : ":" $3)}' <<<"$all"
  echo
  echo "Continue one: $APP resume [number]    Close one: $APP sessions kill <number>"
}

# gsh resume [number|server]: without an argument, the newest dropped session
cmd_resume() {
  local all line sid port target TARGET
  [[ -t 0 && -t 1 ]] || die "resume needs a terminal."
  all="$(list_sessions)"
  line="$(W="${1:-}" awk -F '\t' '
    BEGIN { w=ENVIRON["W"] }
    (w ~ /^[0-9]+$/) ? (NR==w+0) : ($2=="dropped" && (w=="" || $5==w)) { l=$0 }
    END { print l }' <<<"$all")"
  [[ -n "$line" ]] || die "No such dropped session. List them: $APP sessions"
  IFS=$'\t' read -r sid _ port _ target <<<"$line"
  opts_for "$target"
  if [[ "$port" != - ]]; then SSH_OPTS+=(-p "$port"); fi
  echo "▶️  Continuing on $target ..."
  interactive "$TARGET" "$port" "$sid"
}

# ssh_session <target> [ssh args / command...]
SESSION_PORT="-" # explicit port of a direct login, needed to resume it
ssh_session() {
  local target="$1" rc=0
  if [[ $# -eq 1 && -t 0 && -t 1 ]]; then interactive "$target" "$SESSION_PORT"; fi
  run_ssh "$@" || rc=$?
  # 255 is ssh's own failure; anything else is the remote command's exit code.
  if [[ $rc -eq 255 ]] && accept_changed_key "$target"; then
    rc=0
    run_ssh "$@" || rc=$?
  fi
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
    SESSION_PORT="$port"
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
  KEEP_SESSIONS="$(prompt "Keep sessions alive when the connection drops? (1/0)" "$KEEP_SESSIONS")"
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

# gsh hostname <server> [new name]   (default: the server's name in gsh)
cmd_hostname() {
  local TARGET new="${2:-${1:-}}" info
  [[ -n "${1:-}" ]] || die "Usage: $APP hostname <server> [new name]"
  valid_hostname "$new" || die "Not a valid hostname: '$new' (letters, digits, - and . only)"
  opts_for "$1"
  info="$(run_ssh -n "$TARGET" "sh -c 'command -v hostnamectl >/dev/null || exit 3; [ -d /usr/local/cpanel ] && echo cpanel || echo -; hostname'")" ||
    die "Could not read the hostname of $1 (no connection, or no hostnamectl there)."
  if [[ "${info#*$'\n'}" == "$new" ]]; then echo "✅ The hostname is already $new"; return 0; fi
  if [[ "${info%%$'\n'*}" == cpanel ]]; then
    echo "⚠️  This is a cPanel server. A wrong hostname can break its license and mail."
    echo "   It must be a full name such as server.example.com that points to this server."
  fi
  confirm_yn "Change the hostname of $1 from '${info#*$'\n'}' to '$new'?" || die "Not changed."
  set_hostname "$TARGET" "$new" || die "Could not change the hostname."
  echo "✅ Hostname is now $new (open shells show it after the next login)"
}

# ---------- key rotation ----------
# Order matters: new key onto the servers, swap the local files, prove that login
# works, and only then remove the old key. A server that fails keeps the old key.

ROT_DIR="" ROT_AGENT=""
ROT_OLD="" ROT_NEW="" ROT_NOTE="" # "type blob" of both keys, comment of the new one

# Batch ssh that reads the remote script from stdin.
rot_ssh() { run_ssh -o BatchMode=yes -o ConnectTimeout=8 "$1" "sh -s"; }

rot_add() {
  opts_for_alias "$1"
  # A line with options such as from="..." is copied with its options.
  { printf 'OLD="%s"; NEW="%s"; NOTE="%s"; export OLD NEW\n' "$ROT_OLD" "$ROT_NEW" "$ROT_NOTE"; cat <<'REMOTE'
umask 077
f=$HOME/.ssh/authorized_keys
mkdir -p "$HOME/.ssh" && touch "$f" || exit 1
if grep -qF -e "$NEW" "$f"; then exit 0; fi
line=$(awk '!d && $0 !~ /^[ \t]*#/ && (i=index($0, ENVIRON["OLD"])) {
  print substr($0, 1, i-1) ENVIRON["NEW"] substr($0, i+length(ENVIRON["OLD"])); d=1 }' "$f")
[ -n "$line" ] || line="$NEW $NOTE"
if [ -n "$(tail -c 1 "$f")" ]; then echo >> "$f"; fi
printf '%s\n' "$line" >> "$f" || exit 1
if command -v restorecon >/dev/null 2>&1; then restorecon -RF "$HOME/.ssh"; fi
exit 0
REMOTE
  } | rot_ssh "$1" >/dev/null || { echo "❌ $1: could not add the new key"; return 1; }
  echo "➕ $1"
}

rot_verify() {
  opts_for_alias "$1"
  batch_ssh "$1" "exit 0" >/dev/null 2>&1 || { echo "❌ $1: login with the new key failed"; return 1; }
  echo "✅ $1"
}

# rot_drop <server> <key to remove> <key that must be there>
rot_drop() {
  opts_for_alias "$1"
  { printf 'DROP="%s"; KEEP="%s"\n' "$2" "$3"; cat <<'REMOTE'
umask 077
f=$HOME/.ssh/authorized_keys
grep -qF -e "$KEEP" "$f" || exit 1
t=$f.gsh.$$
cp -p "$f" "$t" || exit 1
grep -vF -e "$DROP" "$f" > "$t"
grep -qF -e "$KEEP" "$t" || exit 1
if [ -L "$f" ]; then cat "$t" > "$f"; else mv "$t" "$f"; fi
REMOTE
  } | rot_ssh "$1" >/dev/null || { echo "❌ $1: the old key is still there"; return 1; }
  echo "🗑  $1"
}

# Servers of the first list that are not in the second (space separated) one
without() { local h; while IFS= read -r h; do case " $2 " in *" $h "*) ;; *) echo "$h" ;; esac; done <<<"$1"; }

rot_cleanup() {
  if [[ -n "$ROT_AGENT" ]]; then kill "$ROT_AGENT" 2>/dev/null || true; fi
  if [[ -n "$ROT_DIR" ]]; then rm -rf "${ROT_DIR:?}"; fi
}

# Point servers back to the old key file.
rot_keep_old() { # <space separated servers> <old key file>
  local h work
  [[ -n "${1// /}" ]] || return 0
  work="$(work_copy)"
  for h in $1; do
    if own_block "$h"; then block_edit set "$work" "$h" IdentityFile "$(quote_path "$2")"
    else echo "⚠️  $h: set 'IdentityFile $2' by hand in ~/.ssh/config" >&2; fi
  done
  commit_config "$work"
}

# gsh rotate [private key file]: replace the default key here and on every server using it
cmd_rotate() {
  local id src="${1:-}" hosts="" h f new old bad good failed_add type=ed25519 bits=()
  id="$(expand_tilde "$DEFAULT_IDENTITY")"
  [[ -f "$id" && -f "$id.pub" ]] || die "Default key not found: $id"
  if [[ -n "$src" && ! -f "$src" ]]; then die "File not found: $src"; fi

  while IFS= read -r h; do
    [[ -n "$h" ]] || continue
    while IFS= read -r f; do
      f="${f%\"}"; f="${f#\"}"
      if [[ "$(expand_tilde "$f")" == "$id" ]]; then hosts="$hosts$h"$'\n'; break; fi
    done < <(ssh -G "$h" 2>/dev/null </dev/null | sed -n 's/^identityfile //p')
  done <<<"$(list_hosts)"
  hosts="${hosts%$'\n'}"
  [[ -n "$hosts" ]] || die "No server uses $id"

  echo "Key to replace: $id"
  echo "Servers using it:"
  sed 's/^/  /' <<<"$hosts"
  echo "The old key stays on a server until login with the new one has worked there."
  confirm_yn "Start?" || die "Nothing was changed."

  ROT_DIR="$(mktemp -d "$SSH_DIR/.gsh-rotate.XXXXXX")"
  trap rot_cleanup EXIT
  new="$ROT_DIR/key"
  if [[ -n "$src" ]]; then
    (umask 077; cat "$src" > "$new")
    ssh-keygen -y -f "$new" > "$new.pub" || die "$src is not a usable private key."
  else
    if [[ "$(cat "$id.pub")" == ssh-rsa* ]]; then type=rsa; bits=(-b 4096); fi # old servers may know only rsa
    echo "Creating a new $type key (empty passphrase = none):"
    ssh-keygen -q -t "$type" ${bits[@]+"${bits[@]}"} -f "$new" -C "$(whoami)@$(hostname) $(date +%Y-%m-%d)" ||
      die "Nothing was changed."
  fi
  ROT_OLD="$(awk 'NR==1 {print $1 " " $2}' "$id.pub")"
  ROT_NEW="$(awk 'NR==1 {print $1 " " $2}' "$new.pub")"
  ROT_NOTE="$(awk 'NR==1 {$1=$2=""; print}' "$new.pub" | tr -cd 'A-Za-z0-9@._ -')"
  [[ "$ROT_OLD" != "$ROT_NEW" ]] || die "That is already the current key."

  # A private agent, so passphrases are asked once and no other key can hide a failure.
  eval "$(ssh-agent -s)" >/dev/null
  ROT_AGENT="$SSH_AGENT_PID"
  ssh-add -q "$id" || die "Could not load $id. Nothing was changed."
  ssh-add -q "$new" || die "Could not load the new key. Nothing was changed."

  echo; echo "1/3 Adding the new key"
  FAILED=""; fan_out rot_add "$hosts"
  failed_add="$FAILED"
  good="$(without "$hosts" "$failed_add")"
  [[ -n "$good" ]] || die "No server could be reached. Your key was not changed."
  if [[ -n "$failed_add" ]] && ! confirm_yn "Continue without:$failed_add ? (they keep the old key)"; then
    fan_out rot_drop "$good" "$ROT_NEW" "$ROT_OLD" >/dev/null
    die "Stopped. Your key was not changed."
  fi

  old="$id.old-$(date +%Y%m%d-%H%M%S)"
  cp -p "$id" "$old"; cp -p "$id.pub" "$old.pub"
  chmod 600 "$new"
  mv "$new" "$id"; mv "$new.pub" "$id.pub"
  ssh-add -q -d "$old.pub" 2>/dev/null || true
  rot_keep_old "$failed_add" "$old"

  echo; echo "2/3 Testing login with the new key"
  FAILED=""; fan_out rot_verify "$good"
  bad="$FAILED"
  good="$(without "$good" "$bad")"
  if [[ -z "$good" ]]; then
    cp -p "$old" "$id"; cp -p "$old.pub" "$id.pub"
    die "The new key works nowhere, so the old one was put back."
  fi
  rot_keep_old "$bad" "$old"

  echo; echo "3/3 Removing the old key"
  FAILED=""
  if confirm_yn "Remove the old key from the servers where the new one works?"; then
    fan_out rot_drop "$good" "$ROT_OLD" "$ROT_NEW"
  else
    echo "Kept. The old key still opens those servers."
  fi

  echo
  echo "✅ New key is active: $id"
  echo "   Old key saved as: $old"
  if [[ -n "$failed_add$bad" ]]; then echo "⚠️  Still on the old key:$failed_add$bad"; fi
  if [[ -n "$FAILED" ]]; then echo "⚠️  Old key not removed from:$FAILED"; fi
  echo "ℹ️  GitHub and servers not listed in gsh still know only the old key. Add the new one there ($APP pub)."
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
  gsh rotate [key file]        Replace the default key here and on all servers using it
  gsh hostname <server> [new]  Change the server's hostname
  gsh pull <server>            Copy the server list from another machine
  gsh sort
  gsh undo                     Revert the last config change

Many servers:
  gsh run [-p] <@tag|@all|name> <command>   (-p: in parallel)
  gsh check [@tag|name]        Test which servers are reachable
  gsh cp [-r] <file> <name>:<path>
  gsh tunnel <name> <[host:]port> [local port]

Dropped connections:
  gsh sessions                 List kept sessions
  gsh resume [number|name]     Continue where you were
  gsh sessions kill <number>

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
    rotate) cmd_rotate "$@" ;;
    hostname) cmd_hostname "$@" ;;
    sessions) cmd_sessions "$@" ;;
    resume) cmd_resume "$@" ;;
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
