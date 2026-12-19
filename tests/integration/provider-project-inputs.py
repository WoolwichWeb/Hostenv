"""Check discovery and credential-free Tack evaluation of two shop revisions."""

import json
import os
import shutil
import ssl
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit


def run(*args):
    return subprocess.check_output(args, text=True).strip()


# The GitLab archive fetcher requires port 443. Terminate HTTPS here through
# a local CONNECT proxy so the test needs neither DNS nor a privileged port.
archives = {}
requests = []


class GitLab(BaseHTTPRequestHandler):
    def do_CONNECT(self):
        assert self.path == "forge.example.test:443", self.path
        self.send_response(200)
        self.end_headers()
        self.connection = tls.wrap_socket(self.connection, server_side=True)
        self.rfile = self.connection.makefile("rb")
        self.wfile = self.connection.makefile("wb")
        self.handle_one_request()

    def do_GET(self):
        url = urlsplit(self.path)
        project = unquote(url.path).split("/projects/")[1].split("/repository/")[0]
        key = (project, parse_qs(url.query)["sha"][0])
        requests.append(key)
        if self.headers.get("Authorization") != "Bearer fixture" or key not in archives:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Length", str(len(archives[key])))
        self.end_headers()
        self.wfile.write(archives[key])
        self.wfile.flush()


run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-quiet",
    "-keyout", "key", "-out", "cert", "-days", "1", "-subj", "/CN=forge.example.test",
    "-addext", "subjectAltName=DNS:forge.example.test")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("cert", "key")
server = ThreadingHTTPServer(("127.0.0.1", 0), GitLab)
threading.Thread(target=server.serve_forever, daemon=True).start()
os.environ["NIX_SSL_CERT_FILE"] = str(Path("cert").resolve())
os.environ["https_proxy"] = f"http://127.0.0.1:{server.server_port}"
# The download command clears the inherited proxy settings.
helper = Path("hostenv-prefetch")
helper.write_text(f"""#!{shutil.which("bash")}
export https_proxy={os.environ["https_proxy"]}
exec {sys.argv[1]} "$@"
""")
helper.chmod(0o755)
os.environ["PATH"] = f"{Path.cwd()}:{os.environ['PATH']}"


def archive(repo, name, rev):
    Path(name).mkdir()
    Path(name, "client-list.json").write_text(json.dumps([name]))
    archives["example/" + repo, rev] = subprocess.check_output(["tar", "czf", "-", name])
    return dict(type="gitlab", owner="example", repo=repo, host="forge.example.test",
                rev=rev, narHash=run("nix", "hash", "path", name))


run("git", "init", "-qb", "main", "shop")
project = Path("shop/.hostenv")
project.mkdir()
(project / "flake.nix").write_text("""{
  inputs.myProjectDep = { url = "gitlab:example/shop-data?host=forge.example.test"; flake = false; };
  outputs = inputs: { clients = builtins.readFile (inputs.myProjectDep + "/client-list.json"); };
}""")
shop = f"git+file://{project.parent.resolve()}?ref=main"
pins = {"shop": "projects", "env-production": "hostenv-environments", "env-test": "hostenv-environments"}
lock = {"$declared": {pin: shop for pin in pins}}
for name, rev in [("production", "a" * 40), ("test", "b" * 40)]:
    data = archive("shop-data", name, rev)
    nodes = {"root": {"inputs": {"myProjectDep": "data"}}, "data": {"locked": data, "flake": False}}
    (project / "flake.lock").write_text(json.dumps(dict(version=7, root="root", nodes=nodes)))
    run("git", "-C", "shop", "add", ".")
    run("git", "-C", "shop", "-c", "user.name=Fixture", "-c", "user.email=shop@example.test",
        "commit", "-qm", f"Read {name} data.")
    commit = run("git", "-C", "shop", "rev-parse", "HEAD")
    source = json.loads(run("nix", "flake", "prefetch", "--json", shop + "&rev=" + commit))
    lock["env-" + name] = dict(source["locked"], narHash=source["hash"])
lock["shop"] = lock["env-production"]
Path("generated").mkdir()
envs = {name: {"providerInput": "shop"} for name in ["production", "test"]}
Path("generated/plan.json").write_text(json.dumps({"environments": envs}))

# A local tree has a Tack lock entry, but no repository to approve or fetch.
Path("vendor").mkdir()
Path("vendor/message").write_text("local")
Path(".tack/pins.toml").write_text('[inputs.infrastructure.vendor]\nurl="path:./vendor"\nflake=false\n')
run("tack", "update")
run("./inputs", "local")
expr = 'builtins.readFile ((import ./.tack).vendor + "/message")'
assert run("nix", "eval", "--raw", "--impure", "--expr", expr) == "local"


def evaluate(*expected):
    expr = "let p = import ./.tack; in [ p.env-production.clients p.env-test.clients ]"
    result = json.loads(run("nix", "eval", "--json", "--impure", "--expr", expr))
    assert [json.loads(value) for value in result] == [[name] for name in expected], result


# Resolve the override while both of the original data revisions are cold.
manifest = "".join(f'[inputs.{group}.{pin}]\nurl="{shop}"\ndir=".hostenv"\n' for pin, group in pins.items())
replacement = "gitlab:example/replacement?host=forge.example.test"
Path(".tack/pins.toml").write_text(manifest.replace('dir=".hostenv"', 'dir=".hostenv"\nfollows.myProjectDep="replacement"')
                                   + f'[inputs.replacement]\nurl="{replacement}"\nflake=false\n')
lock["replacement"] = archive("replacement", "replacement", "c" * 40)
lock["$declared"]["replacement"] = replacement
Path(".tack/pins.lock.json").write_text(json.dumps(lock))
run("./inputs", "override")
evaluate("replacement", "replacement")
assert requests == [("example/replacement", "c" * 40)], requests

# A followed flake brings its own lock. The project must approve the
# library's data repository even when the library itself is public.
run("git", "init", "-qb", "main", "library")
library = Path("library")
(library / "flake.nix").write_text("""{
  inputs.data = { url = "gitlab:example/shop-data?host=forge.example.test"; flake = false; };
  outputs = { data, ... }: { clients = builtins.readFile (data + "/client-list.json"); };
}""")
data = archive("shop-data", "shared", "d" * 40)
nodes = {"root": {"inputs": {"data": "data"}}, "data": {"locked": data, "flake": False}}
(library / "flake.lock").write_text(json.dumps(dict(version=7, root="root", nodes=nodes)))
run("git", "-C", "library", "add", ".")
run("git", "-C", "library", "-c", "user.name=Fixture", "-c", "user.email=shop@example.test",
    "commit", "-qm", "Use a private input in the library.")
library_url = f"git+file://{library.resolve()}?ref=main"
source = json.loads(run("nix", "flake", "prefetch", "--json", library_url))
lock["replacement"] = dict(source["locked"], narHash=source["hash"])
lock["$declared"]["replacement"] = library_url
Path(".tack/pins.lock.json").write_text(json.dumps(lock))
omitted = manifest.replace('dir=".hostenv"', 'dir=".hostenv"\nomit_inputs=["myProjectDep"]')
Path(".tack/pins.toml").write_text(omitted + f'[inputs.provider.replacement]\nurl="{library_url}"\n')
requests.clear()
run("./inputs", "provider")
expr = "let p = import ./.tack; in p.shop.inputs.myProjectDep == null"
assert run("nix", "eval", "--json", "--impure", "--expr", expr) == "true"
assert not requests, requests
Path(".tack/pins.toml").write_text(manifest.replace('dir=".hostenv"', 'dir=".hostenv"\nfollows.myProjectDep="replacement"')
                                   + f'[inputs.replacement]\nurl="{library_url}"\n')
requests.clear()
run("./inputs", "inspect")
assert not requests, requests
run("./inputs", "library")
assert requests == [("example/shop-data", "d" * 40)], requests
expr = "let p = import ./.tack; in p.shop.inputs.myProjectDep.clients"
assert json.loads(run("nix", "eval", "--raw", "--impure", "--expr", expr)) == ["shared"]

requests.clear()
del lock["replacement"], lock["$declared"]["replacement"]
Path(".tack/pins.toml").write_text('[omit_inputs]\nnames=["flake:*"]\n' +
                                   manifest.replace('dir=".hostenv"', 'dir=".hostenv"\nkeep_inputs=["myProjectDep"]'))
Path(".tack/pins.lock.json").write_text(json.dumps(lock))
run("./inputs", "inspect")
assert not requests, requests
for cache in ["cold", "warm"]:
    run("./inputs", cache)
    evaluate("production", "test")
    assert set(requests) == {("example/shop-data", c * 40) for c in "ab"}, requests
server.shutdown()
