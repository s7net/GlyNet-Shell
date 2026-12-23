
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

`gsh <ip>` makes up to four login attempts. If your firewall bans after a few failed logins, use `user@ip`.

### Manage servers

```bash
gsh add web1                # asks for host, port, user, key, jump server and tags
gsh update web1             # Enter keeps the current value, other settings stay untouched
gsh rm web1
gsh ls                      # table: host, user, port, jump server, key, tags
gsh ls @iran                # only servers with this tag
gsh ls -q                   # names only, for scripts
gsh sort
gsh undo                    # revert the last config change (last 20 are kept)
```

Tags are stored in `~/.ssh/config` as a `#gsh-tags:` comment inside the server's block.

If a server has the same name as a gsh command, connect with `gsh -- <name>`.

### Many servers

```bash
gsh run @iran "uptime"      # or @all, or one name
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
