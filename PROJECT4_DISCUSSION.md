# Project 4 Discussion

These answers describe the implementation in this repository.

1. **Why does a listening socket remain separate from the descriptors returned
   by `accept()`? How can two accepted sockets have the same local port without
   receiving each other's data? Explain how your implementation records a
   completed connection that has not yet been accepted.**

   The listener stays open so it can accept more connections. When a client
   connects, the transport creates a separate child record containing the
   listener reference and both endpoint addresses and ports. `accept()` returns
   that child's descriptor and marks it accepted. Until then, the record is
   established but still marked unaccepted. Packet lookup uses the full
   endpoint tuple, so two clients on the same server port remain distinct.
   See [`findConnection()`](lib/modules/TransportP.nc#L249),
   [`pendingAcceptCount()`](lib/modules/TransportP.nc#L277),
   [`accept()`](lib/modules/TransportP.nc#L832), and the
   [SYN allocation path](lib/modules/TransportP.nc#L1032).

2. **Why can transferring a 256-byte application message require several
   writes, packets, and reads? Describe how your application advances after a
   partial write and recognizes a message spanning multiple reads.**

   One write can accept only part of the requested data: the transport has a
   128-byte send buffer, and each packet carries at most 14 data bytes. The
   client advances `acceptedBytes` only by the count returned from `write()`,
   then checks the echoed bytes against the expected message at that stream
   offset. Reads use 7-byte buffers, so the final newline is recognized by its
   position in the stream, not by a read boundary.
   See [`TCP_DATA_SIZE`](includes/tcp.h#L7),
   [`Transport.write()`](lib/modules/TransportP.nc#L870),
   [`Transport.read()`](lib/modules/TransportP.nc#L902),
   [`echoMessageByte()`](Project4Node.nc#L119), and
   [`serviceEchoClient()`](Project4Node.nc#L415).

3. **How does your interface distinguish would-block, EOF, and a failed
   connection? What would go wrong if an empty receive buffer were always
   treated as EOF?**

   An open socket with no bytes to read returns `SOCKET_WOULD_BLOCK`; a
   positive-capacity read returns `SOCKET_EOF` only when the buffer is empty
   and the peer has closed its sending side. Connection failure has its own
   error result and callback. If every empty buffer meant EOF, an ordinary gap
   between packets could look like a close and the client could stop before
   the rest of the message arrived. The API test checks both would-block and
   EOF.
   See [socket result codes](includes/socket.h#L46),
   [`Transport.read()`](lib/modules/TransportP.nc#L902),
   [connection-failure signaling](lib/interfaces/Transport.nc#L25),
   [the open-empty read check](tests/project4/api_validation.py#L53), and
   [the EOF check](tests/project4/api_validation.py#L64).

4. **Explain how a slow consumer or a closing connection is isolated from
   another connection on the same node. Identify one design choice that
   simplified your implementation.**

   Each accepted socket has its own transport buffers and application record.
   Pausing reads changes only that record; the periodic timer keeps visiting
   other active descriptors. Closing one accepted socket leaves the listener
   and other connections intact. The implementation uses a table scan for
   `accept()` instead of a separate ready queue, which keeps the acceptance
   bookkeeping small.
   See [`test_connection_t`](Project4Node.nc#L38),
   [`ConsumerTimer.fired()`](Project4Node.nc#L504),
   [`Transport.close()`](lib/modules/TransportP.nc#L951),
   [Scenario A's pause/fill check](tests/project4/scenario_a.py#L13),
   [Scenario D's close](tests/project4/scenario_d.py#L59), and
   [its second-message transfer](tests/project4/scenario_d.py#L77).
