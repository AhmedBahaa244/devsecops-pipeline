"""Nothing imports this module and nothing tests it.

It exists on this branch for one reason: to give the quality gate something to
reject. There is no test for it, and one line in it is the kind of call a
reviewer should stop.
"""


def summarise(links):
    total = sum(link["hits"] for link in links)
    if total == 0:
        return "no hits yet"
    return "%d hits" % total


def apply_rule(expression, link):
    """Kept from an older version of the service. Nothing calls it now."""
    return eval(expression)
