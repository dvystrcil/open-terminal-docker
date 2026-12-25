#!/usr/bin/env bash
# Build test for the 7-day pip age limit (dvystrcil/homelab#3198).
#
# Every `pip install` in the Dockerfile carries `--uploaded-prior-to P7D`, so a
# hijacked release has a week to be caught before it can reach an image. This
# checks that:
#
#   1. every pip install line has the flag;
#   2. each install refuses a release younger than 7 days;
#   3. the exemption line from the Dockerfile's own comment installs that one
#      young release, and another young release is still refused;
#   4. a pip too old for the limit fails the build. (The PIP_UPLOADED_PRIOR_TO
#      environment variable is NOT equivalent: pip 25 ignores it silently.)
#   5. the limit is build-time only: pip in the container, which
#      OPEN_TERMINAL_PIP_PACKAGES and the users run, still sees young releases.
#
# The apt layers take many minutes and don't matter here, so each case builds
# only the base image, the Dockerfile's ENV lines and one of its pip RUNs. The
# whole Dockerfile is built by tests/apt-snapshot-test.sh, on the same PRs.
#
# The young releases are looked up on PyPI at run time, from well-known projects
# that release often. Same test as in the mealie-mcp and kroger-mcp image repos,
# apart from the reduced Dockerfile and case 5.
#
# Prints PIP-AGE-LIMIT-TEST-OK as its last line only if every case held.
set -euo pipefail
cd "$(dirname "$0")/.."

IMG=open-terminal-pip-age-limit-test
LOG=$(mktemp)
trap 'rm -f "$LOG"; docker image rm -f "$IMG:plain" "$IMG:exempt" "$IMG:refused" >/dev/null 2>&1 || true' EXIT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

build() {  # build <tag>, Dockerfile on stdin; returns docker's exit code
  docker buildx build --builder default --progress=plain -t "$IMG:$1" - >"$LOG" 2>&1
}
refused() {  # refused <what> <expected message>, Dockerfile on stdin
  if build refused; then
    bad "$1: the image built"
  elif grep -qF -- "$2" "$LOG"; then
    echo "   ok: $1: $2"
  else
    bad "$1: failed, but not with '$2'"; tail -n 20 "$LOG"
  fi
}

# reduced <n>: the base image, the ARG and ENV lines, and the nth pip RUN.
reduced() {
  awk -v want="$1" '
    /^FROM / && !from { print; from = 1; next }
    from && /^(ARG|ENV) / { print; next }
    /^RUN / { block = ""; run = 1 }
    run { block = block $0 "\n" }
    run && !/\\$/ { run = 0; if (block ~ /pip3? install/ && ++n == want) printf "%s", block }
  ' Dockerfile
}
# add_pkg adds a requirement to the pip install; before_pip puts a line in
# front of its RUN.
add_pkg() { sed -E "s/pip3? install --no-cache-dir --uploaded-prior-to P7D/& \"$1\"/"; }
before_pip() { sed "/^RUN /i $1"; }

# Two releases at most 6 days old, so neither turns 7 during the run.
mapfile -t young < <(docker run --rm -i python:3.15-slim python3 - <<'PY'
import datetime as d, json, urllib.request
names = """boto3 openai botocore boto3-stubs botocore-stubs anthropic pulumi posthog
langchain-core huggingface-hub google-genai sentry-sdk faker cfn-lint""".split()
cutoff = d.datetime.now(d.timezone.utc) - d.timedelta(days=6)
found = 0
for n in names:
    j = json.load(urllib.request.urlopen(f"https://pypi.org/pypi/{n}/json", timeout=30))
    files = j["urls"]
    if any(f["filename"].endswith("-none-any.whl") for f in files) and \
       min(d.datetime.fromisoformat(f["upload_time_iso_8601"]) for f in files) > cutoff:
        print(f'{n}=={j["info"]["version"]}')
        found += 1
        if found == 2:
            break
PY
)
[ "${#young[@]}" -eq 2 ] || { echo "FAIL: need 2 young releases on PyPI, found ${#young[@]}: extend the list"; exit 1; }
a=${young[0]} b=${young[1]}
echo "young releases: $a, $b"

echo "== 1: every pip install has the limit"
installs=$(grep -E '^[^#]*pip3? install' Dockerfile || true)
count=$(printf '%s\n' "$installs" | grep -c . || true)
[ "$count" -ge 1 ] || bad "found no pip install in the Dockerfile"
# An exempted fix (P0D) must name one exact version and skip its dependencies.
if printf '%s\n' "$installs" | grep -vE -- '--uploaded-prior-to (P7D|P0D --no-deps "[^" ]+==[^" ]+"$)'; then
  bad "the lines above install without the 7-day limit"
else
  echo "   ok: $count installs"
fi

echo "== 2: each install refuses a young release"
last=0
while [ -n "$(reduced $((last + 1)) | grep '^RUN ' || true)" ]; do
  last=$((last + 1))
  # An exempted fix is meant to be young: leave it alone.
  if [[ $(reduced "$last") == *P0D* ]]; then continue; fi
  refused "install $last" "No matching distribution found for $a" < <(reduced "$last" | add_pkg "$a")
done
[ "$last" -eq "$count" ] || bad "tested $last pip RUNs, but the Dockerfile has $count pip installs"

echo "== 3: the documented exemption lets in that release only"
exempt=$(sed -n 's/^# *\(RUN pip install .*--uploaded-prior-to P0D .*\)"<package>==<version>"$/\1/p' Dockerfile)
if [ "$(printf '%s' "$exempt" | grep -c .)" -ne 1 ]; then
  bad "no exemption line in the Dockerfile's comments"
else
  if reduced "$last" | before_pip "$exempt\"$a\"" | build exempt; then
    got=$(docker run --rm --entrypoint python3 "$IMG:exempt" -c \
      'import sys, importlib.metadata as m; print(m.version(sys.argv[1]))' "${a%%==*}" || true)
    [ "$got" = "${a##*==}" ] && echo "   ok: installed ${a%%==*} $got" || bad "wanted $a, image has '$got'"
  else
    bad "the exemption for $a did not build"; tail -n 20 "$LOG"
  fi
  refused "exempt $a, add $b" "No matching distribution found for $b" \
    < <(reduced "$last" | add_pkg "$b" | before_pip "$exempt\"$a\"")
fi

echo "== 4: a pip too old for the limit fails the build"
refused "pip 25.3" "no such option: --uploaded-prior-to" \
  < <(reduced "$last" | before_pip "RUN python3 -m pip install -q pip==25.3")
refused "pip 26.0.1" "--uploaded-prior-to error: invalid value: 'P" \
  < <(reduced "$last" | before_pip "RUN python3 -m pip install -q pip==26.0.1")

echo "== 5: pip in the container has no limit"
if ! reduced "$last" | build plain; then
  bad "the reduced Dockerfile did not build"; tail -n 20 "$LOG"
elif docker run --rm --entrypoint env "$IMG:plain" | cut -d= -f1 | grep -i 'uploaded_prior'; then
  bad "the image carries the age setting"
elif docker run --rm --entrypoint pip "$IMG:plain" install --dry-run --no-deps "$a" >"$LOG" 2>&1; then
  echo "   ok: pip install $a works at run time"
else
  bad "pip in the container refuses $a"; tail -n 20 "$LOG"
fi

[ "$fail" -eq 0 ] || exit 1
echo PIP-AGE-LIMIT-TEST-OK
