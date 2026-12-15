#!/usr/bin/env python3
"""Compare the original query with query.sql for 256 parameter combinations:
8 cities x 4 customer windows x 4 order-day cutoffs x (LIMIT 20 | no limit).
usage: python3 tests/sweep.py <path to slow_report.sql> <path to query.sql> [psql args...]
"""
import re, subprocess, sys

orig_path, new_path, *psql_args = sys.argv[1:]
orig, new = open(orig_path).read(), open(new_path).read()

def variant(sql, city, win, cut, limit):
    sql = sql.replace("'Mumbai'", f"'{city}'")
    sql = sql.replace("INTERVAL '30 days'", f"INTERVAL '{win}'")
    sql = sql.replace("DATE '2026-01-01' - 90", f"DATE '2026-01-01' - {cut}")
    sql, n = re.subn(r"LIMIT\s+20\s*;", f"LIMIT {limit};", sql)
    assert n == 1, "LIMIT not found"
    return sql

def run(sql):
    out = subprocess.run(["psql", "-X", "-At", "-v", "ON_ERROR_STOP=1", *psql_args, "-c", sql],
                         capture_output=True, text=True, check=True)
    return out.stdout

cases = fails = 0
for city in ["Mumbai", "Delhi", "Bengaluru", "Pune", "Chennai", "Hyderabad", "Kolkata", "Ahmedabad"]:
    for win in ["30 days", "90 days", "365 days", "2000 days"]:
        for cut in [90, 1, 400, 0]:
            for limit in ["20", "ALL"]:
                a = run(variant(orig, city, win, cut, limit))
                b = run(variant(new, city, win, cut, limit))
                cases += 1
                assert a.strip(), "original returned nothing"
                if a != b:
                    fails += 1
                    print(f"MISMATCH {city} / {win} / -{cut} / LIMIT {limit}")
print(f"{cases} cases, {fails} mismatches")
