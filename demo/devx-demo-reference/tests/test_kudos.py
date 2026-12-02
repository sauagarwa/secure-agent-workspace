import pytest

from app import create_app


@pytest.fixture
def client():
    app = create_app()
    app.config["TESTING"] = True
    return app.test_client()


def give(client, to="Ana", message="Thanks for the review", sender=None):
    body = {"to": to, "message": message}
    if sender is not None:
        body["from"] = sender
    return client.post("/api/kudos", json=body)


# Feature 1: give kudos

def test_create_kudos(client):
    response = give(client, sender="Raj")
    assert response.status_code == 201
    item = response.get_json()
    assert item["id"] == 1
    assert item["to"] == "Ana"
    assert item["from"] == "Raj"
    assert item["votes"] == 0
    assert item["created_at"].endswith("+00:00")


def test_from_defaults_to_anonymous_and_trims(client):
    item = give(client, to="  Ana  ", message="  hi  ").get_json()
    assert item["from"] == "anonymous"
    assert item["to"] == "Ana"
    assert item["message"] == "hi"


def test_list_newest_first(client):
    give(client, to="Ana")
    give(client, to="Bo")
    names = [k["to"] for k in client.get("/api/kudos").get_json()]
    assert names == ["Bo", "Ana"]


@pytest.mark.parametrize("body", [
    {"message": "hi"},
    {"to": "Ana"},
    {"to": "   ", "message": "hi"},
    {"to": "Ana", "message": "x" * 281},
    {"to": "A" * 41, "message": "hi"},
    {"to": "Ana", "from": "B" * 41, "message": "hi"},
])
def test_validation(client, body):
    response = client.post("/api/kudos", json=body)
    assert response.status_code == 400
    assert "error" in response.get_json()


def test_non_object_json_is_rejected(client):
    assert client.post("/api/kudos", json=["x"]).status_code == 400


def test_message_is_escaped_on_page(client):
    give(client, message="<script>alert(1)</script>")
    page = client.get("/").data
    assert b"<script>alert(1)</script>" not in page
    assert b"&lt;script&gt;" in page


def test_form_post_redirects(client):
    response = client.post("/kudos", data={"to": "Ana", "message": "hi"})
    assert response.status_code == 302
    assert b"Ana" in client.get("/").data


# Feature 2: upvotes and leaderboard

def test_upvote(client):
    give(client)
    response = client.post("/api/kudos/1/upvote")
    assert response.status_code == 200
    assert response.get_json()["votes"] == 1


def test_upvote_unknown(client):
    response = client.post("/api/kudos/99/upvote")
    assert response.status_code == 404
    assert response.get_json() == {"error": "not found"}


def test_leaderboard_order_and_ties(client):
    for name in ["Cy", "Bo", "Ana", "Dee"]:
        give(client, to=name)
    # ids: Cy=1, Bo=2, Ana=3, Dee=4
    for kudos_id in [1, 2, 3, 3]:
        client.post(f"/api/kudos/{kudos_id}/upvote")
    board = client.get("/api/leaderboard").get_json()
    assert [e["name"] for e in board] == ["Ana", "Bo", "Cy"]
    assert board[0] == {"name": "Ana", "votes": 2, "kudos": 1}


def test_leaderboard_includes_zero_votes_when_few_voted(client):
    give(client, to="Ana")
    give(client, to="Bo")
    client.post("/api/kudos/2/upvote")
    board = client.get("/api/leaderboard").get_json()
    assert [e["name"] for e in board] == ["Bo", "Ana"]
