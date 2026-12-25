#!/usr/bin/env bash
# Runs gsh in a throwaway HOME with a fake ssh. Usage: tests/test.sh [bash-binary]
set -uo pipefail
SH="${1:-bash}"
GSH="$(cd "$(dirname "$0")/.." && pwd)/gsh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export HOME="$T"
mkdir -p "$T/.ssh" "$T/fake"
C="$T/.ssh/config"
fails=0

g() { PATH="$T/fake:$PATH" "$SH" "$GSH" "$@"; }
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1"; diff <(echo "$3") <(echo "$2"); fails=$((fails + 1)); fi; }
has() { if [[ "$2" == *"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1: '$3' not in: $2"; fails=$((fails + 1)); fi; }
calls() { cat "$T/calls" 2>/dev/null; rm -f "$T/calls"; }

# Fake ssh: logs calls; "$HOME/reply" may be sourced to decide output and exit code.
cat > "$T/fake/ssh" <<'E'
#!/bin/bash
if [ "$1" = -G ]; then echo "hostname ${FH:-1.1.1.1}"; exit; fi
echo "$*" >> "$HOME/calls"
[ -f "$HOME/reply" ] && . "$HOME/reply"
exit 0
E
cp "$T/fake/ssh" "$T/fake/scp"
printf '#!/bin/bash\nexit 2\n' > "$T/fake/getent"
printf '#!/bin/bash\necho "x.test is an alias for y.test."\necho "y.test has address 5.5.5.5"\n' > "$T/fake/host"
printf '#!/bin/bash\ncat > "$HOME/curl-stdin"; echo "$*" > "$HOME/curl-args"\n' > "$T/fake/curl"
chmod +x "$T/fake/"*

reset() { rm -rf "$T/.ssh/.gsh-undo"; cat > "$C" <<'E'
Host zeta
  HostName 1.1.1.1
  User root
  Port 2222
  #gsh-tags: iran web

# about alpha
Host alpha
  HostName 2.2.2.2
  User bob
  ProxyJump zeta

Match user git
  IdentityFile ~/.ssh/git

Host *
  Compression yes
E
}

# config editing
reset; before="$(cat "$C")"; g sort >/dev/null
ok "sort keeps blocks, comments and Match/* order" "$(cat -s "$C")" "# about alpha
Host alpha
  HostName 2.2.2.2
  User bob
  ProxyJump zeta

Host zeta
  HostName 1.1.1.1
  User root
  Port 2222
  #gsh-tags: iran web

Match user git
  IdentityFile ~/.ssh/git

Host *
  Compression yes"
g undo >/dev/null; ok "undo restores sort" "$(cat "$C")" "$before"
g rm alpha >/dev/null; has "rm keeps Match" "$(cat "$C")" "Match user git"
ok "rm removes block" "$(grep -c alpha "$C" | tr -d ' ')$(grep -c 2.2.2.2 "$C")" "10" # only the comment is left
g undo >/dev/null; ok "undo restores rm" "$(cat "$C")" "$before"
ok "rm unknown fails" "$(g rm nope 2>&1; echo $?)" "❌ No such server: nope
1"
printf '9.9.9.9\n\n\n\n\n\n' | g update alpha >/dev/null
ok "update changes only the host" "$(diff <(echo "$before") "$C")" "9c9
<   HostName 2.2.2.2
---
>   HostName 9.9.9.9"
printf '\n\n\n\nnone\ndb,@prod\n' | g update alpha >/dev/null
ok "update removes jump" "$(grep -c ProxyJump "$C")" "0"
ok "update sets tags" "$(g ls -q @prod)" "alpha"
printf '\n99999\n' | g update alpha >/dev/null 2>&1; ok "bad port rejected" "$?" "1"
ok "no temp files left" "$(ls -A "$T/.ssh" | grep -c tmp)" "0"

touch "$T/.ssh/id_ed25519" "$T/.ssh/id_ed25519.pub"
printf '3.3.3.3\n\nubuntu\n~/.ssh/id_ed25519\nzeta\niran\n' | g add new1 >/dev/null
has "add writes jump" "$(cat "$C")" "ProxyJump zeta"
ok "ls -q @tag" "$(g ls -q @iran)" "new1
zeta"
has "ls table" "$(g ls)" "new1   3.3.3.3  ubuntu  22    zeta  id_ed25519  iran"
g add new1 </dev/null >/dev/null 2>&1; ok "add refuses duplicate" "$?" "1"
g add run </dev/null >/dev/null 2>&1; ok "add refuses command name" "$?" "1"
for i in $(seq 25); do printf '\n%s\n\n\n\n\n' "$((1000 + i))" | g update zeta >/dev/null; done
ok "undo history is capped" "$(ls "$T/.ssh/.gsh-undo" | wc -l | tr -d ' ')" "20"
g undo >/dev/null; has "undo is newest first" "$(cat "$C")" "Port 1024"
mv "$C" "$T/real"; ln -s "$T/real" "$C"; g rm new1 >/dev/null
ok "symlinked config stays a symlink" "$([[ -L "$C" ]] && g ls -q)" "alpha
zeta"
rm "$C"; reset

# connecting
calls >/dev/null
g zeta uptime -p; ok "command is passed" "$(calls)" "zeta uptime -p"
echo 'exit 3' > "$T/reply"; g zeta; ok "exit code kept, no reconnect" "$? $(calls)" "3 zeta"
rm "$T/reply"
FH=x.test g zeta; has "CNAME resolves to the address" "$(calls)" "HostName=5.5.5.5 -o HostKeyAlias=x.test"
g root@1.2.3.4 -p 2200 ls; ok "direct with user" "$(calls)" "-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -i $T/.ssh/id_ed25519 -o IdentitiesOnly=yes -p 2200 root@1.2.3.4 ls"
g bob@zeta; ok "user@alias uses the alias config" "$(calls)" "bob@zeta"
echo 'case "$*" in *BatchMode*root@*) exit 142;; *BatchMode*ubuntu@*) echo "Permission denied (publickey)." >&2; exit 255;; esac' > "$T/reply"
g 1.2.3.4 2>/dev/null; ok "ip tries root, ubuntu, admin" "$(calls | grep -o '[a-z]*@1.2.3.4.*')" "root@1.2.3.4 exit 0
ubuntu@1.2.3.4 exit 0
admin@1.2.3.4 exit 0
admin@1.2.3.4"
echo 'echo "Connection refused" >&2; exit 255' > "$T/reply"
g 1.2.3.4 2>/dev/null; ok "unreachable ip stops early" "$? $(calls | grep -c ubuntu)" "255 0"
rm "$T/reply"

# many servers
g run @iran uptime -a >/dev/null; has "run by tag" "$(calls)" "zeta uptime -a"
echo 'case "$*" in *alpha*) exit 7;; esac' > "$T/reply"
has "run reports failures" "$(g run @all x 2>&1)" "Failed on: alpha"
echo 'case "$*" in *alpha*) echo "Connection timed out" >&2; exit 255;; esac' > "$T/reply"
ok "check" "$(g check; echo $?)" "❌ alpha  Connection timed out
✅ zeta
1"
rm "$T/reply"; calls >/dev/null
g cp f zeta:/tmp; ok "cp" "$(calls)" "f zeta:/tmp"
g run @none x >/dev/null 2>&1; ok "unknown tag fails" "$?" "1"

g run -p @all x >/dev/null; ok "parallel run reaches all" "$(calls | grep -c ' x$')" "2"
for i in $(seq 17); do printf '\nHost p%02d\n  HostName 4.4.4.%s\n  #gsh-tags: many\n' "$i" "$i"; done >> "$C"
echo 'case "$*" in *p08*|*p17*) exit 3;; *p01*) sleep 0.3;; esac' > "$T/reply"
out="$(g run -p @many x 2>&1)"
ok "parallel output is in order" "$(grep -o '^── .*' <<<"$out" | tr -d '\n')" "$(for i in $(seq 17); do printf '── p%02d' "$i"; done)"
has "parallel run reports failures" "$out" "Failed on: p08 p17"
rm "$T/reply"; reset; calls >/dev/null

# saved commands
g save up zeta 'cd /x && ls "a b"' >/dev/null
g do up --apply 'c d'; ok "do adds quoted arguments" "$(calls)" 'zeta cd /x && ls "a b" --apply c\ d'
g save all @iran date >/dev/null; g do all >/dev/null; has "do on a tag" "$(calls)" "zeta date"
echo y | g save up alpha 'echo \n' >/dev/null; g do up; ok "save replaces, keeps backslashes" "$(calls)" 'alpha echo \n'
g save bad nope x >/dev/null 2>&1; ok "save checks the server" "$?" "1"
g forget up >/dev/null; ok "forget" "$(g __complete saved)" "all"

# pub, tunnel
echo "ssh-ed25519 AAA me" > "$T/.ssh/id_ed25519.pub"
ok "pub" "$(g pub)" "ssh-ed25519 AAA me"
g tunnel zeta 3306 13306 >/dev/null; ok "tunnel" "$(calls)" "zeta -N -o ExitOnForwardFailure=yes -L 127.0.0.1:13306:localhost:3306"
g tunnel zeta 10.0.0.5:80 >/dev/null; has "tunnel to another host" "$(calls)" "127.0.0.1:80:10.0.0.5:80"

# pull
cat > "$T/remote-config" <<'E'
Host hub
  HostName 9.9.9.9
Host fresh
  HostName 6.6.6.6
  User admin
  ProxyCommand touch /tmp/evil
  IdentityFile /home/other/.ssh/id_rsa
Host evil
  HostName -oProxyCommand=x
Host alpha
  HostName 7.7.7.7
  User bob
Host zeta
  HostName 1.1.1.1
  Port 2222
E
printf '\nHost hub\n  HostName 9.9.9.9\n' >> "$C"; before="$(cat "$C")"
echo 'case "$*" in *config*) cat "$HOME/remote-config";; esac' > "$T/reply"
out="$(g pull hub </dev/null 2>&1)"; has "pull compares" "$out" "1 new, 1 different, 1 the same"
ok "pull without answers changes nothing" "$(cat "$C")" "$before"
printf 'y\ny\ny\n' | g pull hub >/dev/null 2>&1
has "pull adds through the jump server" "$(g ls)" "fresh  6.6.6.6  admin  22    hub"
has "pull updates, keeps our jump" "$(g ls)" "alpha  7.7.7.7  bob    22    zeta"
ok "pull never copies commands or odd hosts" "$(grep -cE 'ProxyCommand|evil|/home/other' "$C")" "0"
has "pull again finds nothing" "$(g pull hub 2>&1)" "Nothing to do"
rm "$T/reply"; g undo >/dev/null; ok "undo restores pull" "$(cat "$C")" "$before"
calls >/dev/null

# settings and backup
secret="p@ss w\$rd'\"\\"
printf '\n\n%s\n@chan\n%s\n\n\n' "123:ABC" "$secret" | g init >/dev/null 2>&1
ok "secrets survive init" "$(. "$T/.ssh/.gsh.env"; echo "$TG_BOT_TOKEN|$TG_CHAT_ID|$BACKUP_ZIP_PASS")" "123:ABC|@chan|$secret"
touch "$HOME/gsh-backup-old.zip"
g backup >/dev/null
has "token only on stdin" "$(cat "$T/curl-stdin")" "bot123:ABC/sendDocument"
ok "token not in curl args" "$(grep -c ABC "$T/curl-args")" "0"
ok "only the sent backup is deleted" "$(cd "$T" && ls gsh-backup-*)" "gsh-backup-old.zip"
rm "$T/gsh-backup-old.zip"
sed -i.bak '/TG_/d' "$T/.ssh/.gsh.env"; rm "$T/.ssh/.gsh.env.bak"
g backup >/dev/null; f="$(ls "$T"/gsh-backup-*.enc)"
saved="$(cat "$C")"; echo junk > "$C"
printf 'wrong\n' | (sed -i.bak '/BACKUP/d' "$T/.ssh/.gsh.env"; g restore "$f") >/dev/null 2>&1
ok "wrong password changes nothing" "$(cat "$C")" "junk"
printf '%s\n' "$secret" | g restore "$f" >/dev/null 2>&1; ok "restore" "$(cat "$C")" "$saved"
ok "old ~/.ssh is kept" "$(cat "$T"/.ssh.bak.*/config)" "junk"
if command -v zip >/dev/null; then # archive and env as written by gsh 1.x
  mkdir -p "$T/z/home/.ssh"; echo "Host fromzip" > "$T/z/home/.ssh/config"
  (cd "$T/z" && zip -qr -P "\$'\\nold'" "$T/old.zip" .)
  echo "BACKUP_ZIP_PASS=\"\$'\\nold'\"" > "$T/.ssh/.gsh.env"
  sleep 1; g restore "$T/old.zip" >/dev/null; ok "restore old zip" "$(g ls -q)" "fromzip"
fi

# self-update
if [[ -x /usr/bin/curl ]]; then
  mkdir "$T/inst"; cp "$GSH" "$T/inst/gsh"
  sed 's/^VERSION=.*/VERSION="9.9.9"/' "$GSH" > "$T/remote"
  GSH_URL="file://$T/remote" "$SH" "$T/inst/gsh" self-update >/dev/null
  ok "self-update" "$("$SH" "$T/inst/gsh" version)" "gsh 9.9.9"
  head -100 "$GSH" > "$T/remote"
  GSH_URL="file://$T/remote" "$SH" "$T/inst/gsh" self-update >/dev/null 2>&1
  ok "truncated update rejected" "$("$SH" "$T/inst/gsh" version)" "gsh 9.9.9"
fi

echo; [[ $fails -eq 0 ]] && echo "All passed" || { echo "$fails failed"; exit 1; }
