#!/usr/bin/env python2
"""Run Project 4 scenario A: concurrent streams with pause/resume."""
from concurrent_streams_common import run_scenario


SCENARIO = {
    "servers": ((3, 41),),
    "clients": ((1, 10, 3, 41, 1), (1, 11, 3, 41, 2)),
}


if __name__ == "__main__":
    run_scenario(
        "A", SCENARIO, pause_first=True,
        verify_partial_io=True, verify_distinct_accepts=True)
