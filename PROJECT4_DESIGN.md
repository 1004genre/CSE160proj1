# Project 4 Design: Stream Sockets and Concurrent Connections

## 1. Scope and implementation mapping

The application layer uses the existing `Transport` interface as its socket
interface. Packet forwarding and transport internals are never called directly
by echo application code. The application code keeps message-generation,
echo-checking, and descriptor scheduling state; `TransportP.nc` owns endpoint
lookup, handshakes, sequence numbers, retransmission, flow control, and FIN
processing.

The supplied declarations are in `includes/socket.h`,
`includes/tcp.h`, and `lib/interfaces/Transport.nc`.

| Logical operation | nesC signature |
|---|---|
| `socket()` | `command socket_t socket();` |
| `bind(fd, localAddress)` | `command socket_result_t bind(socket_t fd, socket_addr_t *addr);` |
| `listen(fd, backlog)` | `command socket_result_t listen(socket_t fd);` |
| `accept(listenFd)` | `command socket_result_t accept(socket_t fd, socket_t *acceptedFd);` |
| `connect(fd, remoteAddress)` | `command socket_result_t connect(socket_t fd, socket_addr_t *addr);` |
| `write(fd, buffer, length)` | `command int16_t write(socket_t fd, uint8_t *buff, uint16_t bufflen);` |
| `read(fd, buffer, capacity)` | `command int16_t read(socket_t fd, uint8_t *buff, uint16_t bufflen);` |
| `close(fd)` | `command socket_result_t close(socket_t fd);` |
| Hard release | `command socket_result_t release(socket_t fd);` |

The supplied interface has no `backlog` parameter. The transport enforces the
fixed `LISTEN_BACKLOG = 2` limit across handshaking and completed-but-unaccepted
connections. Accepted descriptors inherit the listener's endpoint and are
never passed to `bind()` again.

The project will not add an on-wire socket header. A connection remains
identified by `(localAddr, localPort, remoteAddr, remotePort)`.

## 2. Socket identity and capacities

`socket_store_t` is the authoritative transport and socket record. Each
descriptor is an index in the `MAX_NUM_OF_SOCKETS = 10` table and is never
interpreted as a node address or packet pointer.

The table capacity is allocated as follows:

| Resource | Capacity |
|---|---:|
| Descriptor and transport records | 10 |
| Listener plus accepted records on a server | 3 minimum |
| Backlog entries for handshakes or completed accepts | 2 |
| Per-connection send buffer | 128 bytes |
| Per-connection receive buffer | 128 bytes |
| Maximum application writes tracked by one record | 1,024 bytes |
| Server pending echo chunk per accepted socket | 32 bytes |

The transport table contains listeners, handshaking connections, completed
connections waiting for accept, and accepted connections. There is no separate
transport-buffer allocation for every descriptor. The listener plus two
accepted sockets use three records; two additional in-progress or
not-yet-accepted connections may share the remaining capacity only if resources
remain available.

A listener is marked `LISTEN` and may own connections in `SYN_RCVD` or
`ESTABLISHED/accepted=false` states. A completed connection is marked ready
even when the application has not called `accept()`. Duplicate SYN packets
match by the complete endpoint tuple and reuse the existing record rather than
allocating another record or another ready entry.

The server uses table scanning as the acceptance strategy:

1. Scan descriptors with `listenerFd == listenFd`.
2. Select a record with `state == ESTABLISHED` and `accepted == false`.
3. Mark the record `accepted = true`.
4. Return that record index through `acceptedFd`.
5. Return `SOCKET_WOULD_BLOCK` if no ready record is found.

Selection is by lowest descriptor index. Returning a record only once prevents
one peer from appearing in repeated accept calls. A repeated final ACK does not
change an accepted record back to ready.

Explicit `bind()` requires an unused `(localAddr, localPort)` pair. An accepted
socket inherits the listener pair and does not perform a second bind. Nodes may
reuse a port when the full remote tuple differs. Therefore, node 1 port 10 and
node 4 port 10 are separate connections to node 3 port 41.

If the listener backlog or descriptor table is exhausted, a new SYN is rejected
without deleting or overwriting an existing record. Failure follows the
documented `SOCKET_ERR_NO_RESOURCES` or transport failure behavior.

## 3. Result conventions

| Situation | Convention |
|---|---|
| Invalid descriptor | `SOCKET_ERR_INVALID_DESCRIPTOR` |
| Invalid operation for current state | `SOCKET_ERR_INVALID_STATE` |
| Invalid address or port | `SOCKET_ERR_INVALID_ADDRESS` |
| Local endpoint already owned | `SOCKET_ERR_ADDRESS_IN_USE` |
| Descriptor/table/backlog exhausted | `SOCKET_ERR_NO_RESOURCES` |
| Handshake or transport failure | `SOCKET_ERR_CONNECTION_FAILED` |
| No local progress available now | `SOCKET_WOULD_BLOCK` |
| Operation started successfully | `SOCKET_OK` |
| Bytes transferred or accepted | Positive `int16_t` count |
| Closed peer with drained receive buffer | `SOCKET_EOF` = 0 |
| Zero-length read or write | 0 without EOF implication |

`SOCKET_NONE` is reserved as the descriptor-allocation failure value. It is
also `SOCKET_NO_RESOURCES`.

`connect(fd, remoteAddress)` means that handshake setup has started, not that
the connection is established. Completion is exposed through
`connectionEstablished(fd)` or `connectionFailed(fd, result)`.
`accept(listenFd, &acceptedFd)` is entirely local and returns immediately.

For reads, a positive capacity and no buffered bytes on an open connection
returns `SOCKET_WOULD_BLOCK`. `SOCKET_EOF` means that the peer has closed its
sending direction and all preceding receive bytes have been consumed. Read
consumes only the prefix returned to the application and advances the receive
window accordingly.

For writes, a positive request that cannot accept any bytes returns
`SOCKET_WOULD_BLOCK`. On a partial return, the caller retains only the
unaccepted suffix and retries that suffix. Acceptance copies data into
transport-owned storage; it is not acknowledgment or delivery.

## 4. Partial I/O and stream semantics

### Client writes

Each client has its own:

- descriptor and endpoint state
- accepted-byte message offset and echo-check offset
- sent, acknowledged, echoed, and mismatch counters
- established/failed/closing/completed flags

At each bounded service pass, the client offers at most 31 bytes:

```text
messageOffset = acceptedBytes - messageStartAccepted
remaining = messageLength - messageOffset
offered = min(31, remaining)
write(fd, generated_message_bytes(messageOffset, messageLength), offered)
```

The bytes are regenerated from the current message offset on each attempt.
Only a positive `write()` result advances `acceptedBytes`, by exactly the
returned count. Thus would-block leaves the next byte unchanged, and a short
write retries only the unaccepted suffix. `ECHO_WRITE_IO` records requested and
accepted counts for test evidence.

The Project 4 client reads echoed data in 7-byte prefixes. The server reads
input in 19-byte prefixes. No transport or socket function assumes that a write
is also a message boundary.

### Server reads and echo writes

Each accepted server socket has an independent 32-byte pending-echo array,
its read-buffer offset, pending-length, and paused flag. On each bounded
service pass:

1. Attempt to write pending echo bytes.
2. Retain only the unaccepted suffix.
3. If space remains and the socket is not paused, read up to 19 bytes.
4. Copy the returned prefix into the pending echo chunk.
5. Advance to the next descriptor; never enter an unbounded byte loop.

This ordering keeps transport ACK processing independent and prevents the
server from reading bytes for which it has no echo-storage space.

The receive side consumes only bytes copied to the application buffer. It does
not consume them merely by observing a packet or printing a debug message.
Packet boundaries, application write boundaries, and read boundaries are
unrelated. A newline is parsed independently per socket from bytes returned
across reads.

## 5. Closing and cleanup

For a connected socket:

1. Reject new writes once close starts.
2. Preserve already accepted send bytes and pass them to the transport FIN
   close path.
3. Keep unread receive bytes readable until the application consumes them.
4. Report `connectionClosed(fd)` when graceful close completes.
5. Keep the descriptor valid for the duration of `connectionClosed`.
6. Release it immediately after that callback.

If transport retries fail, report `connectionFailed(fd, result)` and release
the descriptor after the callback. `release(fd)` is a hard close and is
provided for test cleanup.

For a listener:

- `close(fd)` invalidates the listener as soon as it is called.
- Connections already accepted retain their own records.
- Connections that are still handshaking or waiting for accept are cleared
  according to transport cleanup rules.
- Closing one accepted socket neither closes the listener nor another accepted
  socket.

Transport cleanup clears the socket-table slot, and Project4Node clears its
matching application record in the close callback. The shared timers scan
currently allocated records, and transport callbacks are signaled
synchronously; this implementation does not use a per-descriptor generation
counter or queue descriptor-only work across slot reuse.

## 6. Scheduling and application lifecycle

No application operation waits for network events. The server uses a periodic
timer or socket readiness events, performs bounded work for every active
descriptor, and returns.

The application uses a bounded descriptor-table scan rather than a rotating
round-robin cursor. The periodic consumer timer visits descriptor indices in
ascending order; readiness callbacks can also trigger a bounded service pass.
On each pass:

1. Accept a completed connection when the transport signals
   `connectionEstablished`.
2. Visit active descriptors in table order.
3. Flush at most one pending echo prefix per descriptor.
4. Read at most 7 or 19 bytes for a consumer.
5. Visit client descriptors and attempt one bounded write and one bounded read.
6. Return after would-block instead of retrying the entire operation.

The Project 4 scenario A test checks an observed positive short write and read,
and verifies that the paused connection's receive buffer reaches 128 bytes.

An application timer is never used to busy-wait inside `accept()`.
`sendReady(fd)` and `dataReceived(fd)` are notifications that an operation may
make progress, not guarantees that a requested byte count will transfer.

## 7. Echo message format

The first message on each required stream is 256 bytes with exactly one
newline at byte offset 255. The close-isolation demonstration also sends a
32-byte second message on an existing stream; its newline is at offset 31.

The 11-byte connection tag occupies offsets 0 through 10. It is formatted as
`[N<four-digit node hex>P<two-digit port hex>]` followed by one ASCII space
(0x20); the space is part of the transmitted tag. For node 1 port 10, the
transmitted tag is `[N0001P0A]` followed by that space. For node 4 port 10, it
is `[N0004P0A]` followed by that space.

More generally, node and port values are formatted as zero-padded uppercase
hexadecimal. The node field is exactly four digits and the port field exactly
two digits.

Offsets 11 through `messageLength - 2` contain printable ASCII bytes. If `i`
is the message offset, the byte is:

```text
byte[i] = '!' + ((i * 7 + (node % 94) + (port % 94)) % 94)
```

For the first 256-byte message, the formula is used for `i` from 11 through
254. The exact total is:

- 11 tag bytes
- 244 printable body bytes
- 1 LF byte
- 256 bytes total

No C-string NUL or additional newline is transmitted.

For the second message, the same tag and printable body generator is applied
from offset zero, with the final byte replaced by LF. Stream clients remain
open after a complete message until the driver either requests another message
or asks for graceful close. The legacy `echoClient()` still closes after its
single 256-byte message.

The server writes exactly each read prefix through the same accepted socket.
It may print a prefix only after `read()` reports positive bytes; printing does
not consume receive storage. The client independently reconstructs the expected
byte at each offset and tracks echo length and mismatches. Each
`ECHO_MESSAGE_CHECK` requires the exact message length, every byte in order,
and one LF only at the final offset.

## 8. Test-driver commands

The implementation uses the existing `run.py`/`TestSim.py` command injection
mechanism and exposes the following logical operations:

| Operation | Payload/configuration |
|---|---|
| `cmdStreamServer(node, port)` | Creates, binds, and listens on a server socket. |
| `cmdStreamClient(node, localPort, serverNode, serverPort, tag)` | Creates/binds a client and prepares an independent 256-byte producer/checker. `tag` is a one-byte log label and is not sent in the message. |
| `cmdStreamStart(node, localPort)` | Releases the prepared client after its connection has established. |
| `cmdStreamNextMessage(node, localPort, length)` | Starts the 32-byte isolation message on a completed, still-open stream. |
| `cmdStreamClose(node, serverNode, localPort, serverPort)` | Requests graceful close after the current message has completed. |
| `cmdStreamConsumerPause(node, listenPort, remoteNode, remotePort)` | Pauses reads for one accepted socket tuple. |
| `cmdStreamConsumerResume(node, listenPort, remoteNode, remotePort)` | Resumes reads for that tuple. |

These operations are available on `Project4Run` and `TestSim`. Command IDs 16
through 19 carry the server, prepared-client, client-start, and next-message
requests. `cmdSocketApiValidation(node)` is a simulator-only test control
(command ID 20) that runs local `Transport` API checks and logs to
`Project4Sockets`; it is not part of the stream protocol.
`cmdStreamClose()` reuses the tuple-addressed client-close command
(ID 10). Pause/resume reuse the Project 3 test commands (IDs 11 and 12).
The older `echoServer(node, listenPort)` and `echoClient(...)` operations
remain compatible; the latter starts the client immediately.

Calls to `cmdStreamClient()` twice on one node must create separate descriptor
and producer/checker records. A call to `cmdStreamStart()` never blocks the simulation. Start commands are
issued only after both required handshakes have established. The test driver
keeps command packets distinct until their scheduled delivery, so back-to-back
commands cannot overwrite one another.

## 9. Required concurrency scenarios

The stable core topology is four nodes:

- bidirectional link 1--2
- bidirectional link 2--3
- bidirectional link 2--4
- no 1--3 or 1--4 direct link

Neighbor discovery and DV route convergence run before sockets. `ping` must
succeed from every client node to every required server node. The runnable
drivers issue and verify these pings before creating sockets, then check
node 2's forwarding log for the stream data in both directions.

| Scenario | Client endpoints | Server endpoints |
|---|---|---|
| A | Node 1 ports 10 and 11 | Node 3 port 41 for both |
| B | Node 1 ports 10 and 11 | Node 3 port 41 and node 4 port 41 |
| C | Node 1 port 10 and node 4 port 10 | Node 3 port 41 for both |

Scenario A uses one listener on node 3 and two accepted descriptors.
Scenario B uses one client node and two independent listeners.
Scenario C intentionally reuses port 10 on nodes 1 and 4 to verify tuple
lookup.

Each scenario establishes both connections before starts. The test records
interleaved progress, for example client and server write/read events from both
tuples before either transfer reaches completion. Opening a second idle
connection after completing the first is not sufficient.

Scenario D verifies close isolation on node 3's listener: clients 1:10 and
1:11 complete their first messages, client 1:11 closes, and client 1:10 sends
a second 32-byte message without closing. A replacement client then connects
while 1:10 is still open; the listener accepts it using the descriptor freed
by 1:11. Finally, 1:10 closes gracefully after both messages.

## 10. Validation plan

### Functional evidence

For every scenario, the log must show:

- successful pre-socket route pings for each client/server node pair
- both `connectionEstablished` events
- listener and distinct accepted descriptors where applicable
- interleaved endpoint-labeled progress
- 256 correctly echoed bytes per connection
- successful close or explicit graceful-close completion
- data following a multi-hop route

At least one transfer uses offered writes of up to 31 bytes and read capacities
of 7 or 19 bytes. The test retains a partial-write suffix and uses read prefixes
that cross message chunks. Scenario A logs requested and accepted write counts,
and logs each read capacity and returned prefix. It verifies a positive short
write, a positive short read, and a paused receive buffer reaching its
128-byte capacity.

One scenario pauses reads on an accepted server socket for enough simulated
time for its receive buffer to fill. The other accepted connection must continue
to transfer and complete during that interval. The paused consumer is then
resumed and must finish with exact bytes and no mismatch.

Scenario D verifies close isolation by keeping one connection open after its
256-byte echo, closing the other, and exchanging a second short
newline-terminated message on the still-open socket. It also checks that the
listener remains available and reuses the released accepted descriptor.

### Error and capacity evidence

`tests/project4/api_validation.py` runs the API probes on the listening node
and over one established stream. A simulator command triggers local API calls;
it adds no socket or application protocol to the wire. The test verifies:

- `accept()` returns would-block immediately before a handshake completes
- `read()` returns would-block on an open, empty connection
- a positive-capacity read after peer close and drain returns EOF
- an invalid descriptor fails
- a second bind of an occupied `(node, port)` fails
- `socket()` reports no resources when all descriptor-table entries are used
- closing or releasing one descriptor does not invalidate the listener or peers

The close-isolation case also proves listener survival and descriptor reuse;
its log is `logs/project4-close-isolation.log`.

### Example log convention

Each log line includes simulated time and an endpoint tuple or connection tag.
Suggested lines:

```text
node=3 fd=2 conn=3:41->1:10 event=ACCEPT
node=1 fd=1 conn=1:10->3:41 event=WRITE requested=31 accepted=9
node=3 fd=2 conn=3:41->1:10 event=READ count=7
node=1 fd=1 conn=1:10->3:41 event=ECHO_CLIENT_SUMMARY sent=256 acked=256 echoed=256 mismatches=0 result=OK
node=3 fd=2 conn=3:41->1:10 event=ECHO_SERVER_SUMMARY received=256 echoed=256 result=OK
```

The application and transport channels should separately distinguish:

- bytes copied/accepted by `write()`
- bytes acknowledged by transport
- bytes consumed by `read()`
- bytes echoed back

## 11. Discussion questions and code-based answers

1. **Why does a listening socket remain separate from the descriptors returned
   by `accept()`? How can two accepted sockets have the same local port without
   receiving each other's data? Explain how your implementation records a
   completed connection that has not yet been accepted.**

   On an incoming SYN, the transport allocates a child record with the listener
   reference and the full local/remote endpoint tuple. `accept()` returns that
   record's descriptor and marks it accepted; it does not replace the listener.
   The pending count includes handshaking and established-but-unaccepted
   records. Incoming packets are matched by the complete node/port tuple, so
   distinct peers sharing server port 41 remain separate.
   See [`findConnection()`](lib/modules/TransportP.nc#L249),
   [`pendingAcceptCount()`](lib/modules/TransportP.nc#L277),
   [`accept()`](lib/modules/TransportP.nc#L832), and the
   [SYN allocation path](lib/modules/TransportP.nc#L1032).

2. **Why can transferring a 256-byte application message require several
   writes, packets, and reads? Describe how your application advances after a
   partial write and recognizes a message spanning multiple reads.**

   The application offers at most 31 bytes per service pass; the transport
   copies only the prefix that fits its 128-byte send buffer and each packet
   carries at most 14 data bytes. The client advances `acceptedBytes` only by
   the positive count returned from `write()`, then validates each returned
   read prefix against its per-connection message offset and final LF.
   See [`TCP_DATA_SIZE`](includes/tcp.h#L7),
   [`Transport.write()`](lib/modules/TransportP.nc#L870),
   [`Transport.read()`](lib/modules/TransportP.nc#L902),
   [`echoMessageByte()`](Project4Node.nc#L119), and
   [`serviceEchoClient()`](Project4Node.nc#L415).

3. **How does your interface distinguish would-block, EOF, and a failed
   connection? What would go wrong if an empty receive buffer were always
   treated as EOF?**

   Named results distinguish would-block and connection errors; a positive-
   capacity read returns EOF only when the receive buffer is empty and the peer
   FIN has arrived. A zero-capacity read returns zero without implying EOF.
   Treating an open, temporarily empty buffer as EOF would stop the client from
   waiting for later segments and truncate valid streams. The API test checks
   both open-empty would-block and post-close EOF.
   See [socket result codes](includes/socket.h#L46),
   [`Transport.read()`](lib/modules/TransportP.nc#L902),
   [connection-failure signaling](lib/interfaces/Transport.nc#L25), and
   [the would-block and EOF API assertions](tests/project4/api_validation.py#L53)
   and [the EOF wait](tests/project4/api_validation.py#L64).

4. **Explain how a slow consumer or a closing connection is isolated from
   another connection on the same node. Identify one design choice that
   simplified your implementation.**

   Each accepted connection has its own transport buffers and application
   record. Pausing reads sets the flag on only the selected accepted record;
   the periodic timer still scans and services other active descriptors.
   Closing one accepted record does not close its listener or its peers. The
   simplifying design choice is table-scanning acceptance: `accept()` scans
   the small fixed table and marks one established child as accepted instead
   of maintaining a separate ready queue.
   See [`test_connection_t`](Project4Node.nc#L38),
   [`ConsumerTimer.fired()`](Project4Node.nc#L504),
   [`Transport.close()`](lib/modules/TransportP.nc#L951),
   [Scenario A's pause/fill check](tests/project4/scenario_a.py#L13), and
   [Scenario D's close](tests/project4/scenario_d.py#L59) and
   [second-message transfer](tests/project4/scenario_d.py#L77).

## 12. Submission contents

The source documentation includes:

- cumulative source and build files needed to reproduce the implementation
- socket and echo client/server implementation
- `README.md` with signatures, result conventions, capacities, backlog limit,
  exact message construction, topology/noise inputs, command sequences, and
  concise validation results
- discussion answers tied to the implementation with source links

The assignment additionally requires a one-page design PDF and discussion
answers in PDF. Those submission PDFs are not present in this workspace and
must be exported or attached before submission. The assignment defines no
additional extra-credit item for Project 4.
