#!/usr/bin/env python2
"""Exercise the Project 4 stream commands and concurrent connection cases."""
import argparse
import os
import re
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
sys.path.insert(0, ROOT)

from run import Project4Run


SCENARIOS = {
    "A": {
        "servers": ((3, 41),),
        "clients": ((1, 10, 3, 41, 1), (1, 11, 3, 41, 2)),
    },
    "B": {
        "servers": ((3, 41), (4, 41)),
        "clients": ((1, 10, 3, 41, 1), (1, 11, 4, 41, 2)),
    },
    "C": {
        "servers": ((3, 41),),
        "clients": ((1, 10, 3, 41, 1), (4, 10, 3, 41, 2)),
    },
}


def read_log(path):
    with open(path, "r") as source:
        return source.read()


def wait_for(runner, pattern, seconds, message):
    matcher = re.compile(pattern)
    for unused in range(seconds):
        runner.runTime(1)
        if matcher.search(read_log(runner.logPath)):
            return
    raise RuntimeError("{0}; see {1}".format(message, runner.logPath))


def client_summary_pattern(client, source_port, server, dest_port):
    return (r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
            r"event=ECHO_CLIENT_SUMMARY sent=256 acked=256 echoed=256 "
            r"mismatches=0 result=OK").format(
                client, source_port, server, dest_port)


def server_summary_pattern(client, source_port, server, dest_port):
    return (r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
            r"event=ECHO_SERVER_SUMMARY received=256 echoed=256 result=OK"
            ).format(client, source_port, server, dest_port)


def verify_interleaving(log, clients):
    first_progress = []
    for client, source_port, server, dest_port, unused_tag in clients:
        pattern = re.compile(
            r"node={0} conn=\d+ {0}:{1}->{2}:{3} event=ECHO_WRITE".format(
                client, source_port, server, dest_port))
        match = pattern.search(log)
        if match is None:
            raise RuntimeError(
                "No producer progress for {0}:{1}->{2}:{3}".format(
                    client, source_port, server, dest_port))
        first_progress.append(match.start())

    summaries = [match.start() for match in re.finditer(
        r"event=ECHO_CLIENT_SUMMARY .*result=OK", log)]
    if not summaries or max(first_progress) >= min(summaries):
        raise RuntimeError(
            "The connections did not both make progress before either completed")


def verify_partial_io_and_pause_fill(log, paused):
    client, source_port, server, dest_port, unused_tag = paused
    client_write = re.compile(
        r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
        r"event=ECHO_WRITE_IO requested=(\d+) accepted=(\d+)".format(
            client, source_port, server, dest_port))
    partial_write = False
    for requested, accepted in client_write.findall(log):
        if 0 < int(accepted) < int(requested):
            partial_write = True
            break
    if not partial_write:
        raise RuntimeError(
            "Scenario A did not observe a positive partial write for "
            "{0}:{1}".format(client, source_port))

    server_read = re.compile(
        r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
        r"event=ECHO_READ_IO capacity=(\d+) read=(\d+)".format(
            client, source_port, server, dest_port))
    if not any(0 < int(read) < int(capacity)
               for capacity, read in server_read.findall(log)):
        raise RuntimeError(
            "Scenario A did not observe a positive partial read for "
            "{0}:{1}".format(client, source_port))

    full_buffer = re.compile(
        r"node={0} conn=\d+ {0}:{1}<-{2}:{3} event=DATA_ACCEPT "
        r".*buffered=128(?:\s|$)".format(server, dest_port, client, source_port))
    if not full_buffer.search(log):
        raise RuntimeError(
            "Scenario A paused receive buffer did not reach 128 bytes for "
            "{0}:{1}".format(client, source_port))


def run_scenario(name, pause_first):
    scenario = SCENARIOS[name]
    log_name = "project4-scenario-{0}.log".format(name.lower())
    runner = Project4Run(logName=log_name)
    try:
        for server, port in scenario["servers"]:
            runner.cmdStreamServer(server, port)
            if not re.search(
                    r"node={0} fd=\d+ event=STREAM_SERVER_LISTEN "
                    r"local={0}:{1}".format(server, port),
                    read_log(runner.logPath)):
                raise RuntimeError(
                    "Stream server did not start on {0}:{1}".format(server, port))

        for client, source_port, server, dest_port, tag in scenario["clients"]:
            runner.cmdStreamClient(client, source_port, server, dest_port, tag)

        for client, source_port, server, dest_port, tag in scenario["clients"]:
            wait_for(
                runner,
                r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
                r"event=STREAM_ESTABLISHED tag={4}".format(
                    client, source_port, server, dest_port, tag),
                40, "Connection {0}:{1}->{2}:{3} did not establish".format(
                    client, source_port, server, dest_port))
            wait_for(
                runner,
                r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
                r"event=STREAM_ACCEPTED".format(
                    client, source_port, server, dest_port),
                20, "Server did not accept {0}:{1}".format(client, source_port))

        paused = scenario["clients"][0] if pause_first else None
        if paused is not None:
            client, source_port, server, dest_port, unused_tag = paused
            runner.cmdStreamConsumerPause(
                server, dest_port, client, source_port)
            wait_for(
                runner,
                r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
                r"event=CONSUMER_PAUSE".format(
                    server, dest_port, client, source_port),
                10, "Could not pause consumer for {0}:{1}".format(
                    client, source_port))

        for client, source_port, unused_server, unused_dest, unused_tag in scenario["clients"]:
            runner.cmdStreamStart(client, source_port)

        if paused is not None:
            other = scenario["clients"][1]
            client, source_port, server, dest_port, unused_tag = other
            wait_for(runner, client_summary_pattern(
                client, source_port, server, dest_port), 120,
                "Unpaused connection did not complete during the paused transfer")
            wait_for(runner, server_summary_pattern(
                client, source_port, server, dest_port), 30,
                "Server did not verify the unpaused connection")
            log = read_log(runner.logPath)
            paused_client, paused_port, paused_server, paused_dest, unused_tag = paused
            if re.search(client_summary_pattern(
                    paused_client, paused_port, paused_server, paused_dest), log):
                raise RuntimeError("Paused connection completed before resume")
            runner.cmdStreamConsumerResume(
                paused_server, paused_dest, paused_client, paused_port)

        for client, source_port, server, dest_port, unused_tag in scenario["clients"]:
            wait_for(runner, client_summary_pattern(
                client, source_port, server, dest_port), 120,
                "Client echo failed for {0}:{1}".format(client, source_port))
            wait_for(runner, server_summary_pattern(
                client, source_port, server, dest_port), 30,
                "Server echo failed for {0}:{1}".format(client, source_port))

        log = read_log(runner.logPath)
        verify_interleaving(log, scenario["clients"])
        if name == "A":
            verify_partial_io_and_pause_fill(log, paused)
            accepted = re.findall(
                r"node=3 fd=(\d+) conn=3:41->1:(?:10|11) "
                r"event=STREAM_ACCEPTED", log)
            if len(set(accepted)) != 2:
                raise RuntimeError(
                    "Scenario A did not use two distinct accepted descriptors")
        print "PASS: scenario {0} concurrent stream echo".format(name)
        print "Detailed TOSSIM output: {0}".format(runner.logPath)
    finally:
        runner.close()


def main():
    parser = argparse.ArgumentParser(
        description="Run Project 4 concurrent stream socket scenarios")
    parser.add_argument("--scenario", choices=("A", "B", "C", "all"),
                        default="all")
    args = parser.parse_args()
    if args.scenario == "all":
        script = os.path.abspath(__file__)
        for name in ("A", "B", "C"):
            subprocess.check_call(
                [sys.executable, script, "--scenario", name])
        return
    run_scenario(args.scenario, pause_first=(args.scenario == "A"))


if __name__ == "__main__":
    main()
