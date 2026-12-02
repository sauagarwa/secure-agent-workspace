"""Kudos Board (reference solution for docs/PLAN.md features 1 and 2)."""
from flask import Flask, jsonify, redirect, render_template, request, url_for

from .store import KudosStore

VERSION = "0.2.0"
LIMITS = {"to": 40, "from": 40, "message": 280}


def validate(data):
    """Return (clean, error). `data` is a dict of raw strings."""
    clean = {key: str(data.get(key) or "").strip() for key in LIMITS}
    if not clean["to"]:
        return None, "'to' is required"
    if not clean["message"]:
        return None, "'message' is required"
    for key, limit in LIMITS.items():
        if len(clean[key]) > limit:
            return None, f"'{key}' must be at most {limit} characters"
    clean["from"] = clean["from"] or "anonymous"
    return clean, None


def create_app(store=None):
    app = Flask(__name__)
    app.config["STORE"] = store if store is not None else KudosStore()

    def kudos_store():
        return app.config["STORE"]

    @app.get("/healthz")
    def healthz():
        return jsonify(status="ok")

    @app.get("/api/version")
    def version():
        return jsonify(version=VERSION)

    @app.get("/api/kudos")
    def list_kudos():
        return jsonify(kudos_store().all())

    @app.post("/api/kudos")
    def create_kudos():
        data = request.get_json(silent=True)
        if not isinstance(data, dict):
            return jsonify(error="expected a JSON object"), 400
        clean, error = validate(data)
        if error:
            return jsonify(error=error), 400
        return jsonify(kudos_store().add(clean["to"], clean["from"], clean["message"])), 201

    @app.post("/api/kudos/<int:kudos_id>/upvote")
    def upvote_kudos(kudos_id):
        item = kudos_store().upvote(kudos_id)
        if item is None:
            return jsonify(error="not found"), 404
        return jsonify(item)

    @app.get("/api/leaderboard")
    def leaderboard():
        return jsonify(kudos_store().leaderboard())

    @app.post("/kudos")
    def create_kudos_form():
        clean, error = validate(request.form)
        if not error:
            kudos_store().add(clean["to"], clean["from"], clean["message"])
        return redirect(url_for("index", error=error) if error else url_for("index"))

    @app.post("/kudos/<int:kudos_id>/upvote")
    def upvote_kudos_form(kudos_id):
        kudos_store().upvote(kudos_id)
        return redirect(url_for("index"))

    @app.get("/")
    def index():
        return render_template(
            "index.html",
            kudos=kudos_store().all(),
            leaderboard=kudos_store().leaderboard(),
            error=request.args.get("error"),
        )

    return app
