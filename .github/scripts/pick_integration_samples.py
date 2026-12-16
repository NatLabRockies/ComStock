"""Pick a few buildings from a ComStock sample for the CI integration tests.

The integration-samples job samples the full test bucket file, then runs this on the sampled
buildstock.csv to pick the buildings the integration tests simulate. Rows are picked greedily to
cover as many values of the --columns as the row count allows, in priority order: each step takes
the row adding the most new values of the first column, then of the second, and so on. Remaining
ties go to the earlier row, so the same input always gives the same picks.

With --previous (the committed integration sample), its buildings are kept first, so a change in the
TSVs shows up as changed characteristics of the same buildings rather than a new set of buildings.
A previous building is kept only if its bucket columns still match, since a building ID names a
different bucket row once the bucket file changes. Delete the committed sample to pick afresh.

Backup approach, if sampling the full bucket file takes too long: run this on the bucket file itself
with --renumber and --columns building_type hvac_system_type, then sample only the picked rows by
passing the output to tsv_sampling.py with -p and n_samples equal to its row count.
"""

import argparse
import csv
from pathlib import Path

DEFAULT_COLUMNS = ["building_type", "hvac_system_type", "heating_fuel", "climate_zone_ashrae_2006"]
# The columns of a bucket definition file, which fix each building ID's bucket.
BUCKET_COLUMNS = ["sampling_region", "building_type", "size_bin", "heating_fuel", "hvac_system_type"]


def read_rows(path: Path) -> tuple[list[str], list[dict]]:
    with path.open(newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        return list(reader.fieldnames), list(reader)


def kept_previous(rows: list[dict], previous: list[dict]) -> list[dict]:
    """Return the rows whose Building ID is in previous and whose bucket columns still match it."""
    by_id = {row["Building"]: row for row in rows}
    kept = []
    for old in previous:
        new = by_id.get(old["Building"])
        if new and all(new.get(c) == old.get(c) for c in BUCKET_COLUMNS if c in old):
            kept.append(new)
    return kept


def pick_rows(rows: list[dict], n_rows: int, columns: list[str], keep: list[dict]) -> list[dict]:
    """Return n_rows rows: those in keep (up to n_rows), then greedy picks covering the columns."""
    if n_rows > len(rows):
        raise SystemExit(f"Asked for {n_rows} rows, but the input has only {len(rows)}")
    missing = [c for c in columns if c not in rows[0]]
    if missing:
        raise SystemExit(f"Input has no column(s) {', '.join(missing)}")
    picked = keep[:n_rows]
    covered = {(c, row[c]) for row in picked for c in columns}
    picked_ids = {row["Building"] for row in picked}
    remaining = [row for row in rows if row["Building"] not in picked_ids]
    while len(picked) < n_rows:
        best = max(
            range(len(remaining)),
            key=lambda i: (tuple(int((c, remaining[i][c]) not in covered) for c in columns), -i),
        )
        row = remaining.pop(best)
        covered.update((c, row[c]) for c in columns)
        picked.append(row)
    return picked


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("input", type=Path, help="Sampled buildstock.csv (or bucket file) to pick from")
    parser.add_argument("output", type=Path, help="CSV to write the picked rows to")
    parser.add_argument("-n", "--n_rows", type=int, required=True, help="Number of rows to pick")
    parser.add_argument("--columns", nargs="+", default=DEFAULT_COLUMNS, help="Columns to cover, in priority order")
    parser.add_argument("--previous", type=Path, help="Earlier picks to keep where they still match")
    parser.add_argument("--renumber", action="store_true", help="Number the picked rows 1 to n (for a bucket file)")
    args = parser.parse_args()

    fieldnames, rows = read_rows(args.input)
    keep = []
    if args.previous and args.previous.is_file():
        _, previous = read_rows(args.previous)
        keep = kept_previous(rows, previous)
        print(f"Keeping {len(keep[:args.n_rows])} of {len(previous)} buildings from {args.previous}")

    picked = pick_rows(rows, args.n_rows, args.columns, keep)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames, lineterminator="\n")
        writer.writeheader()
        for number, row in enumerate(picked, 1):
            writer.writerow({**row, "Building": number} if args.renumber else row)

    for row in picked:
        print(f"Building {row['Building']}: " + ", ".join(f"{c}={row[c]}" for c in args.columns))


if __name__ == "__main__":
    main()
