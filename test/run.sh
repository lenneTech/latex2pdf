#!/usr/bin/env bash
# Container tests for latex2pdf: behavior, limits and attacks.
#
# Usage: test/run.sh <image>
# Needs docker, curl and pdftotext (poppler-utils). The expected behavior follows the
# major version in package.json: 2.x keeps the 2.0 behavior unless LATEX_STRICT=true,
# 3.x is strict by default.
#
# Every attack has a control run: the same document is compiled directly with pdflatex
# inside the container with the protection switched off. Only an attack that succeeds
# there proves something when it is blocked through the service.
set -o pipefail
export LC_ALL=C

IMAGE="${1:?usage: test/run.sh <image>}"
DIR="$(cd "$(dirname "$0")" && pwd)"
FIX="$DIR/fixtures"
DOCS="$FIX/docs"
MAJOR="$(sed -n 's/.*"version": *"\([0-9]*\)\..*/\1/p' "$DIR/../package.json")"
WORK="$(mktemp -d)"
# A secret in the container's environment that no document may ever see (no hyphens, so
# pdftotext never breaks it across lines)
CANARY="L2PCANARY${$}X${RANDOM}"
PASSED=0
FAILED=0
CONTAINERS=()

if [ "$MAJOR" -ge 3 ]; then STRICT_ARGS=(); else STRICT_ARGS=(-e LATEX_STRICT=true); fi

cleanup() {
  for c in "${CONTAINERS[@]}"; do docker rm -f "$c" >/dev/null 2>&1; done
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { PASSED=$((PASSED + 1)); echo "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); echo "FAIL  $1${2:+  ($2)}"; }
check() { if eval "$2"; then pass "$1"; else fail "$1" "${3:-}"; fi; }

# start <name> [docker run args...]: starts the image, sets CONTAINER and URL.
# PORT_IN is the port inside the container (default 80).
start() {
  local name="l2p-test-$1-$$" port="${PORT_IN:-80}"
  shift
  docker rm -f "$name" >/dev/null 2>&1
  if ! docker run -d --name "$name" -p "127.0.0.1::$port" "$@" "$IMAGE" >/dev/null; then
    fail "start $name"
    return 1
  fi
  CONTAINERS+=("$name")
  CONTAINER="$name"
  URL="http://$(docker port "$name" "$port/tcp" | head -1)"
  curl -s -o /dev/null --retry 60 --retry-connrefused --retry-all-errors --retry-delay 1 "$URL/health"
}
stop() { docker rm -f "$CONTAINER" >/dev/null 2>&1; }

# request <curl args...>: sets CODE, TYPE and BODY (PDF text or raw body)
request() {
  CODE=$(curl -s -m "${MAXTIME:-120}" -D "$WORK/headers" -o "$WORK/out" -w '%{http_code}' "$@")
  TYPE=$(sed -n 's/^[Cc]ontent-[Tt]ype: *\([^;[:space:]]*\).*/\1/p' "$WORK/headers" | head -1)
  if [ "$CODE" = 200 ] && [ "$TYPE" = application/pdf ]; then
    BODY=$(pdftotext "$WORK/out" - 2>/dev/null | tr '\n' ' ')
  else
    BODY=$(tr '\n' ' ' <"$WORK/out")
  fi
}
post() { local file="$1"; shift; request --data-binary "@$file" "$@" "$URL/"; }

# expect <name> <http code> [text]: checks the last response
expect() {
  if [ "$CODE" = "$2" ] && { [ -z "${3:-}" ] || grep -qF -- "$3" <<<"$BODY"; }; then
    pass "$1"
  else
    fail "$1" "HTTP $CODE, want $2${3:+ with \"$3\"}: ${BODY:0:200}"
  fi
}

healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER")" = healthy ]; }

# pdflatex processes in the container (user and command)
tex_processes() { docker exec "$CONTAINER" ps -o user,args 2>/dev/null | grep '[p]dflatex'; }
two_tex_users() { [ "$(tex_processes | awk '{print $1}' | sort -u | wc -l | tr -d ' ')" -ge 2 ]; }
plain_ok() { MAXTIME=5 post "$DOCS/plain.tex"; [ "$CODE" = 200 ]; }
wait_for() { # wait_for <seconds> <condition>
  local end=$((SECONDS + $1))
  while [ $SECONDS -lt "$end" ]; do eval "$2" && return 0; sleep 0.3; done
  return 1
}

# control <doc> <env...>: compiles the document directly with pdflatex inside the
# container, with the given kpathsea settings, as root or as CONTROL_USER; prints the PDF
# text and keeps the PDF in $WORK/control.pdf
control() {
  local doc="$1"
  shift
  docker exec -i ${CONTROL_USER:+-u "$CONTROL_USER"} "$CONTAINER" sh -c "d=/tmp/control-\$(id -u) \
    && rm -rf \$d && mkdir \$d && cd \$d && cat > texput.tex \
    && env $* pdflatex -interaction=nonstopmode -jobname=texput texput.tex >/dev/null 2>&1; \
    cat texput.pdf 2>/dev/null" <"$doc" >"$WORK/control.pdf"
  pdftotext "$WORK/control.pdf" - 2>/dev/null | tr '\n' ' '
}

echo "== latex2pdf $IMAGE (expectations of version $MAJOR.x)"

echo "-- basics"
start basics -v "$FIX/assets:/assets:ro"
request "$URL/health"
expect health 200 OK
request "$URL/"
if [ "$MAJOR" -ge 3 ]; then expect get-rejected 405 "POST only"; else expect get-rejected 400 "POST only"; fi
request -X POST "$URL/"
expect empty-body 400 "Missing LaTeX"
post "$DOCS/plain.tex"
expect two-passes-resolve-references 200 "see section 1"
check pdf-content-type '[ "$TYPE" = application/pdf ]' "$TYPE"
post "$DOCS/broken.tex"
expect broken-document 400 "Undefined control sequence"
check error-is-plain-text '[ "$TYPE" = text/plain ]' "$TYPE"
post "$DOCS/nopages.tex"
expect document-without-pages 400 "no pages"
post "$DOCS/plain.tex"
expect serves-after-error 200 PLAIN-OK
post "$DOCS/relative.tex"
expect relative-path-needs-latex-inputs 400 "not found"
post "$DOCS/absolute.tex"
if [ "$MAJOR" -ge 3 ]; then expect absolute-path-blocked-in-strict-mode 400; else expect absolute-path-works 200 ABSOLUTE-OK; fi
check temp-dirs-removed '[ "$(docker exec "$CONTAINER" sh -c "ls -d /tmp/latex2pdf-* 2>/dev/null | wc -l")" = 0 ]'
user=$(docker exec "$CONTAINER" id -u)
check server-runs-as-root-to-switch-users '[ "$user" = 0 ]' "uid $user"
stop

echo "-- LATEX_INPUTS"
start inputs -e LATEX_INPUTS=/assets -v "$FIX/assets:/assets:ro"
post "$DOCS/relative.tex"
expect relative-style-and-image 200 MYSTYLE-LOADED
expect relative-second-pass-reference 200 "See section 1"
expect relative-table-of-contents 200 "1 Intro"
stop
start multi -e LATEX_INPUTS=/templates:/assets -v "$FIX/assets:/assets:ro" -v "$FIX/templates:/templates:ro"
post "$DOCS/multi.tex"
expect several-directories 200 SNIPPET-FROM-TEMPLATES
stop
start empty -e LATEX_INPUTS= -v "$FIX/assets:/assets:ro"
post "$DOCS/relative.tex"
expect empty-latex-inputs-searches-nothing 400 "not found"
stop
start shadow -e LATEX_INPUTS=/assets -v "$FIX/shadow:/assets:ro"
post "$DOCS/shadow.tex"
expect inputs-shadow-system-package 200 SHADOWED-XSPACE
expect inputs-shadow-generated-aux 200 "see section 9"
stop
start shadow-off -v "$FIX/shadow:/assets:ro"
post "$DOCS/plain.tex"
expect no-shadowing-without-latex-inputs 200 "see section 1"
stop

echo "-- LATEX_TOKEN, PORT and Docker health check"
PORT_IN=8080 start token --health-interval=2s -e LATEX_TOKEN=s3cret -e PORT=8080
post "$DOCS/plain.tex"
expect token-missing 401
post "$DOCS/plain.tex" -H "Authorization: Bearer wrong"
expect token-wrong 401
post "$DOCS/plain.tex" -H "Authorization: Bearer s3cret"
expect token-right 200 PLAIN-OK
request "$URL/health"
expect health-without-token 200 OK
check docker-health-check-healthy 'wait_for 40 healthy'
stop

echo "-- limits"
start limits -e LATEX_MAX_BODY_MB=1 -e LATEX_TIMEOUT=3 -e LATEX_CONCURRENCY=1 -e LATEX_QUEUE=0
{ cat "$DOCS/plain.tex"; head -c 2000000 /dev/zero | tr '\0' '%'; } >"$WORK/big.tex"
post "$WORK/big.tex"
expect body-too-large 413
post "$WORK/big.tex" -H 'Expect:'
expect body-too-large-without-expect 413
post "$WORK/big.tex" -H 'Expect:' -H 'Transfer-Encoding: chunked'
expect body-too-large-chunked 413
post "$DOCS/plain.tex"
expect serves-after-too-large 200 PLAIN-OK
start_time=$SECONDS
post "$DOCS/loop.tex"
expect timeout-stops-endless-loop 400 "timed out"
check timeout-is-prompt '[ $((SECONDS - start_time)) -lt 20 ]' "$((SECONDS - start_time)) s"
check timeout-kills-pdflatex 'wait_for 5 "! tex_processes >/dev/null"'
check temp-dir-removed-after-timeout '[ "$(docker exec "$CONTAINER" sh -c "ls -d /tmp/latex2pdf-* 2>/dev/null | wc -l")" = 0 ]'
curl -s -m 30 -o /dev/null --data-binary "@$DOCS/loop.tex" "$URL/" &
busy=$!
if wait_for 10 "tex_processes >/dev/null"; then
  post "$DOCS/plain.tex"
  expect queue-full 503
else
  fail queue-full "first request never started pdflatex"
fi
wait "$busy"
post "$DOCS/plain.tex"
expect serves-after-queue-full 200 PLAIN-OK
stop

echo "-- processes started by the document"
start orphans -e LATEX_TIMEOUT=20
# control: compiled directly, the bibtex started by the document outlives pdflatex
bibtex_running() { docker exec "$CONTAINER" ps -o args | grep -q '[b]ibtex spin'; }
control "$DOCS/orphan.tex" >/dev/null
if bibtex_running; then
  docker exec "$CONTAINER" pkill bibtex
  post "$DOCS/orphan.tex"
  expect orphan-document-compiles 200 ORPHAN-TEST
  check commands-of-the-document-end-with-pdflatex 'wait_for 3 "! bibtex_running"'
else
  fail orphan-control "the document started no lasting process even unprotected"
fi
stop

echo "-- large PDF"
start large
curl -s -m 120 -o "$WORK/big.pdf" -w '%{http_code}' --data-binary "@$DOCS/bigpdf.tex" "$URL/" >"$WORK/big.code"
size=$(wc -c <"$WORK/big.pdf" | tr -d ' ')
check large-pdf-delivered '[ "$(cat "$WORK/big.code")" = 200 ] && [ "$size" -gt 100000000 ]' "HTTP $(cat "$WORK/big.code"), $size bytes"
peak=$(docker exec "$CONTAINER" sh -c 'grep VmHWM /proc/$(pidof node)/status' | awk '{print $2}')
check large-pdf-streamed-not-buffered '[ "$peak" -lt 120000 ]' "node peak memory ${peak} kB"
stop

echo "-- queue"
start queue -e LATEX_CONCURRENCY=1 -e LATEX_QUEUE=2 -e LATEX_TIMEOUT=3
curl -s -m 30 -o /dev/null --data-binary "@$DOCS/loop.tex" "$URL/" &
busy=$!
if wait_for 10 "tex_processes >/dev/null"; then
  # waits in the queue and gives up after 1 s, while the slot is still busy
  curl -s -m 1 -o /dev/null --data-binary "@$DOCS/plain.tex" "$URL/" &
  quitter=$!
  MAXTIME=20 post "$DOCS/plain.tex"
  expect queued-request-gets-slot 200 PLAIN-OK
  wait "$quitter"
else
  fail queued-request-gets-slot "first request never started pdflatex"
fi
wait "$busy"
check queue-leaves-no-pdflatex 'wait_for 5 "! tex_processes >/dev/null"'
post "$DOCS/plain.tex"
expect serves-after-queue 200 PLAIN-OK
stop

echo "-- client disconnect"
start abort -e LATEX_TIMEOUT=0 -e LATEX_CONCURRENCY=1 -e LATEX_QUEUE=0
MAXTIME=3 post "$DOCS/loop.tex"
check disconnect-kills-pdflatex 'wait_for 10 "! tex_processes >/dev/null"'
# sends the whole document and hangs up at once, before pdflatex starts
port="${URL##*:}"
{
  printf 'POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: %s\r\nConnection: close\r\n\r\n' "$(wc -c <"$DOCS/loop.tex" | tr -d ' ')"
  cat "$DOCS/loop.tex"
} >"/dev/tcp/127.0.0.1/$port"
check disconnect-right-after-upload-frees-slot 'wait_for 10 plain_ok'
stop

echo "-- strict mode (${STRICT_ARGS[*]:-default in $MAJOR.x}): reading"
start strict "${STRICT_ARGS[@]}" -e LATEX_INPUTS=/assets -e LATEX_TIMEOUT=0 -e L2P_CANARY="$CANARY" \
  -v "$FIX/assets:/assets:ro"
for read in passwd:root:x traversal:root:x filedump:726F6F74 openin:root:x "environ:$CANARY"; do
  name="${read%%:*}"
  marker="${read#*:}"
  leak=$(control "$DOCS/read-$name.tex" openin_any=a)
  if grep -qF -- "$marker" <<<"$leak"; then
    post "$DOCS/read-$name.tex"
    check "read-$name-blocked" '! grep -qF -- "$marker" <<<"$BODY"' "leaked: ${BODY:0:120}"
  else
    fail "read-$name-control" "attack did not read anything even unprotected: ${leak:0:120}"
  fi
done
# a restricted shell-escape command reads the environment of pdflatex
leak=$(control "$DOCS/read-secret.tex" openin_any=p shell_escape=p)
if grep -qF -- "$CANARY" <<<"$leak"; then
  post "$DOCS/read-secret.tex"
  check server-environment-not-passed-to-pdflatex '! grep -qF -- "$CANARY" <<<"$BODY"' "leaked: ${BODY:0:120}"
else
  fail read-secret-control "attack did not read anything even unprotected: ${leak:0:120}"
fi
post "$DOCS/relative.tex"
expect strict-relative-inputs-work 200 MYSTYLE-LOADED
post "$DOCS/absolute.tex"
expect strict-absolute-path-blocked 400 "not found"
MAXTIME=4 post "$DOCS/loop.tex" &
busy=$!
if wait_for 10 "tex_processes >/dev/null"; then
  owner=$(tex_processes | awk '{print $1}' | head -1)
  check strict-pdflatex-not-root '[ -n "$owner" ] && [ "$owner" != root ]' "runs as $owner"
else
  fail strict-pdflatex-not-root "pdflatex never started"
fi
wait "$busy"
stop

echo "-- strict mode: documents cannot read the server or each other"
# \pdfobj stream file reads files without TeX's read restriction; separate users have to stop it
start isolation "${STRICT_ARGS[@]}" -e LATEX_TIMEOUT=30 -e LATEX_CONCURRENCY=4 -e L2P_CANARY="$CANARY"
pdfobj_doc() { printf '%s\n' '\pdfcompresslevel=0 \pdfobjcompresslevel=0' '\documentclass{article}\begin{document}' \
  "\\immediate\\pdfobj stream file {$1}" 'X\end{document}' >"$2"; }
pdfobj_doc /proc/1/environ "$WORK/server-env.tex"
control "$WORK/server-env.tex" >/dev/null
if grep -qaF -- "$CANARY" "$WORK/control.pdf"; then
  post "$WORK/server-env.tex"
  check pdfobj-server-environment-blocked '! grep -qaF -- "$CANARY" "$WORK/out"'
else
  fail pdfobj-server-environment-control "attack did not read anything even unprotected"
fi
printf '%s\n' '\documentclass{article}\begin{document}' "VICTIM-$CANARY" '\def\x{\x}\x' '\end{document}' >"$WORK/victim.tex"
curl -s -m 40 -o /dev/null --data-binary "@$WORK/victim.tex" "$URL/" &
victim=$!
if wait_for 10 "tex_processes >/dev/null"; then
  victim_process=$(docker exec "$CONTAINER" ps -o pid,user,args | grep '[p]dflatex' | head -1)
  pid=$(awk '{print $1}' <<<"$victim_process")
  victim_user=$(awk '{print $2}' <<<"$victim_process")
  victim_alive() { docker exec "$CONTAINER" ps -o pid,args | grep '[p]dflatex' | awk '{print $1}' | grep -qx "$pid"; }
  pdfobj_doc "/proc/$pid/cwd/texput.tex" "$WORK/steal.tex"
  # control: a document running as the same user as the victim reads it
  CONTROL_USER="$victim_user:$victim_user" control "$WORK/steal.tex" >/dev/null
  if grep -qaF -- "VICTIM-$CANARY" "$WORK/control.pdf"; then
    post "$WORK/steal.tex"
    if victim_alive; then
      check pdfobj-other-document-blocked '! grep -qaF -- "VICTIM-$CANARY" "$WORK/out"'
    else
      fail pdfobj-other-document-blocked "victim ended before the attack, nothing proven"
    fi
  else
    fail pdfobj-other-document-control "attack did not read anything even unprotected"
  fi
  curl -s -m 40 -o /dev/null --data-binary "@$DOCS/loop.tex" "$URL/" &
  second=$!
  check pdflatex-runs-as-one-user-per-slot 'wait_for 10 two_tex_users' "$(tex_processes)"
  stop
  wait "$second"
else
  fail pdfobj-other-document "victim never started pdflatex"
  stop
fi
wait "$victim"

echo "-- container run as a non-root user (e.g. Kubernetes runAsNonRoot)"
start nonroot --user 1000:1000 "${STRICT_ARGS[@]}"
post "$DOCS/plain.tex"
expect non-root-container-compiles 200 PLAIN-OK
check non-root-container-warns 'docker logs "$CONTAINER" 2>&1 | grep -q "same user as the server"'
stop

if [ "$MAJOR" -lt 3 ]; then
  echo "-- default mode 2.x: reading stays unrestricted for compatibility"
  start compat -v "$FIX/assets:/assets:ro"
  post "$DOCS/read-openin.tex"
  expect default-mode-reads-unrestricted 200 "root:x"
  stop
fi

echo "-- writing into a read-write /assets"
RW="$WORK/assets-rw"
for mode in default strict; do
  rm -rf "$RW" && cp -R "$FIX/assets" "$RW" && chmod -R a+rwX "$RW"
  if [ $mode = strict ]; then args=("${STRICT_ARGS[@]}"); else args=(); fi
  start "write-$mode" "${args[@]}" -e LATEX_INPUTS=/assets -v "$RW:/assets"
  # control: every attack must write when the protections are off
  for doc in sec-write-abs sec-write-rel sec-shell sec-pipe; do control "$DOCS/$doc.tex" openout_any=a shell_escape=t >/dev/null; done
  for target in graphics.cfg color.cfg pwned-write18 pwned-makeindex.sty pwned-repstopdf.pdf pwned-pipe; do
    [ -e "$RW/$target" ] || fail "write-control-$target" "attack did not write even unprotected"
  done
  rm -rf "$RW" && cp -R "$FIX/assets" "$RW" && chmod -R a+rwX "$RW"
  for doc in sec-write-abs sec-write-rel sec-shell sec-pipe; do post "$DOCS/$doc.tex"; done
  extra=$(cd "$RW" && find . -mindepth 1 ! -path ./images ! -path ./images/header_logo.png ! -path ./mystyle.sty)
  check "write-attacks-blocked-$mode" '[ -z "$extra" ]' "written: $extra"
  stop
done

echo "== $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
