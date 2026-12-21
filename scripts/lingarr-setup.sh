#!/usr/bin/env bash
# One-time Lingarr setup after a new (empty) config volume: finish the onboarding without a login,
# and store the DeepL key from the Secret `lingarr`. Lingarr does not apply DEEPL_API_KEY from the
# env (the setting stays empty), so the key goes in through its translation service settings API
# (Lingarr 1.5+: PUT /api/translationservice/{id}/settings), as the UI does it. Runs in the Bazarr
# pod, the only pod that may connect (NetworkPolicy). The key goes only through stdin.
# Usage: scripts/lingarr-setup.sh     (needs cluster access)
set -euo pipefail

code='
import json, sys, urllib.request, urllib.error
key = sys.stdin.read().strip()
if not key:
    sys.exit("empty DEEPL_API_KEY on stdin")
def call(path, body=None, method=None):
    data = None if body is None else json.dumps(body).encode()
    headers = {} if body is None else {"Content-Type": "application/json"}
    req = urllib.request.Request("http://lingarr:9876" + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            return resp.status, resp.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

onboarding, raw = call("/api/auth/onboarding", {"enableUserAuth": "false"})
if onboarding not in (200, 409):
    sys.exit(f"onboarding FAILED ({onboarding}): {raw[:300]}")
print("onboarding:", "done" if onboarding == 200 else "was already done")

status, raw = call("/api/translationservice")
if status != 200:
    sys.exit(f"list services FAILED ({status}): {raw[:300]}")
deepl = next((s for s in json.loads(raw) if s.get("provider") == "deepl"), None)
if not deepl:
    sys.exit("DeepL translation service not found in Lingarr")

sid = deepl["id"]
status, raw = call(f"/api/translationservice/{sid}/settings",
                   {"key": "deepl_api_key", "value": key}, method="PUT")
if status not in (200, 204):
    sys.exit(f"DeepL key FAILED ({status}): {raw[:300]}")
print("DeepL key: saved")

lines = [{"position": 0, "line": "Where are you going?"}]
status, raw = call("/api/translate/content",
                   {"arrMediaId": 0, "title": "setup test", "sourceLanguage": "en", "targetLanguage": "cs",
                    "mediaType": "Movie", "lines": lines})
if status != 200:
    sys.exit(f"test FAILED ({status}): {raw[:300]}")
print("test:", json.loads(raw)[0]["line"])
'

kubectl -n tv get secret lingarr -o jsonpath='{.data.DEEPL_API_KEY}' | base64 -d |
  kubectl -n tv exec -i deploy/bazarr -- python3 -c "$code"
