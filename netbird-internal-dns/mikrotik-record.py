#!/usr/bin/env python3
"""Add/update a MikroTik static DNS record reusing netbird-internal-dns auth.

Usage: mikrotik-record.py <name> <address> [--flush]
Executes only the function definitions from sync.py (main() call stripped)
so we never run its full reconcile.
"""
import base64
import sys
from pathlib import Path

SYNC = Path(__file__).resolve().parent / "sync.py"
src = SYNC.read_text()
src = src.rsplit("\nmain()", 1)[0]  # drop the unconditional main() call

ns = {"__name__": "sync_defs", "__file__": str(SYNC)}
exec(compile(src, str(SYNC), "exec"), ns)

mikrotik_credential = ns["mikrotik_credential"]
rest = ns["rest"]


def main():
    name, address = sys.argv[1], sys.argv[2]
    flush = "--flush" in sys.argv
    auth = base64.b64encode(("%s:%s" % mikrotik_credential()).encode()).decode()

    current = {r["name"]: r for r in rest(auth, "/rest/ip/dns/static") if isinstance(r, dict)}
    have = current.get(name)
    if have and have.get("type") == "A" and have.get("address") == address:
        print("unchanged:", name, "->", address)
    elif have:
        rest(auth, "/rest/ip/dns/static/" + have[".id"], "PATCH",
             {"type": "A", "address": address, "ttl": "1h"})
        print("updated:", name, "->", address)
    else:
        rest(auth, "/rest/ip/dns/static", "PUT",
             {"name": name, "type": "A", "address": address, "ttl": "1h"})
        print("created:", name, "->", address)

    if flush:
        print("cache flush:", rest(auth, "/rest/ip/dns/cache/flush", "POST"))


main()
