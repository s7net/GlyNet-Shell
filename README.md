
# GlyNet Shell (gsh)

GlyNet Shell (gsh) is a lightweight terminal tool designed to simplify SSH management across multiple servers, especially when using firewall restrictions and jump servers.

The idea started when I deployed **CSF firewall** on all servers and restricted SSH access to specific trusted IP ranges.
Since I connect from multiple platforms and most free SSH managers don’t properly sync configurations, I built **gsh**.

gsh helps you centralize SSH management through a single intermediary server (jump server / bastion host model).

---

## ✨ Features

* Simple SSH host management (add / update / remove)
* Auto SSH config management
* Optional hostname → fresh IP resolving before connect (useful for DNS/CDN / Anycast)
* Secure backup of:

  * `~/.ssh`
  * `~/bin`
* AES-256 encrypted backups
* Direct connect to unsaved servers, jump servers, tags, bulk commands, health check
* Optional Telegram backup upload
* Designed for jump server workflows
* Zero database / zero daemon — pure bash

---

## 📦 Installation

### One-Line Install (Recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/s7net/GlyNet-Shell/refs/heads/main/install-gsh.sh | bash
```

or

```bash
wget -qO- https://raw.githubusercontent.com/s7net/GlyNet-Shell/refs/heads/main/install-gsh.sh | bash
```

---

### What Installer Does

If you are **root**:

```
/usr/local/bin/gsh
```

If you are **normal user**:

```
~/bin/gsh
```

Also installs:

```
~/.ssh/.gsh.env
```

---

## ⚙️ Configuration

Main config file:

```
~/.ssh/.gsh.env
```

You can edit values manually or run:

```bash
gsh init
```

---

## 🚀 Usage

### Connect

```bash
gsh                         # pick a server from a list (uses fzf if installed)
gsh web1                    # connect
gsh web1 uptime             # run one command
gsh root@1.1.1.1            # not saved yet: connect with the default key
gsh 1.1.1.1                 # same, tries root, then ubuntu, then admin
gsh 1.1.1.1 -p 2222         # custom port (-p comes right after the address)
```

After a direct login, gsh offers to save the server under a name.

Right after login, gsh may ask two things before the shell opens:

* **Install your key**, if the server does not have it. The password is not asked again. `never` stops the question for that server.
* **Set the hostname** to the server's name in gsh. Asked only once per server, only with root or sudo rights, and never on cPanel servers.

Answers are remembered in `~/.ssh/.gsh-keys`.

`gsh <ip>` makes up to four login attempts. If your firewall bans after a few failed logins, use `user@ip`.

### Manage servers

```bash
gsh add web1                # asks for host, port, user, key, jump server and tags
gsh update web1             # Enter keeps the current value, other settings stay untouched
gsh rm web1
gsh pub                     # print your default public key
gsh key web1                # install that key on the server (asks for the password once)
gsh ls                      # table: host, user, port, jump server, key, tags
gsh ls @iran                # only servers with this tag
gsh ls -q                   # names only, for scripts
gsh sort
gsh undo                    # revert the last config change (last 20 are kept)
```

Tags are stored in `~/.ssh/config` as a `#gsh-tags:` comment inside the server's block.

If a server has the same name as a gsh command, connect with `gsh -- <name>`.

### Continue after a dropped connection

If the server has `tmux`, your shell survives a lost connection. gsh offers to reconnect, and the next `gsh web1` offers to continue.

```bash
gsh sessions                # list kept sessions
gsh resume                  # continue the newest dropped one (or: gsh resume 2, gsh resume web1)
gsh sessions kill 2         # close one for good
```

`exit` ends a session normally. A server restart ends it too. To turn this off, set `KEEP_SESSIONS="0"` in `~/.ssh/.gsh.env`.

### Change the hostname

```bash
gsh hostname web1                    # use the name from gsh
gsh hostname web1 db.example.com
```

Uses `hostnamectl` and adds the name to `/etc/hosts` if it is missing there.

### Replace your key everywhere

```bash
gsh rotate                  # create a new key
gsh rotate ~/new_key        # or use this private key
```

Adds the new key to every server that uses the default key, tests the login, and only then removes the old key (it asks first). Servers that fail keep the old key and stay reachable. The old key is saved next to the new one as `*.old-<date>`. GitHub and servers that are not in gsh must be updated by hand.

### Copy the server list from another machine

```bash
gsh pull Neon
```

Reads `~/.ssh/config` on `Neon`, shows what is new or different, and asks before changing anything. Only host, user, port, jump server and tags are copied, never private keys or other options. Servers that exist only here are kept.

### Saved commands

```bash
gsh save sync web1 "cd /var/www/app && php artisan orders:sync"
gsh do sync                 # run it
gsh do sync --apply         # with extra arguments
gsh do                      # list all
gsh forget sync
```

The target can also be a tag: `gsh save up @iran uptime`. Commands are stored as plain text in `~/.ssh/.gsh-commands`, so do not put passwords in them.

### Tunnel

```bash
gsh tunnel web1 3306        # the server's port 3306 on 127.0.0.1:3306
gsh tunnel web1 3306 13306  # on local port 13306
gsh tunnel web1 10.0.0.5:80 8080
```

### Many servers

```bash
gsh run @iran "uptime"      # or @all, or one name
gsh run -p @iran "uptime"   # in parallel, 8 at a time
gsh check                   # which servers are reachable
gsh check @iran
gsh cp file.txt web1:/tmp   # also: gsh cp -r web1:/var/log ./logs
```

### Tab completion

```bash
source <(gsh completion bash)   # in ~/.bashrc
source <(gsh completion zsh)    # in ~/.zshrc
```

### Update gsh

```bash
gsh self-update
gsh version
```

---

## 💾 Backup & Restore

```bash
gsh backup
gsh restore gsh-backup-20260101-120000.tar.gz.enc
```

The backup holds `~/.ssh` (keys, config, gsh settings) and `~/bin`, encrypted with AES-256. If Telegram is configured it is sent there and the local copy is deleted. Old `.zip` backups can still be restored.

To open a backup without gsh:

```bash
openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 600000 -in FILE | tar xz
```

---

## 🔐 Security Notes

* `.gsh.env` stored with `chmod 600`
* `.ssh` enforced as `700`
* Backups are encrypted with AES-256 (openssl)
* No telemetry
* No background services

---

## 🧠 Recommended Use Case

Perfect for:

* Jump server environments
* Bastion SSH architectures
* Teams managing multiple nodes
* Users with restricted firewall SSH access
* DevOps / Infra engineers

---

## 🛠 Requirements

Works on Linux and macOS. Usually preinstalled:

* bash
* ssh
* curl or wget
* openssl (for backup), unzip (only for old `.zip` backups)

---

## 📁 Project Files

Main binary:

```
gsh
```

Default config template:

```
.gsh.env
```

Installer:

```
install-gsh.sh
```

---

## ❤️ Why gsh Exists

Because SSH management should be:

* Simple
* Syncable
* Scriptable
* Portable
* Secure

Made by [AmirHossein Soleimani (s7net)](https://s7net.ir).
