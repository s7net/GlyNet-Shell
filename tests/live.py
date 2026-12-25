#!/usr/bin/env python3
"""Runs gsh against real sshd servers on 127.0.0.1. Needs sshd and tmux.

Everything lives in a temporary folder: the client uses its own config and
known_hosts, and remote commands get a fake HOME with fake sudo/hostnamectl.
Usage: tests/live.py [bash-binary]
"""
import getpass, os, pty, select, shutil, signal, subprocess, sys, tempfile, time

SH = sys.argv[1] if len(sys.argv) > 1 else "bash"
GSH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "gsh")
T = tempfile.mkdtemp(prefix="gsh-live.", dir="/tmp")
ME = getpass.getuser()
BASE = 22000 + os.getpid() % 2000 * 5
fails = 0


def put(path, text, mode=0o600):
    path = os.path.join(T, path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


def get(path):
    try:
        with open(os.path.join(T, path)) as f:
            return f.read()
    except FileNotFoundError:
        return ""


def keygen(name):
    subprocess.run(["ssh-keygen", "-qt", "ed25519", "-N", "", "-f", f"{T}/{name}"], check=True)
    return get(name + ".pub")


def ok(name, cond, info=""):
    global fails
    print("ok  " if cond else "FAIL", name)
    if not cond:
        fails += 1
        print(info)


def server(n, keyfile=".ssh/authorized_keys"):
    """Start sshd number n; its remote HOME is T/s<n>."""
    home = f"{T}/s{n}"
    os.makedirs(home + "/.ssh", exist_ok=True)
    force = put(f"force{n}", f"""#!/bin/sh
HOME={home}; TMUX_TMPDIR={T}/s{n}; PATH={T}/rbin:$PATH; SHELL=/bin/bash; export HOME TMUX_TMPDIR PATH SHELL; cd
unset SSH_AUTH_SOCK
[ -n "$SSH_ORIGINAL_COMMAND" ] || exec /bin/bash --norc -i
exec sh -c "$SSH_ORIGINAL_COMMAND"
""", 0o755)
    conf = put(f"conf{n}", f"""Port {BASE + n}
ListenAddress 127.0.0.1
HostKey {T}/hostkey
AuthorizedKeysFile {home}/{keyfile}
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PidFile {T}/pid{n}
ForceCommand {force}
""")
    subprocess.run([shutil.which("sshd") or "/usr/sbin/sshd", "-f", conf, "-E", f"{T}/log{n}"], check=True)


def children(pid):
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return [c for p in out for c in [int(p), *children(int(p))]]


def drop(n):
    """Cut every connection to server n, but leave tmux running."""
    for pid in children(int(get(f"pid{n}"))):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def gsh(args, steps=(), timeout=15):
    """Run gsh on a terminal. steps: (text to wait for, reply or function)."""
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(SH, [SH, GSH, *args])
    out, seen, steps, end = b"", 0, list(steps), time.time() + timeout
    while time.time() < end:
        if select.select([fd], [], [], 0.1)[0]:
            try:
                data = os.read(fd, 4096)
            except OSError:
                break
            if not data:
                break
            out += data
        if steps:
            at = out.find(steps[0][0].encode(), seen)
            if at >= 0:
                text, reply = steps.pop(0)
                seen = at + len(text.encode())
                time.sleep(0.2)
                reply() if callable(reply) else os.write(fd, reply.encode())
    else:
        out += b"\n<TIMEOUT, waiting for: " + (steps[0][0].encode() if steps else b"exit") + b">"
        os.kill(pid, signal.SIGKILL)
    code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    os.close(fd)
    return code, out.decode(errors="replace")


def main():
    os.makedirs(T + "/h/.ssh")
    keygen("hostkey")
    password_key = keygen("password")  # stands in for a typed password
    pub = keygen("h/.ssh/id_ed25519")
    for name, body in {
        "sudo": 'echo "$*" >> "$HOME/sudo.log"; [ "$1" != tee ] || cat >/dev/null',
        "hostnamectl": "exit 0",
        "hostname": "echo oldname",
        "id": 'case "$1" in -u) echo 1000;; -nG) echo "users sudo";; esac',
    }.items():
        put("rbin/" + name, "#!/bin/sh\n" + body + "\n", 0o755)
    os.symlink(shutil.which("tmux"), T + "/rbin/tmux")
    opts = f"-F {T}/h/.ssh/config -o UserKnownHostsFile={T}/h/.ssh/known_hosts -o GlobalKnownHostsFile=/dev/null -o LogLevel=ERROR"
    put("bin/ssh", f"""#!/bin/bash
[ -e {T}/usepw ] && case "$*" in *ControlMaster=yes*) set -- -i {T}/password "$@";; esac
exec {shutil.which("ssh")} {opts} "$@"
""", 0o755)
    os.environ.update(HOME=T + "/h", PATH=f"{T}/bin:{os.environ['PATH']}", TERM="xterm-256color")
    os.environ.pop("SSH_AUTH_SOCK", None)
    for n in (1, 2, 3, 4):
        server(n, ".ssh/other" if n == 4 else ".ssh/authorized_keys")
    put("h/.ssh/config", "".join(
        f"Host web{n}\n  HostName 127.0.0.1\n  Port {BASE + n}\n  User {ME}\n"
        f"  IdentityFile ~/.ssh/id_ed25519\n  StrictHostKeyChecking accept-new\n\n" for n in (1, 2, 3, 4))
        .replace("~", T + "/h"))
    time.sleep(0.5)

    # login questions
    put("s1/.ssh/authorized_keys", password_key)
    put("usepw", "")
    prompt = "$ "
    code, out = gsh(["web1"], [("Install it?", "y\n"), ("Change it to 'web1'?", "y\n"), (prompt, "echo in-$((40+2))\n"), ("in-42", "exit\n")])
    ok("key is asked and installed at login, before the shell", "Key installed" in out and out.find("Install it?") < out.find("in-42") and pub.split()[1] in get("s1/.ssh/authorized_keys"), out)
    ok("hostname is changed", "hostnamectl set-hostname web1" in get("s1/sudo.log"), out + get("s1/sudo.log"))
    os.remove(T + "/usepw")
    code, out = gsh(["web1"], [(prompt, "exit\n")])
    ok("second login asks nothing", code == 0 and "Install it" not in out and "Change it" not in out, out)
    ok("no session left in the list", "No kept sessions" in gsh(["sessions"])[1])

    # dropped connection
    code, out = gsh(["web1"], [(prompt, "KEEP=77; echo re''ady\n"), ("ready", lambda: drop(1)), ("Enter = reconnect", "\n"), (prompt, "echo got-$KEEP\n"), ("got-77", "exit\n")])
    ok("reconnect continues the same shell", code == 0 and "got-77" in out, out)
    code, out = gsh(["web1"], [(prompt, "KEEP=88; echo re''ady\n"), ("ready", lambda: drop(1)), ("Enter = reconnect", "q\n")])
    ok("dropped session is listed", "dropped" in gsh(["sessions"])[1], out)
    code, out = gsh(["web1"], [("Continue it?", "y\n"), (prompt, "echo got-$KEEP\n"), ("got-88", lambda: drop(1)), ("Enter = reconnect", "q\n")])
    ok("next login offers to continue", "got-88" in out, out)
    code, out = gsh(["resume"], [(prompt, "echo again-$KEEP\n"), ("again-88", "exit\n")])
    ok("resume", "again-88" in out, out)
    gsh(["web1"], [(prompt, "echo re''ady\n"), ("ready", lambda: drop(1)), ("Enter = reconnect", "q\n")])
    code, out = gsh(["sessions", "kill", "1"])
    ok("sessions kill", code == 0 and "No kept sessions" in gsh(["sessions"])[1], out)
    port = str(BASE + 1)
    code, out = gsh([f"{ME}@127.0.0.1", "-p", port], [(prompt, "KEEP=99; echo re''ady\n"), ("ready", lambda: drop(1)), ("Enter = reconnect", "q\n")])
    code, out = gsh(["resume"], [(prompt, "echo got-$KEEP\n"), ("got-99", "exit\n")])
    ok("resume remembers the port of a direct login", "got-99" in out, out)

    # hostname command
    code, out = gsh(["hostname", "web1", "db.example.com"], [("(y/n)", "y\n")])
    ok("hostname command", "set-hostname db.example.com" in get("s1/sudo.log"), out)
    ok("bad hostname refused", gsh(["hostname", "web1", "a;b"])[0] == 1)

    # rotation: 1 normal, 2 with key options, 3 down, 4 ignores authorized_keys
    old = pub.split()[1]
    put("s1/.ssh/authorized_keys", password_key + pub)
    put("s2/.ssh/authorized_keys", 'from="127.0.0.1" ' + pub)
    put("s4/.ssh/other", pub)
    drop(3)
    os.kill(int(get("pid3")), signal.SIGTERM)
    code, out = gsh(["rotate"], [("Start?", "y\n"), ("assphrase", "\n"), ("again", "\n"), ("Continue without", "y\n"), ("Remove the old key", "y\n")], 40)
    new = get("h/.ssh/id_ed25519.pub").split()[1]
    s1, s2 = get("s1/.ssh/authorized_keys"), get("s2/.ssh/authorized_keys")
    ok("rotate replaces the key", new != old and new in s1 and old not in s1 and password_key in s1, out + s1)
    ok("rotate keeps key options", s2.startswith('from="127.0.0.1" ssh-ed25519 ' + new) and s2.count("\n") == 1, s2)
    ok("rotate: login works on all reachable servers", all(gsh([f"web{n}", "echo", "fine"])[1].strip() == "fine" for n in (1, 2, 4)), out)
    conf = get("h/.ssh/config")
    ok("rotate: failed servers keep the old key file", conf.count("id_ed25519.old-") == 2 and old in get("s4/.ssh/other"), conf)
    ok("rotate leaves no temporary files", not [f for f in os.listdir(T + "/h/.ssh") if "rotate" in f or "tmp" in f])

    # a new key that works nowhere must be rolled back
    put("h/.ssh/config", f"Host web4\n  HostName 127.0.0.1\n  Port {BASE + 4}\n  User {ME}\n  IdentityFile {T}/h/.ssh/id_ed25519\n")
    put("s4/.ssh/other", get("h/.ssh/id_ed25519.pub"))
    code, out = gsh(["rotate"], [("Start?", "y\n"), ("assphrase", "\n"), ("again", "\n")], 30)
    ok("rotate rolls back when nothing works", code == 1 and get("h/.ssh/id_ed25519.pub").split()[1] == new and gsh(["web4", "echo", "fine"])[1].strip() == "fine", out)


try:
    main()
finally:
    for n in (1, 2, 3, 4):
        subprocess.run(["tmux", "-L", "gsh", "kill-server"], env={**os.environ, "TMUX_TMPDIR": f"{T}/s{n}"}, stderr=subprocess.DEVNULL)
        if get(f"pid{n}"):
            drop(n)
            os.kill(int(get(f"pid{n}")), signal.SIGTERM)
    shutil.rmtree(T)
print("\nAll passed" if not fails else f"\n{fails} failed")
sys.exit(bool(fails))
