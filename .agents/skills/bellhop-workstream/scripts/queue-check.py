"""Read-only consistency check of the Bellhop .workstreams/ queue.

    python3 -I queue-check.py [QUEUE_DIR]

QUEUE_DIR defaults to .workstreams/ in the main checkout of the current repository.
Prints one line per problem and exits 1 when there is any. It never edits the queue.
"""
import re
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path

ACTIVE = {"claimed", "building", "review", "fixing", "ci", "merged"}
FINISHED = {"installed", "done"}
STALE_AFTER = timedelta(hours=2)
ARCHIVE_AFTER = timedelta(days=1)


def queue_dir():
    if len(sys.argv) > 1:
        return Path(sys.argv[1])
    common = subprocess.check_output(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True).strip()
    return Path(common).parent / ".workstreams"


def front_matter(text):
    m = re.match(r"---\n(.*?)\n---", text, re.S)
    fields = {}
    for line in (m.group(1).splitlines() if m else []):
        key, _, value = line.partition(":")
        fields[key.strip()] = value.strip()
    return fields


def last_log_time(text):
    times = re.findall(r"^- (\d{4}-\d{2}-\d{2} \d{2}:\d{2})", text, re.M)
    return max((datetime.strptime(t, "%Y-%m-%d %H:%M") for t in times), default=None)


def board_rows(board):
    """Rows of the first table, plus rows that appear after the table has ended."""
    rows, stray, in_table, ended = {}, [], False, False
    for n, line in enumerate(board.splitlines(), 1):
        if line.startswith("|"):
            if ended:
                stray.append(n)
            cells = [c.strip() for c in line.strip("|").split("|")]
            if cells and cells[0] not in ("id", "") and not set(cells[0]) <= set("-: "):
                rows[cells[0]] = (n, cells[2] if len(cells) > 2 else "")
            in_table = True
        elif in_table and line.strip():
            ended = True
    return rows, stray


def main():
    q = queue_dir()
    problems = []
    now = datetime.now()
    items = {p.stem: p.read_text() for p in (q / "items").glob("*.md")}
    fields = {k: front_matter(v) for k, v in items.items()}
    claims = {p.name for p in (q / "claims").iterdir() if p.is_dir()} if (q / "claims").is_dir() else set()
    rows, stray = board_rows((q / "BOARD.md").read_text())

    for n in stray:
        problems.append(f"BOARD.md:{n}: row is outside the table (a non-table line splits it); move it up")
    for cid in sorted(claims):
        state = fields.get(cid, {}).get("state")
        if cid not in items:
            problems.append(f"claims/{cid}: no items/{cid}.md (archived?); delete the claim")
        elif state in FINISHED:
            problems.append(f"claims/{cid}: item is {state}; the owner deletes the claim")
        elif not (q / "claims" / cid / "owner.txt").is_file():
            problems.append(f"claims/{cid}: no owner.txt")
        elif state in ACTIVE:
            last = last_log_time(items[cid])
            if last and now - last > STALE_AFTER:
                problems.append(f"claims/{cid}: last log line {last:%H:%M} is over 2 h old; may be taken over (say so in the log)")
    for iid, f in sorted(fields.items()):
        state = f.get("state", "")
        if state in ACTIVE and iid not in claims:
            problems.append(f"items/{iid}.md: state {state} but no claims/{iid}/")
        if iid in rows and state and rows[iid][1].lower() != state.lower():
            problems.append(f"BOARD.md:{rows[iid][0]}: {iid} shows '{rows[iid][1]}', item says '{state}'")
        if state not in FINISHED and iid not in rows:
            problems.append(f"items/{iid}.md: open item ({state or 'no state'}) has no board row")
        updated = f.get("updated", "")
        if state in FINISHED and re.match(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}$", updated):
            if now - datetime.strptime(updated, "%Y-%m-%d %H:%M") > ARCHIVE_AFTER:
                problems.append(f"items/{iid}.md: {state} for over a day; move it to archive/ and drop its board row")
    for rid, (n, _) in sorted(rows.items()):
        if rid not in items:
            problems.append(f"BOARD.md:{n}: row {rid} has no items/{rid}.md")

    print("\n".join(problems) if problems else f"Queue consistent: {len(items)} items, {len(claims)} claims")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
