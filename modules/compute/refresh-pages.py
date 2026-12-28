#!/usr/bin/env python3
"""Fill the nginx page cache before the crawlers do, and replace changed pages.

A page that is not in the cache wakes the Neon compute for five minutes.  The
crawlers ask for a different page each time, so the compute never slept.  This
job walks the site as a crawler does: it starts at the sitemap and follows the
links.  So it finds what a crawler can find, old versions included.

Two kinds of page, in one walk:

* **In scope** (the deploy changed it): the job asks nginx for a new copy.  The
  old copy answers readers until the new one is stored.
* **Not in scope**: a normal request.  If the page is in the cache, this runs no
  Django and reads no row.  If it is missing, nginx stores it.

At the end, the job deletes each old copy in scope that the walk did not reach.

The scope is ``all``, ``none``, or paths with commas: ``/,/compare/*``.  A scope
stays in PENDING until a walk completes.  So a deploy that stops this job does
not lose the pages that the job had not replaced yet.

Runs on the VM host, which has python3 but no packages: standard library only.
"""

import argparse
import collections
import html
import http.client
import os
import re
import ssl
import subprocess
import sys
import time
from urllib.parse import quote, urljoin, urlsplit

PENDING = "/home/codechroniclenet/pages-to-refresh"
SERVICE = "cc-pages.service"
NGINX = "codechroniclenet-nginx"
CACHE_DIR = "/var/cache/nginx/pages"
MARKER = "/tmp/pages-refresh-start"

#: The app writes no page view for this agent (telemetry/events.py in the app).
USER_AGENT = "CodeChronicle-page-refresh"

#: The surfaces that nginx keeps.  The single pages come from the sitemap.
CRAWLED_PREFIXES = ("/provision/", "/regulation/", "/edition/", "/compare/")
#: Login redirects and page fragments.  nginx does not keep them.
SKIPPED = re.compile(r"/(print|text)/$")
START: "tuple[str, ...]" = ("/", "/about/", "/sitemap.xml")

#: Two gunicorn workers serve everybody on a shared core.  One request at a time
#: with a pause leaves the other worker for the readers.
PAUSE_SECONDS = 0.25
RETRY_SECONDS = (10, 30, 60)
READY_TIMEOUT_SECONDS = 900
MAX_FAILURES_IN_A_ROW = 5
#: A stop for a link loop.  The free corpus is about 5,000 pages.
MAX_PAGES = 15000


def in_scope(path, scope):
    """Say if a path, with or without a query, is one that the scope names."""
    path = path.split("?", 1)[0]
    return any(
        entry == "all"
        or entry == path
        or (entry.endswith("*") and path.startswith(entry[:-1]))
        for entry in scope
    )


def is_crawled(path):
    """Say if a link on a page leads to a page that nginx can keep."""
    bare, _, query = path.partition("?")
    if SKIPPED.search(bare) or not bare.startswith(CRAWLED_PREFIXES):
        return False
    # /compare/ is the only page that its query selects.
    return not query or bare == "/compare/"


def links(path, body, host):
    """The paths on this host that a page or a sitemap names."""
    is_sitemap = path.endswith(".xml")
    pattern = r"<loc>([^<]+)" if is_sitemap else r"""<a\b[^>]*?\shref=["']([^"']+)"""
    for raw in re.findall(pattern, body):
        parts = urlsplit(urljoin("https://%s%s" % (host, path), html.unescape(raw.strip())))
        if parts.scheme not in ("http", "https") or parts.netloc != host:
            continue
        found = parts.path + ("?" + parts.query if parts.query else "")
        if is_sitemap or is_crawled(found):
            # As a browser sends it: "Part 1" in a link becomes "Part%201".
            yield quote(found, safe="/?&=%:+,;@!$'()*~")


class Site:
    """nginx on this machine, asked as if from the public address."""

    def __init__(self, host):
        self.host = host
        self.connection = None

    def get(self, path, refresh=False):
        """Return (status, body, cache status).  Retry when the app is busy."""
        for wait in (*RETRY_SECONDS, None):
            try:
                status, body, cache = self._once(path, refresh)
            except (OSError, http.client.HTTPException) as error:
                self.connection = None
                status, body, cache = 0, "", str(error)
            if 0 < status < 500 or wait is None:
                return status, body, cache
            time.sleep(wait)

    def _once(self, path, refresh):
        if self.connection is None:
            # The certificate is for Cloudflare, and the address is loopback.
            context = ssl._create_unverified_context()
            self.connection = http.client.HTTPSConnection(
                "127.0.0.1", timeout=90, context=context
            )
        headers = {"Host": self.host, "User-Agent": USER_AGENT}
        if refresh:
            headers["X-Page-Refresh"] = "1"
        self.connection.request("GET", path, headers=headers)
        response = self.connection.getresponse()
        body = response.read().decode("utf-8", "replace")
        return response.status, body, response.getheader("X-Page-Cache", "")


def nginx(*command):
    return subprocess.run(
        ["docker", "exec", NGINX, *command], check=True, capture_output=True, text=True,
        errors="replace",
    ).stdout


def wait_until_ready(site):
    """A new container needs minutes to start."""
    deadline = time.monotonic() + READY_TIMEOUT_SECONDS
    while time.monotonic() < deadline:
        try:
            if site._once("/api/health", False)[0] == 200:
                return
        except (OSError, http.client.HTTPException):
            pass
        site.connection = None
        time.sleep(10)
    sys.exit("The app did not become ready")


def walk(site, scope):
    """Visit each page one time.  Return False if the app stopped answering."""
    queue = collections.deque(START)
    seen = set(START)
    counts = collections.Counter()
    failures = 0
    while queue:
        path = queue.popleft()
        status, body, cache = site.get(path, refresh=in_scope(path, scope))
        counts["%s %s" % (status, cache or "not kept")] += 1
        if status == 0 or status >= 500:
            failures += 1
            print("FAILED %s %s" % (status, path), flush=True)
            # Neighbour pages can share one fault, so a series of failures is a
            # reason to stop only when the app itself does not answer.
            if failures >= MAX_FAILURES_IN_A_ROW and site.get("/api/health")[0] != 200:
                return False
        else:
            failures = 0
        if status == 200:
            for found in links(path, body, site.host):
                if found not in seen and len(seen) < MAX_PAGES:
                    seen.add(found)
                    queue.append(found)
        if cache != "HIT":
            time.sleep(PAUSE_SECONDS)
    print("%d pages: %s" % (len(seen), dict(counts)), flush=True)
    if len(seen) >= MAX_PAGES:
        print("WARNING: stopped at MAX_PAGES", flush=True)
    return True


def delete_old_copies(scope):
    """Delete the copies in scope that are older than the start of the walk."""
    if not scope:
        return
    # Each cache file has a text line with its key: "KEY: https<host><path>".
    # xargs -r runs nothing on an empty list.  The last command is not grep,
    # because grep fails when no line matches.
    listing = nginx(
        "sh", "-c",
        "find %s -type f ! -newer %s | xargs -r grep -m1 -H '^KEY: https' | cat"
        % (CACHE_DIR, MARKER),
    )
    old = []
    for line in listing.splitlines():
        name, _, key = line.partition(":KEY: https")
        if name.startswith(CACHE_DIR + "/") and in_scope(key[key.find("/"):], scope):
            old.append(name)
    for start in range(0, len(old), 200):
        nginx("rm", "-f", "--", *old[start:start + 200])
    print("deleted %d old copies" % len(old), flush=True)


def read_pending():
    try:
        with open(PENDING, encoding="utf-8") as file:
            return file.read()
    except FileNotFoundError:
        return ""


def request(scope):
    """Add a scope to the pending ones, then start the job from the beginning."""
    entries = [e for e in scope.split(",") if e != "none"]
    if not all(re.fullmatch(r"all|/[A-Za-z0-9/_.-]*\*?", e) for e in entries):
        sys.exit("The scope must be all, none, or paths with commas: %r" % scope)
    with open(PENDING, "a", encoding="utf-8") as file:
        file.writelines(entry + "\n" for entry in entries)
    # A job that failed too often refuses a start until this clears the count.
    subprocess.run(["systemctl", "reset-failed", SERVICE], check=False, capture_output=True)
    subprocess.run(["systemctl", "restart", "--no-block", SERVICE], check=True)


def run(host):
    site = Site(host)
    wait_until_ready(site)
    pending = read_pending()
    scope = set(pending.split())
    print("scope: %s" % (sorted(scope) or "none"), flush=True)
    nginx("touch", MARKER)
    # The find in the nginx image compares whole seconds.  Without this wait, the
    # first new copies look as old as the marker, and the job deletes them.
    time.sleep(2)
    if not walk(site, scope):
        sys.exit("The app stopped answering.  The scope stays pending.")
    delete_old_copies(scope)
    # A request that arrived after the read is still to do.
    if pending and read_pending() == pending:
        os.remove(PENDING)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--request", metavar="SCOPE", help="add a scope and start the job")
    group.add_argument("--run", metavar="HOST", help="walk the site now (the service does this)")
    args = parser.parse_args()
    if args.request is not None:
        request(args.request)
    else:
        run(args.run)


if __name__ == "__main__":
    main()
