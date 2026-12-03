#!/usr/bin/env python2
"""Run one or all independent Project 4 stream scenarios."""
import argparse
import os
import subprocess
import sys


SCENARIO_FILES = {
    "A": "scenario_a.py",
    "B": "scenario_b.py",
    "C": "scenario_c.py",
    "D": "scenario_d.py",
}
SCENARIO_ORDER = ("A", "B", "C", "D")


def main():
    parser = argparse.ArgumentParser(
        description="Run Project 4 concurrent stream socket scenarios")
    parser.add_argument("--scenario", choices=("A", "B", "C", "D", "all"),
                        default="all")
    args = parser.parse_args()

    scenarios = SCENARIO_ORDER if args.scenario == "all" else (
        args.scenario,)
    for name in scenarios:
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                              SCENARIO_FILES[name])
        subprocess.check_call([sys.executable, script])


if __name__ == "__main__":
    main()
