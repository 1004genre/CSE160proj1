#!/usr/bin/env python2
"""Run two tagged Project 4 text echo connections."""
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
sys.path.insert(0, ROOT)

from TestSim import TestSim
from concurrent_streams_common import verify_multi_hop_data


def read_log(path):
    with open(path, "r") as source:
        return source.read()


def wait_for(sim, output, path, pattern, seconds, message):
    matcher = re.compile(pattern)
    for unused in range(seconds):
        sim.runTime(1)
        output.flush()
        if matcher.search(read_log(path)):
            return
    raise RuntimeError("{0}; see {1}".format(message, path))


def main():
    log_dir = os.path.join(ROOT, "logs")
    if not os.path.isdir(log_dir):
        os.makedirs(log_dir)
    log_path = os.path.join(log_dir, "project4-text-echo.log")
    output = open(log_path, "w")
    sim = TestSim(1)
    sim.loadTopo("p3_midreview.topo")
    sim.loadNoise("no_noise.txt")
    sim.bootAll()
    for channel in (sim.COMMAND_CHANNEL, sim.ROUTING_CHANNEL,
                    sim.PROJECT4_APP_CHANNEL):
        sim.addChannel(channel, output)

    sim.runTime(30)
    for client in (1, 2):
        sim.ping(client, 3, "project4-text-route-{0}".format(client))
        wait_for(
            sim, output, log_path,
            r"Node {0} received ping reply from 3 seq \d+".format(client),
            15, "route ping failed from node {0} to node 3".format(client))

    sim.cmdStreamServer(3, 80)
    sim.runTime(1)
    sim.cmdStreamClient(1, 81, 3, 80, 1)
    sim.runTime(1)
    sim.cmdStreamClient(2, 82, 3, 80, 2)

    for client, port, tag in ((1, 81, 1), (2, 82, 2)):
        wait_for(
            sim, output, log_path,
            r"node={0} fd=\d+ conn={0}:{1}->3:80 "
            r"event=STREAM_ESTABLISHED tag={2}".format(client, port, tag),
            30, "client {0}:{1} did not establish".format(client, port))

    sim.cmdStreamStart(1, 81)
    sim.runTime(1)
    sim.cmdStreamStart(2, 82)

    for client, port in ((1, 81), (2, 82)):
        wait_for(
            sim, output, log_path,
            r"node={0} fd=\d+ conn={0}:{1}->3:80 "
            r"event=ECHO_MESSAGE_CHECK message=1 sent=256 echoed=256 "
            r"totalSent=256 totalEchoed=256 mismatches=0 result=OK".format(
                client, port),
            120, "client {0}:{1} echo failed".format(client, port))

    for client, port in ((1, 81), (2, 82)):
        sim.closeTestClient(client, 3, port, 80)
        sim.runTime(1)

    for client, port in ((1, 81), (2, 82)):
        wait_for(
            sim, output, log_path,
            r"node={0} fd=\d+ conn={0}:{1}->3:80 event=ECHO_CLIENT_SUMMARY "
            r"sent=256 acked=256 echoed=256 mismatches=0 result=OK".format(
                client, port),
            120, "client {0}:{1} close failed".format(client, port))
        wait_for(
            sim, output, log_path,
            r"node=3 fd=\d+ conn=3:80->{0}:{1} event=ECHO_SERVER_SUMMARY "
            r"received=256 echoed=256 result=OK".format(client, port),
            120, "server echo failed for {0}:{1}".format(client, port))

    verify_multi_hop_data(read_log(log_path), ((1, 3),))
    output.close()
    print "PASS: two clients sent and checked 256-byte text echoes"
    print "Detailed TOSSIM output: {0}".format(log_path)


if __name__ == "__main__":
    main()
