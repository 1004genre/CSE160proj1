#!/usr/bin/env python2
"""Shared helpers for the Project 4 concurrent stream tests."""
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
sys.path.insert(0, ROOT)

from run import Project4Run


def read_log(path):
    with open(path, "r") as source:
        return source.read()


def wait_for(runner, pattern, seconds, message):
    # Advance simulated time in short steps while waiting for one event.
    matcher = re.compile(pattern)
    for unused in range(seconds):
        runner.runTime(1)
        if matcher.search(read_log(runner.logPath)):
            return
    raise RuntimeError("{0}; see {1}".format(message, runner.logPath))


def client_summary_pattern(client, source_port, server, dest_port, total=256):
    # Require exact send, ACK, echo, and mismatch totals for this tuple.
    return (r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
            r"event=ECHO_CLIENT_SUMMARY sent={4} acked={4} echoed={4} "
            r"mismatches=0 result=OK").format(
                client, source_port, server, dest_port, total)


def server_summary_pattern(client, source_port, server, dest_port, total=256):
    return (r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
            r"event=ECHO_SERVER_SUMMARY received={4} echoed={4} result=OK"
            ).format(client, source_port, server, dest_port, total)


def message_check_pattern(client, source_port, server, dest_port,
                          message, length):
    return (r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
            r"event=ECHO_MESSAGE_CHECK message={4} sent={5} echoed={5} "
            r".*mismatches=0 result=OK").format(
                client, source_port, server, dest_port, message, length)


def accepted_descriptor(log, server, listen_port, client, source_port):
    # Capture the server's descriptor to check accept and later reuse.
    match = re.search(
        r"node={0} fd=(\d+) conn={0}:{1}->{2}:{3} "
        r"event=STREAM_ACCEPTED".format(
            server, listen_port, client, source_port),
        log)
    if match is None:
        raise RuntimeError(
            "No accepted descriptor was logged for {0}:{1}".format(
                client, source_port))
    return int(match.group(1))


def verify_route_pings(runner, clients):
    checked = set()
    # Check each client/server route once before testing transport.
    for client, source_port, server, dest_port, unused_tag in clients:
        pair = (client, server)
        if pair in checked:
            continue
        checked.add(pair)
        runner.sim.ping(client, server, "project4-route-{0}-{1}".format(
            client, server))
        wait_for(
            runner,
            r"Node {0} received ping reply from {1} seq \d+".format(
                client, server),
            15, "Route ping failed from node {0} to node {1}".format(
                client, server))


def verify_multi_hop_data(log, connections):
    # Require a forwarded data packet in both directions for every route.
    for client, server in connections:
        for source, destination in ((client, server), (server, client)):
            pattern = (
                r"Node 2 Routing Packet - src: {0}, dest: {1}, "
                r"seq: \d+, next hop: {1}, cost: \d+"
            ).format(source, destination)
            if not re.search(pattern, log):
                raise RuntimeError(
                    "No multi-hop forwarding evidence for {0}->{1}".format(
                        source, destination))


def verify_interleaving(log, clients):
    first_progress = []
    # Each client must start writing before any client finishes.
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
    # Confirm the app sees a positive short write and retries its suffix.
    partial_write = False
    for requested, accepted in client_write.findall(log):
        if 0 < int(accepted) < int(requested):
            partial_write = True
            break
    if not partial_write:
        raise RuntimeError(
            "Scenario A did not observe a positive partial write for "
            "{0}:{1}".format(client, source_port))

    # A socket read may also return less than its supplied capacity.
    server_read = re.compile(
        r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
        r"event=ECHO_READ_IO capacity=(\d+) read=(\d+)".format(
            client, source_port, server, dest_port))
    if not any(0 < int(read) < int(capacity)
               for capacity, read in server_read.findall(log)):
        raise RuntimeError(
            "Scenario A did not observe a positive partial read for "
            "{0}:{1}".format(client, source_port))

    # Pausing one reader must fill only that connection's receive buffer.
    full_buffer = re.compile(
        r"node={0} conn=\d+ {0}:{1}<-{2}:{3} event=DATA_ACCEPT "
        r".*buffered=128(?:\s|$)".format(server, dest_port, client, source_port))
    if not full_buffer.search(log):
        raise RuntimeError(
            "Scenario A paused receive buffer did not reach 128 bytes for "
            "{0}:{1}".format(client, source_port))


def run_scenario(name, scenario, pause_first=False,
                 verify_partial_io=False, verify_distinct_accepts=False):
    # Start one clean simulation for the selected endpoint arrangement.
    log_name = "project4-scenario-{0}.log".format(name.lower())
    runner = Project4Run(logName=log_name)
    try:
        verify_route_pings(runner, scenario["clients"])
        # Start each listener before asking any client to connect.
        for server, port in scenario["servers"]:
            runner.cmdStreamServer(server, port)
            if not re.search(
                    r"node={0} fd=\d+ event=STREAM_SERVER_LISTEN "
                    r"local={0}:{1}".format(server, port),
                    read_log(runner.logPath)):
                raise RuntimeError(
                    "Stream server did not start on {0}:{1}".format(server, port))

        # Prepare every client, then wait for handshake and accept events.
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

        # Start producers only after the test has confirmed all accepts.
        for client, source_port, unused_server, unused_dest, unused_tag in scenario["clients"]:
            runner.cmdStreamStart(client, source_port)

        if paused is not None:
            other = scenario["clients"][1]
            client, source_port, server, dest_port, unused_tag = other
            wait_for(runner, message_check_pattern(
                client, source_port, server, dest_port, 1, 256), 120,
                "Unpaused connection did not complete during the paused transfer")
            log = read_log(runner.logPath)
            paused_client, paused_port, paused_server, paused_dest, unused_tag = paused
            if re.search(message_check_pattern(
                    paused_client, paused_port, paused_server, paused_dest,
                    1, 256), log):
                raise RuntimeError("Paused connection completed before resume")
            runner.cmdStreamConsumerResume(
                paused_server, paused_dest, paused_client, paused_port)

        # Close only after each full message has been checked.
        for client, source_port, server, dest_port, unused_tag in scenario["clients"]:
            wait_for(runner, message_check_pattern(
                client, source_port, server, dest_port, 1, 256), 120,
                "Client message failed for {0}:{1}".format(client, source_port))

        for client, source_port, server, dest_port, unused_tag in scenario["clients"]:
            runner.cmdStreamClose(client, server, source_port, dest_port)

        for client, source_port, server, dest_port, unused_tag in scenario["clients"]:
            wait_for(runner, client_summary_pattern(
                client, source_port, server, dest_port), 120,
                "Client close failed for {0}:{1}".format(client, source_port))
            wait_for(runner, server_summary_pattern(
                client, source_port, server, dest_port), 30,
                "Server echo failed for {0}:{1}".format(client, source_port))

        log = read_log(runner.logPath)
        verify_interleaving(log, scenario["clients"])
        verify_multi_hop_data(
            log, list(set((client, server) for
                          client, unused_port, server, unused_dest, unused_tag
                          in scenario["clients"])))
        if verify_partial_io:
            verify_partial_io_and_pause_fill(log, paused)
        if verify_distinct_accepts:
            accepted = [
                accepted_descriptor(
                    log, server, dest_port, client, source_port)
                for client, source_port, server, dest_port, unused_tag
                in scenario["clients"]
            ]
            if len(set(accepted)) != len(accepted):
                raise RuntimeError(
                    "Scenario A did not use two distinct accepted descriptors")
        print "PASS: scenario {0} concurrent stream echo".format(name)
        print "Detailed TOSSIM output: {0}".format(runner.logPath)
    finally:
        runner.close()
