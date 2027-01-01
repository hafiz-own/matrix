"""Run as a normal user with python-pexpect, GNU Stow, age, rclone and jq installed."""
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile

import pexpect

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = Path("dotfiles/matrix/.config/matrix/scripts")
UNITS = Path("dotfiles/systemd/.config/systemd/user")
DUMMY = "[gdrive]\ntype = drive\n[gdrive_ho27]\ntype = drive\n[mega]\ntype = mega\n"
PASSPHRASE = secrets.token_urlsafe(32)

# Only listremotes is delegated to real rclone, against dummy files.
MOCK = r"""#!/bin/bash
set -eu
case ${0##*/} in
    gum)
        case $1 in
            file) [[ -n $PICK ]] || exit 130; echo "$PICK" ;;
            confirm) echo "$2" >> "$HOME/questions"; [[ $CONFIRM == yes ]] ;;
            choose)
                echo "$4" >> "$HOME/defaults"
                if [[ $3 == "Mount startup preference" && $CHOICE == "Configure accounts manually" ]]; then
                    echo "$4"
                else
                    echo "${CHOICE:-$4}"
                fi ;;
        esac ;;
    rclone)
        [[ $1 == --config && $2 == "$HOME"/run/matrix-rclone-*/rclone.conf ]] || exit 91
        if [[ ${4-} == listremotes ]]; then exec "$REAL_RCLONE" "$@"; fi
        case "$*" in
            *" config reconnect "*)
                echo "$4 $5" >> "$HOME/actions"; touch "$HOME/reconnected" ;;
            *" about "*)
                echo "$5" >> "$HOME/checks"
                if [[ $NETWORK == offline ]]; then echo 'dial tcp: network is unreachable' >&2; exit 1; fi
                if [[ $NETWORK == expired && $5 == gdrive_ho27: && ! -e $HOME/reconnected ]]; then
                    echo 'invalid_grant' >&2; exit 1
                fi ;;
            *" config") printf '%s' "$DUMMY" > "$2" ;;
            *) exit 92 ;;
        esac ;;
    id)
        case "$1" in
            -un) echo testuser ;;
            -gn) echo storagegroup ;;
            *) exit 97 ;;
        esac ;;
    sudo)
        [[ $6 == testuser && $8 == storagegroup ]] || exit 98
        [[ $1 == install && ${!#} == "$HOME"/mounts/* ]] || exit 93
        mkdir -m 700 -- "${!#}"; echo "create ${!#}" >> "$HOME/actions" ;;
    loginctl)
        [[ $2 == testuser ]] || exit 99
        if [[ $1 == show-user ]]; then echo "$LINGER"; else echo "$*" >> "$HOME/actions"; fi ;;
    systemctl)
        unit=${!#}
        case "$2" in
            show) ;;
            is-active|is-enabled)
                if [[ -f $HOME/$unit ]]; then echo active; else echo inactive; exit 3; fi ;;
            daemon-reload) echo reload >> "$HOME/actions" ;;
            enable) echo "enable $unit" >> "$HOME/actions"; touch "$HOME/$unit" ;;
            *) exit 94 ;;
        esac ;;
    findmnt)
        name=${!#}; name=${name##*/}
        if [[ $FOREIGN == "$name" ]]; then echo 'ext4 /dev/fake'; exit 0; fi
        [[ -e $HOME/rclone-${name//_/-}.service ]] || exit 1
        echo "fuse.rclone $name{dummy}:" ;;
    mountpoint) exit 1 ;;
    fusermount3) exit 95 ;;
esac
"""


def test(base):
    home = base / "Accounts with spaces" / "testuser"
    repo = home / ".matrix"
    scripts = repo / SCRIPTS
    units = home / ".config/systemd/user"
    config = home / ".config/rclone/rclone.conf"
    storage = home / "Downloads/Private backups"
    run_dir = home / "run"
    binaries = base / "bin"
    for directory in (scripts / "installers", repo / ".git", config.parent, storage,
                      units / "rclone-.service.d", binaries, run_dir, home / "mounts"):
        directory.mkdir(parents=True, exist_ok=True)
    for path in (ROOT / SCRIPTS).glob("matrix-*rclone*"):
        shutil.copy2(path, scripts)
    module = Path("installers/17-rclone-setup.sh")
    shutil.copy2(ROOT / SCRIPTS / module, scripts / module)
    shutil.copy2(ROOT / SCRIPTS / "matrix-unit-alert", scripts)
    setup = scripts / "matrix-setup-rclone.sh"
    assert "mount_root=/home\n" in setup.read_text()
    setup.write_text(setup.read_text().replace("mount_root=/home\n", 'mount_root="$HOME/mounts"\n'))
    shutil.copytree(ROOT / UNITS, repo / UNITS)
    # Exercise the same Stow folding choices as the bootstrap, only in the fixture.
    for args in (["matrix"], ["--no-folding", "systemd"]):
        subprocess.run(["stow", "--target", home, *args], cwd=repo / "dotfiles",
                       env={"HOME": str(home), "PATH": "/usr/bin:/bin"}, check=True)
    assert (units / "rclone-mega.service").is_symlink()
    assert not (units / "rclone-.service.d").is_symlink()
    scripts = home / ".config/matrix/scripts"
    for name in ("id", "rclone", "sudo", "gum", "systemctl", "loginctl", "mountpoint",
                 "findmnt", "fusermount3"):
        exe = binaries / name
        exe.write_text(MOCK)
        exe.chmod(0o755)
    actions = home / "actions"
    env = dict(HOME=str(home), PATH=f"{binaries}:/usr/bin:/bin", XDG_RUNTIME_DIR=str(run_dir),
               REAL_RCLONE=shutil.which("rclone"), DUMMY=DUMMY, PICK="", NETWORK="ok", CHOICE="",
               CONFIRM="no", LINGER="no", LC_ALL="C")

    def invoke(action, *args, ok=True, password=PASSPHRASE, **overrides):
        path = scripts / (module if action == "menu" else "matrix-rclone-" + action)
        child = pexpect.spawn("/usr/bin/bash", [str(path), *map(str, args)], cwd=repo, env={**env, "FOREIGN": "", **overrides},
                              encoding="utf-8", timeout=20)
        output = ""
        while True:
            index = child.expect([r"(?i)(?:enter|confirm) passphrase[^\r\n]*: ", pexpect.EOF])
            output += child.before
            if index == 1:
                break
            if password is None:
                child.sendcontrol("c")
            else:
                child.sendline(password)
        child.close()
        assert PASSPHRASE not in output and DUMMY not in output
        assert (child.exitstatus == 0) == ok, (action, output)
        assert not list(run_dir.iterdir())
        assert not list(config.parent.glob(".matrix-restore-*"))
        return output

    config.write_text(DUMMY)
    config.chmod(0o600)
    invoke("backup", PICK=str(storage), CHOICE="Browse for a destination folder")
    backup = next(storage.rglob("*.age"))
    original = backup.read_bytes()
    assert b"[gdrive]" not in original
    invoke("backup", config, storage)
    assert len(list(storage.rglob("*.age"))) == 2 and backup.read_bytes() == original
    # From inside a checkout, the default and the explicit source both save outside Git.
    for args in [(), (config,)]:
        assert "Verified backup:" in invoke("backup", *args)
    assert len(list((home / "Downloads").glob("rclone-backup-*/rclone.conf.age"))) == 2
    invoke("backup", storage, ok=False)
    invoke("backup", config, repo, ok=False)
    linked = home / "linked"
    linked.symlink_to(repo)
    invoke("backup", PICK=str(linked), CHOICE="Browse for a destination folder", ok=False)
    assert not list(repo.rglob("*.age"))
    invoke("restore", PICK=str(backup))
    invoke("health", RCLONE_CONFIG="/dev/null", ok=False)
    assert config.read_text() == DUMMY and not actions.exists()
    config.unlink()
    invoke("restore")
    invoke("restore", PICK=str(backup), password=None, ok=False)
    invoke("restore", PICK=str(backup), password=secrets.token_urlsafe(), ok=False)
    corrupt = storage / "corrupt.age"
    corrupt.write_bytes(original[:-5])
    invoke("restore", PICK=str(corrupt), ok=False)
    config.symlink_to(repo / "bad")
    invoke("restore", PICK=str(backup), ok=False)
    config.unlink()
    assert "offline" in invoke("restore", PICK=str(backup), NETWORK="offline", ok=False)
    assert not config.exists() and not actions.exists()
    print("PASS  real age round trip, unique backups, cancellation, bad input, offline and symlinks")

    for bad in (DUMMY.split("[mega]")[0], DUMMY.replace("type = mega", "type = local")):
        config.write_text(bad)
        assert "mega" in invoke("health", ok=False)
        config.unlink()
    mount = home / "mounts/mega"
    mount.mkdir()
    local = mount / "local"
    local.touch()
    invoke("restore", PICK=str(backup), ok=False)
    assert local.exists()
    local.unlink()
    invoke("restore", PICK=str(backup), FOREIGN="gdrive", ok=False)
    stowed = units / "rclone-mega.service"
    original_target = stowed.readlink()
    stowed.unlink()
    stowed.write_text("unmanaged unit")
    assert "conflicting Stow" in invoke("restore", PICK=str(backup), ok=False)
    assert stowed.read_text() == "unmanaged unit"
    stowed.unlink()
    stowed.symlink_to(original_target)
    assert not config.exists() and not actions.exists()
    print("PASS  missing and mistyped remotes, non-empty and unrelated mount targets")

    result = invoke("restore", PICK=str(backup), NETWORK="expired", CONFIRM="yes")
    assert result.count("mounted") == 3 and config.read_text() == DUMMY
    assert config.stat().st_mode & 0o777 == 0o600 and config.parent.stat().st_mode & 0o777 == 0o700
    before = actions.read_text()
    assert before.count("reconnect") == 1 and "reconnect gdrive_ho27:" in before
    assert before.count("enable rclone-") == 3 and "enable-linger" not in before
    assert "At user login" in (home / "defaults").read_text()
    invoke("health")
    invoke("restore", CONFIRM="yes", LINGER="yes")
    assert "Keep current service settings" in (home / "defaults").read_text()
    assert actions.read_text() == before
    invoke("restore", CONFIRM="yes", CHOICE="Enable missing mounts")
    assert actions.read_text() == before + "reload\n"
    assert config.read_text() == DUMMY
    print("PASS  fresh login setup, targeted reconnect, safe rerun, active mounts and health")

    # An existing account problem must not reconfigure any service or credential.
    (home / "reconnected").unlink()
    invoke("restore", CONFIRM="yes", NETWORK="expired", ok=False)
    assert actions.read_text() == before + "reload\n"
    assert config.read_text() == DUMMY

    for marker in home.glob("rclone-*.service"):
        marker.unlink()
    config.unlink()
    config.parent.rmdir()
    invoke("restore", PICK=str(backup), CHOICE="Leave services disabled")
    assert config.read_text() == DUMMY and actions.read_text() == before + "reload\n"
    config.unlink()
    invoke("restore", PICK=str(backup), CHOICE="At system boot (enable lingering)")
    assert "enable-linger" in actions.read_text()
    invoke("menu", CHOICE="Check account health")
    config.unlink()
    invoke("menu", CHOICE="Configure accounts manually")
    assert config.read_text() == DUMMY
    print("PASS  disabled and boot modes, extras entry point")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="matrix-rclone-test-") as tmp:
        test(Path(tmp))
