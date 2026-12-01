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
