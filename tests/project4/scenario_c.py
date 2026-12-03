#!/usr/bin/env python2
"""Run Project 4 scenario C: same source port on separate client nodes."""
from concurrent_streams_common import run_scenario


SCENARIO = {
    "servers": ((3, 41),),
    "clients": ((1, 10, 3, 41, 1), (4, 10, 3, 41, 2)),
}


if __name__ == "__main__":
    run_scenario("C", SCENARIO, verify_distinct_accepts=True)
