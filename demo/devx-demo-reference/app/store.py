"""In-memory storage for kudos (reference solution for both features)."""
import threading
from datetime import datetime, timezone


class KudosStore:
    def __init__(self):
        self._lock = threading.Lock()
        self._items = []
        self._next_id = 1

    def all(self):
        """Kudos, newest first."""
        with self._lock:
            return [dict(item) for item in reversed(self._items)]

    def add(self, to, sender, message):
        with self._lock:
            item = {
                "id": self._next_id,
                "to": to,
                "from": sender,
                "message": message,
                "votes": 0,
                "created_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            }
            self._next_id += 1
            self._items.append(item)
            return dict(item)

    def upvote(self, kudos_id):
        with self._lock:
            for item in self._items:
                if item["id"] == kudos_id:
                    item["votes"] += 1
                    return dict(item)
            return None

    def leaderboard(self, limit=3):
        with self._lock:
            totals = {}
            for item in self._items:
                entry = totals.setdefault(item["to"], {"name": item["to"], "votes": 0, "kudos": 0})
                entry["votes"] += item["votes"]
                entry["kudos"] += 1
        ranked = sorted(totals.values(), key=lambda e: (-e["votes"], e["name"]))
        voted = [e for e in ranked if e["votes"] > 0]
        if len(voted) >= limit:
            return voted[:limit]
        return ranked[:limit]
