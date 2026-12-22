{ pkgs, runtime }:
{
  provider-acme-process-tests = import ./acme-deployment.nix { inherit pkgs runtime; };
  endpoint-runtime-cli = pkgs.runCommand "endpoint-runtime-cli" {
    nativeBuildInputs = [ runtime pkgs.python3 ];
  } ''
    if hostenv-system endpoint prepare /nonexistent-manifest.json >out.log 2>&1; then
      echo "Endpoint runtime unexpectedly accepted missing manifest" >&2
      exit 1
    fi
    grep -q "Cannot export endpoint" out.log

    write_manifest() {
      cat > manifest.json <<EOF
    {"owner":"$1","runtime_dir":"$2","socket":"$3","descriptor":"$4","port":$5}
    EOF
    }

    expect_rejected() {
      if hostenv-system endpoint prepare manifest.json >out.log 2>&1; then
        echo "Endpoint runtime unexpectedly accepted a manifest: $1" >&2
        exit 1
      fi
      if ! grep -Fq 'invalid endpoint manifest:' out.log ||
         ! grep -Fq "$1" out.log; then
        cat out.log >&2
        exit 1
      fi
    }

    mkdir -m 0700 "$TMPDIR/runtime"
    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime/fixture/api.sock" hostenv-api 3001
    hostenv-system endpoint prepare manifest.json
    test -d "$TMPDIR/runtime/fixture"
    test ! -e "$TMPDIR/runtime/fixture/api.sock"
    mkdir -m 0700 "$TMPDIR/_runtime"
    write_manifest fixture.service "$TMPDIR/_runtime" "$TMPDIR/_runtime/fixture/api.sock" hostenv-api 3001
    hostenv-system endpoint prepare manifest.json
    test -d "$TMPDIR/_runtime/fixture"

    # The preflight must refuse occupied paths, including dangling symlinks.
    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime/fixture/api.sock" hostenv-api 3001
    expect_occupied() {
      if hostenv-system endpoint prepare manifest.json >out.log 2>&1; then
        echo "Endpoint runtime accepted an occupied socket path" >&2
        exit 1
      fi
      grep -Fq 'refusing to replace existing object' out.log || {
        cat out.log >&2
        exit 1
      }
    }
    printf 'preserved' > "$TMPDIR/runtime/fixture/api.sock"
    expect_occupied
    test "$(cat "$TMPDIR/runtime/fixture/api.sock")" = preserved
    rm "$TMPDIR/runtime/fixture/api.sock"
    ln -s "$TMPDIR/missing" "$TMPDIR/runtime/fixture/api.sock"
    expect_occupied
    test -L "$TMPDIR/runtime/fixture/api.sock"
    rm "$TMPDIR/runtime/fixture/api.sock"

    # Preserve both abandoned sockets and sockets which are bound
    # but have not yet begun listening. ECONNREFUSED cannot
    # distinguish these cases, so neither can safely be removed.
    python3 - <<'PY'
    import os
    import socket
    import subprocess
    path = os.environ["TMPDIR"] + "/runtime/fixture/api.sock"

    def rejected():
        result = subprocess.run(
            ["hostenv-system", "endpoint", "prepare", "manifest.json"],
            capture_output=True, text=True,
        )
        assert result.returncode != 0, result
        assert "refusing to replace existing object" in result.stderr, result.stderr
        assert os.path.exists(path)

    # This application owns the socket, but has not called listen().
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    rejected()
    listener.listen()
    rejected()
    listener.close()

    # A stopped listener also leaves a pathname behind.
    rejected()
    os.unlink(path)
    PY

    # A symlinked parent must not redirect preparation elsewhere.
    rmdir "$TMPDIR/runtime/fixture"
    mkdir -m 0700 "$TMPDIR/elsewhere"
    ln -s "$TMPDIR/elsewhere" "$TMPDIR/runtime/fixture"
    if hostenv-system endpoint prepare manifest.json >out.log 2>&1; then
      echo "Endpoint runtime followed a symlinked parent" >&2
      exit 1
    fi
    test ! -e "$TMPDIR/elsewhere/api.sock"
    rm "$TMPDIR/runtime/fixture"

    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime" hostenv-api 3001
    expect_rejected "the export must be inside the environment's runtime directory"
    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime-other/fixture/api.sock" hostenv-api 3001
    expect_rejected "the export must be inside the environment's runtime directory"
    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime/../escape.sock" hostenv-api 3001
    expect_rejected "socket and runtime paths must be absolute, normalised and contain no NUL bytes"
    long_segment=$(printf '%0108d' 0 | tr 0 a)
    write_manifest fixture.service "$TMPDIR/runtime" "$TMPDIR/runtime/$long_segment.sock" hostenv-api 3001
    expect_rejected "the Unix socket path must be at most 107 bytes"

    # Aeson remains responsible for decoding manifest field types.
    sed 's/"port":3001/"port":"not-a-port"/' manifest.json > invalid.json
    if hostenv-system endpoint prepare invalid.json >out.log 2>&1; then
      echo "Endpoint runtime accepted a malformed manifest" >&2
      exit 1
    fi
    grep -Fq 'invalid endpoint manifest:' out.log

    touch "$out"
  '';
}
