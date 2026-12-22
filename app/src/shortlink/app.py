"""HTTP API for the short link service."""

import re
import secrets
import string

from flask import Flask, jsonify, redirect, request

from .store import LinkStore

CODE_ALPHABET = string.ascii_letters + string.digits
CODE_LENGTH = 7
CODE_ATTEMPTS = 5
MAX_TARGET_LENGTH = 2048
URL_PATTERN = re.compile(r"^https?://[^\s/$.?#][^\s]*$", re.IGNORECASE)


def new_code():
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))


def error(message, status):
    response = jsonify({"error": message})
    response.status_code = status
    return response


def store_link(store, target):
    """Store the target under a fresh code, retrying on a collision."""
    for _ in range(CODE_ATTEMPTS):
        link = store.add(new_code(), target)
        if link is not None:
            return link
    return None


def target_from_payload(payload):
    """Return the target URL from a request body, or an error string."""
    if not isinstance(payload, dict):
        return "a JSON object with a url field is required"
    target = payload.get("url")
    if not isinstance(target, str) or not target.strip():
        return "url is required"
    target = target.strip()
    if len(target) > MAX_TARGET_LENGTH:
        return "url is longer than %d characters" % MAX_TARGET_LENGTH
    if not URL_PATTERN.match(target):
        return "url must be an absolute http or https address"
    return None


def create_app(store=None):
    app = Flask(__name__)
    app.config["STORE"] = store if store is not None else LinkStore()

    def links():
        return app.config["STORE"]

    @app.get("/healthz")
    def healthz():
        return jsonify({"status": "ok"})

    @app.get("/readyz")
    def readyz():
        return jsonify({"status": "ready", "links": links().count()})

    @app.post("/shorten")
    def shorten():
        payload = request.get_json(silent=True)
        problem = target_from_payload(payload)
        if problem is not None:
            return error(problem, 400)
        link = store_link(links(), payload["url"].strip())
        if link is None:
            return error("could not allocate a code, try again", 503)
        body = link.as_dict()
        body["short_url"] = request.host_url + link.code
        return jsonify(body), 201

    @app.get("/api/links/<code>")
    def link_info(code):
        link = links().get(code)
        if link is None:
            return error("unknown code", 404)
        return jsonify(link.as_dict())

    @app.get("/stats")
    def stats():
        return jsonify({"links": links().count(), "hits": links().total_hits()})

    @app.get("/<code>")
    def follow(code):
        link = links().visit(code)
        if link is None:
            return error("unknown code", 404)
        return redirect(link.target, code=302)

    return app
