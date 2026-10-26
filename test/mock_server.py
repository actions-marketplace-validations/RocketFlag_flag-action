#!/usr/bin/env python3
"""A small stand-in for the RocketFlag management API, for testing the action.

Environment:
  MOCK_PORT_FILE       file the chosen port is written to (required)
  MOCK_RECORD_FILE     file the last request is written to as JSON (required)
  MOCK_TOKEN           bearer token the server accepts (default rf_test_token)
  MOCK_EXPECTED_PATCH  JSON merge patch a PATCH body must equal. Unset means
                       "do not check the body". A mismatch answers 400 and the
                       record carries body_ok=false.

Behaviour depends on the flag id in /api/v1/flags/<id>:
  ok-flag     single flag; PATCH answers changed:true, GET the flag
  noop-flag   PATCH answers changed:false
  group-flag  group flag; GET without ?env= answers the environments shape,
              PATCH without ?env= answers 400, with ?env= it behaves like ok-flag
  bad-key     PATCH answers 400 (unknown key)
  missing     404
  locked      402
  html-error  502 with a non-JSON body
"""
import http.server
import json
import os
import sys
from urllib.parse import urlsplit, parse_qs

TOKEN = os.environ.get("MOCK_TOKEN", "rf_test_token")
RECORD = os.environ["MOCK_RECORD_FILE"]
PORT_FILE = os.environ["MOCK_PORT_FILE"]
DOCS = "https://docs.rocketflag.app/api/management#"


def envelope(error, detail, anchor):
    return {"error": error, "detail": detail, "docs": DOCS + anchor}


def flag_state(flag_id, enabled, pct, cohorts, env=None):
    out = {"id": flag_id, "name": flag_id, "kind": "flag" if env is None else "groupflag",
           "enabled": enabled, "trafficPercentage": pct, "cohorts": cohorts,
           "audienceId": None, "updatedAt": 1767225600}
    if env:
        out["environment"] = env
    return out


def apply_patch(state, patch):
    if "enabled" in patch:
        state["enabled"] = patch["enabled"]
    if "trafficPercentage" in patch:
        state["trafficPercentage"] = patch["trafficPercentage"]
    if "cohorts" in patch:
        state["cohorts"] = patch["cohorts"]
    return state


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, status, payload, raw=None, ctype="application/json"):
        body = raw if raw is not None else json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle(self):
        parts = urlsplit(self.path)
        query = parse_qs(parts.query)
        length = int(self.headers.get("Content-Length") or 0)
        raw_body = self.rfile.read(length).decode() if length else ""
        auth = self.headers.get("Authorization", "")
        record = {
            "method": self.command, "path": parts.path,
            "query": {k: v[0] for k, v in query.items()},
            "body": raw_body, "auth_ok": auth == "Bearer " + TOKEN,
            "content_type": self.headers.get("Content-Type", ""),
            "body_ok": None,
        }

        def done(status, payload, **kw):
            record["status"] = status
            with open(RECORD, "w") as f:
                json.dump(record, f)
            self._send(status, payload, **kw)

        if not record["auth_ok"]:
            return done(401, envelope("Unauthorised", "The API token is missing, invalid, revoked or expired", "auth"))

        prefix = "/api/v1/flags/"
        if not parts.path.startswith(prefix):
            return done(404, envelope("Not found", "Unknown route", "errors"))
        flag_id = parts.path[len(prefix):]
        env = record["query"].get("env")

        if flag_id == "missing":
            return done(404, envelope("Not found", "No flag with that id in this project", "get"))
        if flag_id == "locked" and self.command == "PATCH":
            return done(402, envelope("Payment required", "The organisation is write-locked", "errors"))
        if flag_id == "html-error":
            return done(502, None, raw=b"<html>Bad gateway</html>", ctype="text/html")

        if flag_id == "group-flag" and env is None:
            if self.command == "GET":
                return done(200, {"id": flag_id, "name": flag_id, "kind": "groupflag", "environments": {
                    "production": {"enabled": True, "trafficPercentage": 100, "cohorts": [], "audienceId": None, "updatedAt": 1},
                    "staging": {"enabled": False, "trafficPercentage": 0, "cohorts": [], "audienceId": None, "updatedAt": 1}},
                    "updatedAt": 1})
            return done(400, envelope("Invalid request",
                                      "this project has several environments; add ?env=<name> (one of: production, staging)", "patch"))

        if self.command == "GET":
            return done(200, flag_state(flag_id, True, 25, ["beta"], env))

        if self.command == "PATCH":
            expected = os.environ.get("MOCK_EXPECTED_PATCH")
            if expected is not None:
                try:
                    body_ok = json.loads(raw_body) == json.loads(expected)
                except ValueError:
                    body_ok = False
                record["body_ok"] = body_ok
                if not body_ok:
                    return done(400, envelope("Invalid request",
                                              "mock: body %s does not equal expected patch %s" % (raw_body, expected), "patch"))
            if record["content_type"].split(";")[0].strip() != "application/json":
                return done(400, envelope("Invalid request", "mock: Content-Type must be application/json", "patch"))
            if flag_id == "bad-key":
                return done(400, envelope("Invalid request", 'unknown field "enable"; allowed: enabled, trafficPercentage, cohorts, audienceId', "patch"))
            try:
                patch = json.loads(raw_body)
            except ValueError:
                return done(400, envelope("Invalid request", "request body is not valid JSON", "patch"))
            state = apply_patch(flag_state(flag_id, False, 0, [], env), patch)
            return done(200, {"changed": flag_id != "noop-flag", "flag": state})

        return done(405, envelope("Method not allowed", self.command, "errors"))

    do_GET = do_PATCH = do_POST = do_PUT = do_DELETE = _handle


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(PORT_FILE, "w") as f:
        f.write(str(server.server_address[1]))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
