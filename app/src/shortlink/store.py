"""In-memory storage for the short links.

A dictionary behind a lock. It is not a database: nothing survives a restart,
and two replicas would each keep their own copy. The README says so where it
lists the limits.
"""

import threading


class Link:
    """One shortened link and how many times it was followed."""

    def __init__(self, code, target):
        self.code = code
        self.target = target
        self.hits = 0

    def as_dict(self):
        return {"code": self.code, "target": self.target, "hits": self.hits}


class LinkStore:
    """A thread-safe map from a code to a link."""

    def __init__(self):
        self._links = {}
        self._lock = threading.Lock()

    def add(self, code, target):
        """Store a link. Returns None when the code is already taken."""
        with self._lock:
            if code in self._links:
                return None
            link = Link(code, target)
            self._links[code] = link
            return link

    def get(self, code):
        """Return a link without counting a hit, or None."""
        with self._lock:
            return self._links.get(code)

    def visit(self, code):
        """Return a link and count the hit, or None."""
        with self._lock:
            link = self._links.get(code)
            if link is None:
                return None
            link.hits += 1
            return link

    def count(self):
        with self._lock:
            return len(self._links)

    def total_hits(self):
        with self._lock:
            return sum(link.hits for link in self._links.values())
