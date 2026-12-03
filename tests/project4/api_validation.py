#!/usr/bin/env python2
"""Verify Project 4 socket API error, readiness, and capacity results."""
from concurrent_streams_common import (
    Project4Run,
    client_summary_pattern,
    message_check_pattern,
    read_log,
    server_summary_pattern,
    verify_multi_hop_data,
    verify_route_pings,
    wait_for,
)


def main():
    runner = Project4Run(logName="project4-api-validation.log")
    client, source_port = 1, 10
    server, listen_port = 3, 41
    try:
        endpoints = ((client, source_port, server, listen_port, 1),)
        verify_route_pings(runner, endpoints)
        runner.cmdStreamServer(server, listen_port)
        runner.cmdSocketApiValidation(server)

        for check in (
                "accept-would-block",
                "read-invalid-descriptor",
                "bind-occupied-port",
                "release-bind-probe",
                "socket-table-full",
                "socket-table-capacity",
                "release-after-exhaustion"):
            wait_for(
                runner,
                r"event=SOCKET_API_CHECK check={0} result=PASS".format(check),
                5, "Socket API validation failed: {0}".format(check))

        runner.cmdStreamClient(client, source_port, server, listen_port, 1)
        wait_for(
            runner,
            r"node={0} fd=\d+ conn={0}:{1}->{2}:{3} "
            r"event=STREAM_ESTABLISHED tag=1".format(
                client, source_port, server, listen_port),
            40, "Validation client did not establish")
        wait_for(
            runner,
            r"node={2} fd=\d+ conn={2}:{3}->{0}:{1} "
            r"event=STREAM_ACCEPTED".format(
                client, source_port, server, listen_port),
            20, "Validation server did not accept the client")
        wait_for(
            runner,
            r"event=SOCKET_API_CHECK check=read-open-empty-would-block "
            r"result=PASS",
            5, "read() on an open empty socket did not return would-block")

        runner.cmdStreamStart(client, source_port)
        wait_for(
            runner,
            message_check_pattern(
                client, source_port, server, listen_port, 1, 256),
            120, "Validation echo failed")
        runner.cmdStreamClose(client, server, source_port, listen_port)
        wait_for(
            runner,
            r"event=SOCKET_API_CHECK check=read-after-close-eof result=PASS",
            30, "read() after peer close and drain did not return EOF")
        wait_for(
            runner,
            client_summary_pattern(
                client, source_port, server, listen_port),
            120, "Validation client did not close cleanly")
        wait_for(
            runner,
            server_summary_pattern(
                client, source_port, server, listen_port),
            30, "Validation server did not close cleanly")
        verify_multi_hop_data(read_log(runner.logPath), ((client, server),))
        print "PASS: socket API would-block, EOF, invalid descriptor, bind, and capacity checks"
        print "Detailed TOSSIM output: {0}".format(runner.logPath)
    finally:
        runner.close()


if __name__ == "__main__":
    main()
