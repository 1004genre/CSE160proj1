#!/usr/bin/env python2
"""Run Project 4 scenario D: close isolation and listener descriptor reuse."""
import re

from concurrent_streams_common import (
    Project4Run,
    accepted_descriptor,
    client_summary_pattern,
    message_check_pattern,
    read_log,
    server_summary_pattern,
    wait_for,
    verify_multi_hop_data,
    verify_route_pings,
)


def run_close_isolation():
    runner = Project4Run(logName="project4-close-isolation.log")
    server, listen_port = 3, 41
    kept = (1, 10, server, listen_port, 1)
    closed = (1, 11, server, listen_port, 2)
    replacement = (4, 12, server, listen_port, 3)
    try:
        verify_route_pings(runner, (kept, replacement))
        runner.cmdStreamServer(server, listen_port)
        for client, source_port, dest, dest_port, tag in (kept, closed):
            runner.cmdStreamClient(client, source_port, dest, dest_port, tag)

        for client, source_port, dest, dest_port, tag in (kept, closed):
            wait_for(
                runner,
                r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
                r"event=STREAM_ESTABLISHED tag={4}".format(
                    client, source_port, dest, dest_port, tag),
                40, "Connection {0}:{1} did not establish".format(
                    client, source_port))
            wait_for(
                runner,
                r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
                r"event=STREAM_ACCEPTED".format(
                    client, source_port, dest, dest_port),
                20, "Server did not accept {0}:{1}".format(
                    client, source_port))

        for client, source_port, dest, dest_port, unused_tag in (kept, closed):
            runner.cmdStreamStart(client, source_port)
        for client, source_port, dest, dest_port, unused_tag in (kept, closed):
            wait_for(
                runner,
                message_check_pattern(
                    client, source_port, dest, dest_port, 1, 256),
                120, "First message failed for {0}:{1}".format(
                    client, source_port))

        before_close = read_log(runner.logPath)
        closed_fd = accepted_descriptor(
            before_close, server, listen_port, closed[0], closed[1])
        runner.cmdStreamClose(
            closed[0], closed[2], closed[1], closed[3])
        wait_for(
            runner,
            client_summary_pattern(
                closed[0], closed[1], closed[2], closed[3]),
            120, "The selected connection did not close")
        wait_for(
            runner,
            server_summary_pattern(
                closed[0], closed[1], closed[2], closed[3]),
            30, "The server did not release the selected connection")

        log = read_log(runner.logPath)
        if re.search(client_summary_pattern(
                kept[0], kept[1], kept[2], kept[3]), log):
            raise RuntimeError("Closing one socket closed the kept connection")

        runner.cmdStreamNextMessage(kept[0], kept[1], 32)
        wait_for(
            runner,
            message_check_pattern(
                kept[0], kept[1], kept[2], kept[3], 2, 32),
            120, "The second short message failed on the kept connection")
        log = read_log(runner.logPath)
        if re.search(client_summary_pattern(
                kept[0], kept[1], kept[2], kept[3], 288), log):
            raise RuntimeError(
                "The kept connection closed after its second message")

        runner.cmdStreamClient(
            replacement[0], replacement[1], replacement[2],
            replacement[3], replacement[4])
        wait_for(
            runner,
            r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
            r"event=STREAM_ESTABLISHED tag={4}".format(
                replacement[0], replacement[1], replacement[2],
                replacement[3], replacement[4]),
            40, "Listener did not accept a replacement client")
        wait_for(
            runner,
            r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
            r"event=STREAM_ACCEPTED".format(
                replacement[0], replacement[1],
                replacement[2], replacement[3]),
            20, "Listener did not accept the replacement connection")
        new_fd = accepted_descriptor(
            read_log(runner.logPath), server, listen_port,
            replacement[0], replacement[1])
        if new_fd != closed_fd:
            raise RuntimeError(
                "The released accepted descriptor was not reused")
        runner.cmdStreamStart(replacement[0], replacement[1])
        wait_for(
            runner,
            message_check_pattern(
                replacement[0], replacement[1], replacement[2],
                replacement[3], 1, 256),
            120, "Replacement client echo failed")
        runner.cmdStreamClose(
            replacement[0], replacement[2],
            replacement[1], replacement[3])
        wait_for(
            runner,
            client_summary_pattern(
                replacement[0], replacement[1],
                replacement[2], replacement[3]),
            120, "Replacement client did not close")
        wait_for(
            runner,
            server_summary_pattern(
                replacement[0], replacement[1],
                replacement[2], replacement[3]),
            30, "Replacement server connection did not close")

        runner.cmdStreamClose(kept[0], kept[2], kept[1], kept[3])
        wait_for(
            runner,
            client_summary_pattern(
                kept[0], kept[1], kept[2], kept[3], 288),
            120, "Kept connection did not close after both messages")
        wait_for(
            runner,
            server_summary_pattern(
                kept[0], kept[1], kept[2], kept[3], 288),
            30, "Kept server connection did not close cleanly")
        verify_multi_hop_data(
            read_log(runner.logPath), ((1, 3), (4, 3)))
        print "PASS: close isolation, second message, and listener reuse"
        print "Detailed TOSSIM output: {0}".format(runner.logPath)
    finally:
        runner.close()


if __name__ == "__main__":
    run_close_isolation()
