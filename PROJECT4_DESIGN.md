# Project 4 design notes

## Socket identity and capacity

The transport table has 10 entries. Each entry is both a local descriptor and
one socket or connection record, and each connection record owns its send and
receive buffers. A server needs three entries for one listener and two
accepted connections.

A listener can have two handshakes in progress or two completed connections
waiting for `accept()`. The transport records the owning listener on each
incoming connection. Handshakes use the `SYN_RCVD` state; completed connections
waiting for `accept()` use `ESTABLISHED` with `accepted` set to false. `accept()`
returns one ready record and marks it accepted. It returns `SOCKET_NONE` when no
connection is ready. The listener remains active.

If the backlog is full or the transport table has no free entry, a new SYN is
rejected. Existing records are left unchanged. Incoming packets are matched by
local address and port and remote address and port, so accepted connections
can share a server port when their peers differ.

An explicit bind fails if another allocated socket already owns the same local
address and port. Accepted connections inherit the listener's local endpoint;
they do not bind again.

## Results and connection events

`connect()` returns `SOCKET_OK` when it starts setup. The later
`connectionEstablished` or `connectionFailed` event reports the handshake
result. `accept()` returns `SOCKET_WOULD_BLOCK` at once when no connection is
ready. It does not wait for network events.

Socket commands use named results for invalid descriptors, invalid state,
invalid addresses, address conflicts, missing resources, connection failure,
and would-block. `write()` and `read()` return a positive byte count when they
move data. They return `SOCKET_WOULD_BLOCK` when they cannot make progress;
`read()` returns `SOCKET_EOF` after peer close and buffered bytes are drained.
`socket()` returns `SOCKET_NO_RESOURCES` when the descriptor table is full.

For positive capacities, a zero result from `read()` means EOF. A zero-length
read or write returns zero without implying EOF. A read from an open connection
with no data returns `SOCKET_WOULD_BLOCK`.

## Closing sockets

Closing a connected socket stops new writes and asks the transport to send all
accepted data before its FIN. The application can keep reading buffered input
while close completes. `connectionClosed` reports graceful completion; the
descriptor stays valid during that callback and is released immediately after
it returns. If transport retries fail, `connectionFailed` is reported and the
descriptor is released after that callback. `release()` drops a descriptor at
once.

Closing a listener invalidates it when `close()` returns. It clears incoming
connections that were not accepted. Already accepted connections keep their
own records and continue independently.

## Echo message format

Each client sends exactly 256 bytes. Bytes 0 through 10 are
`[N<node><node><node><node>P<port><port>] `, where node and port digits are
uppercase hexadecimal, with four digits for the node address and two for the
source port. This is the connection tag. Bytes 11 through 254 are printable
ASCII bytes computed as `! + ((offset * 7 + node % 94 + port % 94) % 94)`.
Byte 255 is the only newline: ASCII LF (10). No NUL byte is sent.

The server echoes each read prefix exactly as received. The client checks every
echo byte against the same construction and succeeds only after all 256 bytes
match in order.

Run `python tests/project4/text_echo.py` with the Project 3 TOSSIM build to
start node 3 on port 80 and clients 1 and 2 on source ports 81 and 82. The
script waits for each endpoint's 256-byte success summary.
