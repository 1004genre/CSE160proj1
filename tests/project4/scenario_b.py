#!/usr/bin/env python2
"""Run Project 4 scenario B: one client node, two server listeners."""
from concurrent_streams_common import run_scenario


SCENARIO = {
    "servers": ((3, 41), (4, 41)),
    "clients": ((1, 10, 3, 41, 1), (1, 11, 4, 41, 2)),
}


if __name__ == "__main__":
    run_scenario("B", SCENARIO)
