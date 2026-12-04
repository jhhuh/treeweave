"""Test Git recipes over HTTP. Pass --with-nix to replay a lock in a fresh Nix store."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import io
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import tarfile
from tempfile import TemporaryDirectory
import time
import urllib.error
import urllib.request


def run(*args, **opts):
    return sp.check_output(list(map(str, args)), text=True, **opts).strip()


def create_repo(repo):
    repo.mkdir()
    def git(*args):
        return run("git", "-C", repo, *args)
    def commit(name, value):
        (repo / name).write_text(value)
        git("add", ".")
        git("commit", "-qm", name)
        return git("rev-parse", "HEAD")

    git("init", "-q", "-b", "upstream")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.org")
    (repo / "flake.nix").write_text('{ outputs = { self }: { answer = builtins.readFile ./payload; }; }')
    (repo / ".gitattributes").write_text('preserve export-ignore\nsubst export-subst\ncrlf text eol=crlf\nident ident\n')
    (repo / "crlf").write_bytes(b"LF\n")
    (repo / "ident").write_bytes(b"$Id$\n")
    (repo / "preserve").write_text("tracked")
    (repo / "subst").write_text("$Format:%H$")
    (repo / "link").symlink_to("payload")
    (repo / "tool").write_text("fixture")
    (repo / "tool").chmod(0o755)
    root = commit("payload", "old")
    git("switch", "-qc", "channel")
    channel = commit("channel-only", "yes")
    git("branch", "release/testing")
    git("tag", "-a", "v1.0", "-m", "fixture")
    git("switch", "-q", "upstream")
    fork = commit("upstream-only", "do not import")
    git("switch", "-qc", "topic")
    first = commit("topic-file", "first")
    tip = commit("topic-file", "second")
    git("switch", "-q", "upstream")
    commit("upstream-later", "also exclude")
    git("merge", "-q", "--no-ff", "topic", "-m", "preview")
    merge = git("rev-parse", "HEAD")
    git("update-ref", "refs/pull/7/merge", merge)
    git("switch", "-q", "channel")
    return git, commit, root, channel, fork, first, tip, merge


def fetch(url, method="GET", headers=None):
    request = urllib.request.Request(url, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(request, timeout=30) as r:
            return r.status, r.headers, r.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers, err.read()


@contextmanager
def daemon(executable, repo, cache, port):
    proc = sp.Popen([executable, "--port", str(port), "--cache", cache,
                     "--repo", f"fixture={repo}", "--repo", f"donor={repo.parent / 'fork'}"])
    base = f"http://127.0.0.1:{port}"
    try:
        for _ in range(100):
            if proc.poll() is not None:
                raise RuntimeError(f"daemon exited with status {proc.returncode}")
            try:
                if fetch(base + "/health")[0] == 200:
                    break
            except OSError:
                pass
            time.sleep(0.05)
        else:
            raise RuntimeError("daemon did not start")
        yield base
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def ok(url):
    code, headers, body = fetch(url)
    assert code == 200, (url, code, body[:1000])
    return headers, body


def tar_contents(data):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        return {item.name: tar.extractfile(item).read() if item.isfile() else item
                for item in tar.getmembers()}


def immutable(headers):
    link = headers["Link"]
    assert link.endswith('>; rel="immutable"'), link
    return link[1:link.index(">")]


def wire_checks(base, port, url, pinned):
    """Headers and guard responses that must survive changes to the router."""
    key = pinned.split("/")[-2]
    immutable_cache = "public, max-age=31536000, immutable"
    files = {
        url: ("application/gzip", "no-cache"),
        url.replace("source.tar.gz", "recipe.json"): ("application/json", "no-cache"),
        pinned: ("application/gzip", immutable_cache),
        pinned.replace("source.tar.gz", "recipe.json"): ("application/json", immutable_cache),
    }
    for u, (mime, cache) in files.items():
        code, headers, body = fetch(u)
        assert code == 200, (u, code, body[:200])
        assert headers["Content-Type"] == mime, (u, headers["Content-Type"])
        assert headers["Cache-Control"] == cache, (u, headers["Cache-Control"])
        assert headers["Content-Length"] == str(len(body)), (u, headers["Content-Length"])
        expected_link = (f'<http://127.0.0.1:{port}/v1/snapshots/{key}/source.tar.gz>; rel="immutable"'
                         if u == url else None)
        assert headers["Link"] == expected_link, (u, headers["Link"])
    for u, status in [(base + "/v1/repo/fixture/base/channel/bad/recipe.json", 400),
                      (base + "/v1/repo/missing/base/channel/recipe.json", 404),
                      (base + "/v1/snapshots/" + "0" * 64 + "/recipe.json", 404)]:
        code, headers, body = fetch(u)
        assert code == status, (u, code, body)
        assert headers["Content-Type"] == "text/plain; charset=utf-8", (u, headers["Content-Type"])
        assert headers["Cache-Control"] == "no-store", (u, headers["Cache-Control"])
        assert body.endswith(b"\n"), (u, body)
    assert fetch(url, headers={"Host": "example.org"})[0] == 400
    assert fetch(url, headers={"Origin": "http://example.org"})[0] == 403
    assert fetch(url, headers={"Sec-Fetch-Site": "cross-site"})[0] == 403
    code, headers, body = fetch(url, "POST")
    assert (code, headers["Allow"], body) == (405, "GET, HEAD", b""), (code, dict(headers), body)
    for u in [base + "/foo", base + "/v1/repo/fixture/base/channel"]:
        code, headers, body = fetch(u)
        assert code == 404 and headers["Content-Type"] == "text/plain; charset=utf-8", (u, code, body)
        assert b"/docs" in body, body
    code, headers, page = fetch(base + "/docs")
    assert code == 200 and headers["Content-Type"] == "text/html;charset=utf-8", (code, dict(headers))
    page = page.decode()
    for needle in ["/health", "/v1/snapshots/", "/v1/SOURCE/base/REV", "source.tar.gz", "recipe.json",
                   "pick/REV", "delta/OLD/TIP", "rebase/OLD/TIP", "pr-delta/N", "from/SOURCE/OP",
                   "no-cache", "public, max-age=31536000, immutable", "Content-Length"]:
        assert needle in page, needle


def nix(args, store, cache, **opts):
    env = dict(os.environ, XDG_CACHE_HOME=str(cache), NIX_REMOTE=f"local?root={store}")
    return run("nix", "--extra-experimental-features", "nix-command flakes", *args, env=env, **opts)


def check(tmp, with_nix, executable):
    repo, cache = tmp / "origin", tmp / "cache"
    git, commit, root, channel, fork, first, tip, merge = create_repo(repo)
    donor = tmp / "fork"
    run("git", "clone", "-q", repo, donor)
    run("git", "-C", donor, "config", "user.name", "Fixture")
    run("git", "-C", donor, "config", "user.email", "fixture@example.org")
    (donor / "donor-only").write_text("from another fork")
    run("git", "-C", donor, "add", "donor-only")
    run("git", "-C", donor, "commit", "-qm", "donor-only")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    consumer = tmp / "consumer"
    consumer.mkdir()
    with daemon(executable, repo, cache, port) as base:
        recipe = base + "/v1/repo/fixture/base/channel"
        replay = recipe + "/rebase/" + fork + "/" + tip
        url = replay + "/source.tar.gz"

        # The first four clients must agree, even when none of the Git objects are cached.
        with ThreadPoolExecutor(4) as pool:
            replies = list(pool.map(ok, [url] * 4))
        pinned = immutable(replies[0][0])
        archive = replies[0][1]
        assert all((immutable(h), b) == (pinned, archive) for h, b in replies)
        files = tar_contents(archive)
        assert files["source/topic-file"] == b"second" and files["source/payload"] == b"old"
        assert files["source/channel-only"] == b"yes" and "source/upstream-only" not in files
        assert files["source/preserve"] == b"tracked" and files["source/subst"] == b"$Format:%H$"
        assert files["source/crlf"] == b"LF\n" and files["source/ident"] == b"$Id$\n"
        assert files["source/link"].issym() and files["source/tool"] == b"fixture"
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as tar:
            assert tar.getmember("source/tool").mode & 0o111
        manifest = json.loads(ok(replay + "/recipe.json")[1])
        assert manifest["plan"]["base"] == channel
        changes = manifest["plan"]["steps"][0]["changes"]
        assert changes == [{"from": fork, "to": first}, {"from": first, "to": tip}]
        assert json.loads(ok(pinned.replace("source.tar.gz", "recipe.json"))[1]) == manifest
        assert fetch(url, "HEAD")[2] == b""
        wire_checks(base, port, url, pinned)
        for ops in [f"pick/{first}/pick/{tip}", f"delta/{fork}/{tip}", "pr-delta/7"]:
            doc = json.loads(ok(f"{recipe}/{ops}/recipe.json")[1])
            assert doc["tree"] == manifest["tree"], (ops, doc)
        cross = recipe + "/from/repo/donor/pick/channel/pick/" + first + "/source.tar.gz"
        cross_files = tar_contents(ok(cross)[1])
        assert cross_files["source/donor-only"] == b"from another fork"
        assert cross_files["source/topic-file"] == b"first"
        cross_rebase = recipe + "/from/repo/donor/rebase/" + channel + "/channel/source.tar.gz"
        assert tar_contents(ok(cross_rebase)[1])["source/donor-only"] == b"from another fork"
        # Git in a separate worktree supplies the expected tree ID.
        git("switch", "--detach", "-q", channel)
        git("cherry-pick", first, tip)
        assert git("rev-parse", "HEAD^{tree}") == manifest["tree"]
        git("switch", "-q", "channel")
        bad, _, detail = fetch(f"{recipe}/pick/{tip}/pick/{first}/source.tar.gz")
        assert bad == 409 and b"step 1" in detail and b"topic-file" in detail, detail
        assert fetch(f"{recipe}/rebase/{root}/{merge}/recipe.json")[0] == 422
        assert fetch(f"{recipe}/pick/{merge}/recipe.json")[0] == 422
        assert fetch(recipe + "/pick/unknown/recipe.json")[0] == 502
        assert fetch(recipe + "/bad/recipe.json")[0] == 400
        assert fetch(base + "/v1/repo/fixture/base/release~testing/recipe.json")[0] == 200
        tag_doc = json.loads(ok(base + "/v1/repo/fixture/base/tag:v1.0/recipe.json")[1])
        assert tag_doc["plan"]["base"] == channel
        if with_nix:
            (consumer / "flake.nix").write_text(
                '{ inputs.chosen.url = "' + url + '"; outputs = { self, chosen }: { inherit (chosen) answer; }; }')
            nix(["flake", "lock", f"path:{consumer}"], tmp/"store-a", tmp/"cache-a")
            lock = json.loads((consumer/"flake.lock").read_text())["nodes"]["chosen"]
            assert lock["original"]["url"] == url and lock["locked"]["url"] == pinned, lock
            assert lock["locked"]["narHash"].startswith("sha256-"), lock
            old_lock = (consumer / "flake.lock").read_bytes()
        # A force-push can introduce a conflict. Keep the old snapshot through that update.
        git("reset", "--hard", root)
        commit("topic-file", "conflicting addition")
        assert fetch(url)[0] == 409
        if with_nix:
            try:
                nix(["flake", "update", "--refresh", "--flake", f"path:{consumer}", "chosen"],
                    tmp/"store-a", tmp/"cache-a", stderr=sp.STDOUT)
            except sp.CalledProcessError as err:
                assert "409" in err.output, err.output
            else:
                raise AssertionError("conflicting update unexpectedly succeeded")
            assert (consumer / "flake.lock").read_bytes() == old_lock
        git("reset", "--hard", root)
        commit("payload", "new")
        new_headers, new_body = ok(url)
        assert immutable(new_headers) != pinned and tar_contents(new_body)["source/payload"] == b"new"
        if with_nix:
            nix(["flake", "update", "--refresh", "--flake", f"path:{consumer}", "chosen"],
                tmp/"store-a", tmp/"cache-a")
            changed = json.loads((consumer/"flake.lock").read_text())["nodes"]["chosen"]["locked"]
            assert changed["url"] == immutable(new_headers)
            (consumer/"flake.lock").write_bytes(old_lock)
    repo.rename(tmp / "origin-removed")
    with daemon(executable, repo, cache, port):
        assert ok(pinned)[1] == archive
        if with_nix:
            # A fresh client must fetch the pinned result after the upstream disappears.
            result = nix(["eval", "--raw", "--no-update-lock-file", f"path:{consumer}#answer"],
                         tmp/"store-b", tmp/"cache-b")
            assert result == "old", result
    print("Passed composition, Git tree, conflict, concurrency, moving-ref and restart checks."
          + (" Passed cold Nix lock replay." if with_nix else ""), flush=True)


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("--with-nix", action="store_true")
    cli.add_argument("--executable", default="treeweave")
    args = cli.parse_args()
    with TemporaryDirectory() as tmp:
        check(Path(tmp), args.with_nix, args.executable)
