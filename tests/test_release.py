"""ha-deploy's release mode: deploy/app.toml, deploy/release-build.sh, the tracked init script, and the COMMIT
the installer carries. deploy/rehearse.sh (the CI `release` job) runs the real deployer; these are the parts
that can be checked without one."""
import base64
import io
import os
import re
import shutil
import subprocess
import tarfile
import tomllib

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = {"app.py", "backfill_uids.py", "backfill_thumbs.py", "backup.py", "templates", "static"}

pytestmark = pytest.mark.skipif(not all(shutil.which(t) for t in ("sh", "tar", "base64", "python3", "git")),
                                reason="needs sh, tar, base64, python3 and git")


def read(rel):
    with open(os.path.join(ROOT, rel)) as f:
        return f.read()


def manifest():
    with open(os.path.join(ROOT, "deploy", "app.toml"), "rb") as f:
        return tomllib.load(f)


def git(cwd, *args):
    """git in a scratch repository, without the machine's own git settings (a global hooks path, signing)."""
    r = subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", *args], cwd=cwd,
                       capture_output=True, text=True,
                       env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def tracked_copy(dst):
    """The files of this checkout (not the ignored ones), as a git repository with one commit."""
    out = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=ROOT,
                         capture_output=True, check=True).stdout
    for rel in filter(None, out.decode().split("\0")):
        if os.path.isfile(os.path.join(ROOT, rel)):
            os.makedirs(os.path.dirname(dst / rel), exist_ok=True)
            shutil.copy2(os.path.join(ROOT, rel), dst / rel)
    git(dst, "init", "-q")
    git(dst, "add", "-A")
    git(dst, "commit", "-q", "-m", "test")
    return git(dst, "rev-parse", "HEAD")


def build_installer(repo, **env):
    r = subprocess.run(["sh", "deploy/build.sh"], cwd=repo, capture_output=True, text=True,
                       env={**os.environ, "OUT": str(repo / "dist" / "setup.sh"), **env})
    assert r.returncode == 0, r.stderr
    text = (repo / "dist" / "setup.sh").read_text()
    tar = tarfile.open(fileobj=io.BytesIO(base64.b64decode(text.partition("\n__PAYLOAD_BELOW__\n")[2])), mode="r:gz")
    return r.stdout, tar


# ------------------------------------------------------------------ the manifest
def test_manifest_names_this_app():
    m = manifest()
    assert m["schema"] == 1
    assert m["service_user"] == "dinnerlog" and "adduser -S -D -H -G dinnerlog" in read("deploy/install-alpine.sh")
    assert m["services"] == ["dinner-log"] and m["init_scripts"] == {"dinner-log": "deploy/dinner-log.initd"}
    assert m["data_dirs"] == ["/var/lib/dinner-log"]
    assert m["build"] == ["sh", "deploy/release-build.sh"]   # deploy/build.sh builds the installer
    assert "cron" not in m and "migrate" not in m           # root-run backup; the schema upgrades at start
    assert set(m) <= {"schema", "service_user", "services", "init_scripts", "apk_packages", "data_dirs",
                      "snapshot_exclude", "build", "health_timeout_s", "ignore_paths"}


def test_manifest_packages_are_the_installers():
    (line,) = re.findall(r"^apk add --no-cache (.+?) >/dev/null$", read("deploy/install-alpine.sh"), re.M)
    assert manifest()["apk_packages"] == line.split()


def test_ignored_paths_exist_and_are_not_what_a_release_is_built_from():
    ignored = manifest()["ignore_paths"]
    assert ignored == sorted(ignored) and all(os.path.exists(os.path.join(ROOT, p)) for p in ignored)
    built_from = APP | {"deploy/app.toml", "deploy/release-build.sh", "deploy/dinner-log.initd",
                        "deploy/install-alpine.sh"}        # the last one holds APP_FILES
    assert not built_from & set(ignored) and "deploy" not in ignored


# ------------------------------------------------------------------ the release build
def test_release_holds_what_the_installer_installs(tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    r = subprocess.run(["sh", os.path.join(ROOT, "deploy", "release-build.sh")], cwd=tmp_path, capture_output=True,
                       text=True, env={"PATH": os.environ["PATH"], "HOME": str(tmp_path), "HADEPLOY_OUT": str(out),
                                       "HADEPLOY_SHA": "0" * 40})
    assert r.returncode == 0, r.stderr
    assert set(os.listdir(out)) == APP                       # no COMMIT, no .ha-deploy: the deployer writes those
    (line,) = re.findall(r'^APP_FILES="(.+)"$', read("deploy/install-alpine.sh"), re.M)
    assert set(line.split()) == APP
    modules = {f for f in os.listdir(ROOT) if f.endswith(".py")}
    assert modules <= set(os.listdir(out))                   # every top-level module, as the installer and Docker
    names = [os.path.join(d, f) for d, _, files in os.walk(out) for f in files]
    assert not any("__pycache__" in n or n.endswith(".pyc") for n in names)
    assert not any(os.path.islink(n) for n in names)
    for rel in ("app.py", "templates/base.html", "static/sw.js"):
        assert (out / rel).read_bytes() == open(os.path.join(ROOT, rel), "rb").read()


def test_release_build_needs_an_output_directory(tmp_path):
    r = subprocess.run(["sh", os.path.join(ROOT, "deploy", "release-build.sh")], capture_output=True, text=True,
                       env={"PATH": os.environ["PATH"]})
    assert r.returncode != 0 and "HADEPLOY_OUT" in r.stderr


def test_release_build_fails_without_the_installers_list(tmp_path):
    repo = tmp_path / "repo"
    repo.mkdir()
    tracked_copy(repo)
    script = repo / "deploy" / "install-alpine.sh"
    script.write_text(script.read_text().replace('APP_FILES="', 'APP_FILES_RENAMED="'))
    out = tmp_path / "out"
    out.mkdir()
    r = subprocess.run(["sh", "deploy/release-build.sh"], cwd=repo, capture_output=True, text=True,
                       env={"PATH": os.environ["PATH"], "HADEPLOY_OUT": str(out)})
    assert r.returncode != 0 and "APP_FILES" in r.stderr and os.listdir(out) == []


# ------------------------------------------------------------------ the init script
def test_init_script_keeps_the_installers_settings_and_follows_current():
    init = read("deploy/dinner-log.initd")
    assert init.startswith("#!/sbin/openrc-run\n")
    for line in ('command="/usr/bin/gunicorn"', 'command_user="dinnerlog:dinnerlog"', "command_background=true",
                 'pidfile="/run/dinner-log.pid"', 'output_log="/var/log/dinner-log.log"',
                 'error_log="/var/log/dinner-log.log"', "    need net",
                 "    checkpath -f -o dinnerlog:dinnerlog /var/log/dinner-log.log",
                 'command_args="-b ${DINNER_BIND:-0.0.0.0}:${DINNER_PORT:-8000} -w 1 --threads 4 '
                 '--chdir ${dinner_log_dir} app:app"'):
        assert line in init.split("\n"), line
    assert re.search(r"if \[ -e /opt/dinner-log/current \]; then\n\s+dinner_log_dir=/opt/dinner-log/current\n"
                     r"else\n\s+dinner_log_dir=/opt/dinner-log\nfi\n", init)


def test_installer_installs_the_tracked_init_script_and_writes_none_of_its_own():
    script = read("deploy/install-alpine.sh")
    assert 'install -m 755 "$SRC/deploy/dinner-log.initd" /etc/init.d/dinner-log' in script
    assert "openrc-run" not in script and "> /etc/init.d" not in script


# ------------------------------------------------------------------ COMMIT in the installer
def test_installer_from_a_clean_checkout_carries_commit_and_the_init_script(tmp_path):
    sha = tracked_copy(tmp_path)
    out, tar = build_installer(tmp_path)
    assert tar.extractfile("dinner-log/COMMIT").read().decode() == f"{sha}\nSDNick484/dinner-log\n"
    assert "no COMMIT" not in out
    init = tar.extractfile("dinner-log/deploy/dinner-log.initd").read().decode()
    assert init == read("deploy/dinner-log.initd")
    _, tar = build_installer(tmp_path, DINNER_LOG_REPO="example/fork")       # dist/ is ignored: still clean
    assert tar.extractfile("dinner-log/COMMIT").read().decode() == f"{sha}\nexample/fork\n"


@pytest.mark.parametrize("change", ["edit", "untracked", "no git"])
def test_installer_from_anything_else_carries_no_commit(tmp_path, change):
    tracked_copy(tmp_path)
    if change == "edit":
        with open(tmp_path / "app.py", "a") as f:
            f.write("# a local change\n")
    elif change == "untracked":
        (tmp_path / "notes.txt").write_text("not committed\n")
    else:
        shutil.rmtree(tmp_path / ".git")
    out, tar = build_installer(tmp_path)
    assert "dinner-log/COMMIT" not in tar.getnames()
    assert "no COMMIT" in out
