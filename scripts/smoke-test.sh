#!/bin/zsh
set -euo pipefail
setopt NO_BG_NICE

app_path="${1:-dist/LocalShare.app}"
binary="$app_path/Contents/MacOS/LocalShare"
test_dir="$(mktemp -d)"
fixture_dir="$test_dir/root"
serve_log="$test_dir/serve.log"
serve_err="$test_dir/serve.err"
server_pid=""

cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$test_dir"
}
trap cleanup EXIT

mkdir -p "$fixture_dir/escape" "$fixture_dir/listing"
print -r -- '<!doctype html><title>LocalShare smoke test</title><h1>LOCALSHARE_OK</h1>' > "$fixture_dir/index.html"
print -r -- 'LOCALSHARE_HIDDEN_SENTINEL' > "$fixture_dir/.env"
print -r -- 'LOCALSHARE_NESTED_HIDDEN_SENTINEL' > "$fixture_dir/listing/.secret"
print -r -- 'visible' > "$fixture_dir/listing/visible.txt"
print -r -- 'LOCALSHARE_OUTSIDE_ROOT_SENTINEL' > "$test_dir/outside-secret.txt"
ln -s "$test_dir/outside-secret.txt" "$fixture_dir/escape/index.html"
ln -s "$test_dir/outside-secret.txt" "$fixture_dir/outside-link.txt"
/bin/dd if=/dev/zero of="$fixture_dir/large.bin" bs=1024 count=700 2>/dev/null

"$binary" --help | grep -q 'LocalShare'
"$binary" --json doctor | grep -q '"ok":true'

external_origin_log="$test_dir/external-origin.json"
if "$binary" share "https://example.com" --json > "$external_origin_log" 2> /dev/null; then
  print -u2 -- "non-loopback origin unexpectedly passed validation"
  exit 1
fi
grep -q '"code":"invalid_source"' "$external_origin_log"
grep -q '只接受 localhost' "$external_origin_log"

lookalike_origin_log="$test_dir/lookalike-origin.json"
if "$binary" share "https://localhost.example.com" --json > "$lookalike_origin_log" 2> /dev/null; then
  print -u2 -- "lookalike hostname unexpectedly passed validation"
  exit 1
fi
grep -q '"code":"invalid_source"' "$lookalike_origin_log"

credential_origin_log="$test_dir/credential-origin.json"
if "$binary" share "http://user:password@localhost:3000" --json > "$credential_origin_log" 2> /dev/null; then
  print -u2 -- "origin containing credentials unexpectedly passed validation"
  exit 1
fi
grep -q '"code":"invalid_source"' "$credential_origin_log"
grep -q '不可包含帳號或密碼' "$credential_origin_log"

bad_origin_log="$test_dir/bad-origin.json"
if "$binary" share "http://127.0.0.1:1" --json > "$bad_origin_log" 2> /dev/null; then
  print -u2 -- "unreachable localhost origin unexpectedly started a share"
  exit 1
fi
grep -q '"code":"start_failed"' "$bad_origin_log"
grep -q '本機網址無法連線' "$bad_origin_log"

"$binary" serve "$fixture_dir" --json > "$serve_log" 2> "$serve_err" &
server_pid=$!

origin_url=""
for _ in {1..50}; do
  if [[ -s "$serve_log" ]]; then
    origin_url="$(plutil -extract data.origin_url raw -o - "$serve_log" 2>/dev/null || true)"
    if [[ -n "$origin_url" ]]; then break; fi
  fi
  if ! kill -0 "$server_pid" 2>/dev/null; then
    print -u2 -- "serve exited before emitting an origin URL"
    exit 1
  fi
  sleep 0.1
done

if [[ -z "$origin_url" ]]; then
  print -u2 -- "serve did not emit an origin URL"
  exit 1
fi

listener="$(lsof -nP -a -p "$server_pid" -iTCP -sTCP:LISTEN)"
print -r -- "$listener" | grep -q '127.0.0.1:'
if print -r -- "$listener" | grep -qF '*:'; then
  print -u2 -- "static server unexpectedly listens on every network interface"
  exit 1
fi

curl --fail --silent "$origin_url/" | grep -q 'LOCALSHARE_OK'
if curl --fail --silent "$origin_url/missing" -o /dev/null; then
  print -u2 -- "missing file unexpectedly returned success"
  exit 1
fi

curl --fail --silent "$origin_url/listing/" -o "$test_dir/listing.html"
grep -q 'visible.txt' "$test_dir/listing.html"
if grep -q '.secret' "$test_dir/listing.html"; then
  print -u2 -- "hidden file unexpectedly appeared in a directory response"
  exit 1
fi

for hidden_path in '/.env' '/%2eenv' '/.%65nv' '/listing/%2esecret' '/listing/../.env'; do
  hidden_status="$(curl --path-as-is --silent --output "$test_dir/hidden-response.html" --write-out '%{http_code}' "$origin_url$hidden_path")"
  if [[ "$hidden_status" != "404" ]] ||
     grep -Eq 'LOCALSHARE_(HIDDEN|NESTED_HIDDEN)_SENTINEL' "$test_dir/hidden-response.html"; then
    print -u2 -- "hidden file was readable through path: $hidden_path"
    exit 1
  fi
done

escape_status="$(curl --silent --output "$test_dir/escape-response.html" --write-out '%{http_code}' "$origin_url/escape/")"
if [[ "$escape_status" != "403" ]] || grep -q 'LOCALSHARE_OUTSIDE_ROOT_SENTINEL' "$test_dir/escape-response.html"; then
  print -u2 -- "symlinked directory index escaped the selected root"
  exit 1
fi

link_status="$(curl --silent --output "$test_dir/link-response.html" --write-out '%{http_code}' "$origin_url/outside-link.txt")"
if [[ "$link_status" != "403" ]] || grep -q 'LOCALSHARE_OUTSIDE_ROOT_SENTINEL' "$test_dir/link-response.html"; then
  print -u2 -- "direct symlink escaped the selected root"
  exit 1
fi

curl --fail --silent --head "$origin_url/large.bin" | grep -qi 'Content-Length: 716800'
curl --fail --silent "$origin_url/large.bin" -o "$test_dir/downloaded.bin"
cmp "$fixture_dir/large.bin" "$test_dir/downloaded.bin"

print -- "Smoke tests passed"
