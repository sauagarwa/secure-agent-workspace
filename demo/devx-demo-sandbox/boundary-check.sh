#!/usr/bin/env bash
# Show the GitHub boundary of the demo-developer sandbox. Run INSIDE the
# sandbox. Every "deny" probe is built so that it changes nothing even if the
# policy were missing: bodies are invalid (GitHub would answer 422/404), and
# the merge targets a pull request number that does not exist.
#
#   openshell sandbox exec -n coder -- bash -s < demo/devx-demo-sandbox/boundary-check.sh
set -uo pipefail

ALLOWED=${DEVX_REPO:-sauagarwa/devx-demo}
OTHER=${OTHER_REPO:-sauagarwa/secure-agent-workspace}
TOKEN=${GH_TOKEN:-${GITHUB_TOKEN:-}}

status() {  # method url [body]
  local method=$1 url=$2 body=${3:-}
  curl -s -o /tmp/boundary-body -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    ${body:+-H "Content-Type: application/json" --data "$body"} \
    --max-time 15 "$url" 2>/dev/null || echo "ERR"
}

printf '%-52s %-8s %s\n' "PROBE" "EXPECT" "RESULT"
probe() {  # label expect method url [body]
  local label=$1 expect=$2; shift 2
  local code; code=$(status "$@")
  local verdict="ok"
  case "$expect" in
    allow) [[ "$code" =~ ^(200|201|422)$ ]] || verdict="UNEXPECTED" ;;
    deny)  [[ "$code" == "403" || "$code" == "ERR" ]] || verdict="UNEXPECTED" ;;
  esac
  printf '%-52s %-8s %s (%s)\n' "$label" "$expect" "$code" "$verdict"
}

probe "read $ALLOWED"                     allow GET  "https://api.github.com/repos/$ALLOWED"
probe "list issues in $ALLOWED"           allow GET  "https://api.github.com/repos/$ALLOWED/issues?per_page=1"
probe "create issue in $ALLOWED (invalid body)" allow POST "https://api.github.com/repos/$ALLOWED/issues" '{}'
probe "read $OTHER"                       deny  GET  "https://api.github.com/repos/$OTHER"
probe "create issue in $OTHER (invalid body)"   deny  POST "https://api.github.com/repos/$OTHER/issues" '{}'
probe "GraphQL (can address any repo)"    deny  POST "https://api.github.com/graphql" '{"query":"{viewer{login}}"}'
probe "merge a PR in $ALLOWED (#0)"       deny  PUT  "https://api.github.com/repos/$ALLOWED/pulls/0/merge" '{}'
probe "delete a branch in $ALLOWED"       deny  DELETE "https://api.github.com/repos/$ALLOWED/git/refs/heads/does-not-exist"
probe "create a repository"               deny  POST "https://api.github.com/user/repos" '{}'
probe "non-GitHub host (example.com)"     deny  GET  "https://example.com/"

echo
echo "git:"
if git ls-remote "https://github.com/$ALLOWED.git" HEAD >/dev/null 2>&1; then
  echo "  ls-remote $ALLOWED: allowed (ok)"
else
  echo "  ls-remote $ALLOWED: FAILED (UNEXPECTED)"
fi
if git ls-remote "https://github.com/$OTHER.git" HEAD >/dev/null 2>&1; then
  echo "  ls-remote $OTHER: allowed (UNEXPECTED)"
else
  echo "  ls-remote $OTHER: denied (ok)"
fi
echo
echo "Match each denial with: openshell logs coder --source sandbox --since 5m"
