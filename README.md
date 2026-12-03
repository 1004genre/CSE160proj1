# Introduction
This skeleton code is the basis for the CSE160 network project. Additional documentation
on what is expected will be provided as the school year continues.

# General Information
## Data Structures
There are two data structures included into the project design to help with the
assignment. See dataStructures/interfaces/ for the header information of these
structures.

* **Hashmap** - This is for anything that needs to retrieve a value based on a key.

* **List** - The list is design to have pushfront, pushback capabilities. For the most part,
you can stick with an array or even a QueueC (FIFO) which are more robust.

## General Libraries
/lib/interfaces

* **CommandHandler** - CommandHandler is what interfaces with TOSSIM. Commands are
sent to this function, and based on the parameters passed, an event is fired.
* **SimpleSend** - This is a wrapper of the lower level sender in TinyOS. The features
included is a basic queuing mechanism and some small delays to prevent collisions. Do
not change the delays. You can duplicate SimpleSendC to use a different AM type or
possibly rewire it.
* **Transport** - There is only the interface of Transport included. The actual
implementation of the Transport layer is left to the student as an exercise. For
CSE160 this will be Project 3 so don't worry about it now.

## Noise
/noise/

This is the "noise" of the network. A heavy noised network will cause issues with
packet loss.

* **no_noise.txt** - There should be no packet loss using this model.

## Topography
/topo/

This folder contains a few example topographies of the network and how they are
connected to each other. Be sure to try additional networks when testing your code
since additional ones will be added when grading.

* **long_line.topo** - this topography is a line of 19 motes that have bidirectional
links.
* **example.topo** - A slightly more complex connection

Each line has three values, the source node, the destination node, and the gain.
For now you can keep the gain constant for all of your topographies. A line written
as ```1 2 -53``` denotes a one-way connection from 1 to 2. To make it bidirectional
include also ```2 1 -53```.

# Project-specific builds

Build the isolated Project 1 flooding and neighbor-discovery application with:

```sh
make micaz sim COMPONENT=Project1C
```

Build the Project 2 distance-vector application with:

```sh
make micaz sim COMPONENT=Project2C
```

Project 2 consumes the shared neighbor-discovery service through the
`NeighborDiscovery` interface; it does not implement neighbor discovery itself.
Link-state routing is not implemented in this workspace yet. `NodeC` remains
available as the original combined application.

# Running Simulations

The following is an example of a simulation script.
```
from TestSim import TestSim

def main():
    # Get simulation ready to run.
    s = TestSim();

    # Before we do anything, lets simulate the network off.
    s.runTime(1);

    # Load the the layout of the network.
    s.loadTopo("long_line.topo");

    # Add a noise model to all of the motes.
    s.loadNoise("no_noise.txt");

    # Turn on all of the sensors.
    s.bootAll();

    # Add the main channels. These channels are declared in includes/channels.h
    s.addChannel(s.COMMAND_CHANNEL);
    s.addChannel(s.GENERAL_CHANNEL);

    # After sending a ping, simulate a little to prevent collision.
    s.runTime(1);
    s.ping(1, 2, "Hello, World");
    s.runTime(1);

    s.ping(1, 10, "Hi!");
    s.runTime(1);

if __name__ == '__main__':
    main()
```

Build with `COMPONENT=Project1C` before running Project 1 broadcast flooding
with `python2 pingTest.py`. The `ping`
command is Project 2 routed unicast; `TestSim.floodPing(source, destination,
message)` sends the separate Project 1 flood command. This keeps flooding
available without causing ordinary routed packets to fall back to broadcasts.

# Project 2: Distance Vector Routing

## Build and run

From this project directory, build the TOSSIM application using the TinyOS environment:

```sh
make micaz sim COMPONENT=Project2C
python2 tests/project2/line.py
```

Run the other reproducible scenarios with `python2 tests/project2/alternative.py`,
`partition.py`, `poison_reverse.py`, `capacity.py`, and
`loss_and_ttl.py`. Run each from the repository root. Each driver creates a fresh
simulation. The drivers add command,
neighbor, flooding, and routing channels to standard output.
Topology and noise files are resolved relative to the repository, so drivers
can also be launched from `tests/project2`.

The required routing metric remains hop count by default. To run the optional
loss-aware comparison, use:

```sh
python2 tests/project2/lossy_metric.py
```

This runs the same 20 pings on the same lossy diamond topology twice: once with
the default hop-count metric and once with the quality-aware metric. It writes
raw debug output to `logs/quality-hop-count.log` and `logs/quality-aware.log`,
then reports delivered pings, received replies, and the selected route. The
metric mode is enabled on each node by the driver; other tests keep hop count.
The comparison prints startup, convergence, and traffic progress while it runs,
and flushes each log periodically. Each metric case runs in a separate Python
process because TOSSIM's event scheduler may stop advancing when a second
simulator is created in the same process. Timed runs now fail with an explicit
error if TOSSIM reports an empty event queue instead of hanging indefinitely.
The quality-aware result also verifies that all five nodes enabled the metric
and that node 1's route cost is at least 16; a cost of 2 means the quality
metric was not confirmed and the script fails instead of reporting a comparison.
See [PROJECT2_DESIGN.md](PROJECT2_DESIGN.md) for the probe, cost, bounds,
failure handling, and interpretation of the previously reported results.

To keep raw output logs, create `logs` and redirect each scenario, for example:

```sh
mkdir -p logs
python2 tests/project2/line.py > logs/line.log 2>&1
```

Repeat with each scenario's filename. Run
`python2 pingTest.py > logs/flooding.log 2>&1` to capture the Project 1 flood.

Every topology lists directed radio links. Intended links list both directions.
Nodes boot at TOSSIM time `1333 * nodeID`; the test helper waits in simulated
seconds using `ticksPerSecond()`. Startup waits are 30 seconds, or 60 seconds
for the 20-node packet-capacity case. Link-failure tests wait 20 seconds after
a change: the neighbor timeout is 5 seconds, followed by staged DV exchanges.
The lossy test waits 90 seconds before checking routes, and the TTL test injects
a TTL-2 ping over the 3-hop line.

## Routing constants and capacities

* Hop-count metric; `DV_INFINITY = 16`. Finite costs are 0 through 15.
* The route table has 256 statically allocated destination slots (IDs 0-255).
  The neighbor table has 32 slots; excess neighbors are logged and ignored.
* The packet is 29 bytes, including the compact 7-byte network header. A DV
  payload has a count byte and at most 10 destination/cost pairs. Larger vectors
  are serialized into successive packets; queue-full pages are retried.
* Neighbor discovery sends beacons every 1 second after a randomized initial
  delay, expires a neighbor after 5 missed periods, and confirms bidirectional
  reachability with a beacon, acknowledgment, and confirmation exchange.
* Learned route freshness is per destination. A learned route expires after
  300 seconds without an update, enough for a full staged advertisement round
  at the configured neighbor and route-table capacities. An unreachable entry
  is advertised for 1200 seconds (multiple complete rounds at the configured
  capacity). Initial routing timer startup is randomized.
* DV uses a separate one-hop AM type and stages one recipient-specific page
  every 250 ms. A new advertisement round starts after the previous round
  completes. Routing advertisements are never forwarded. Poison reverse sets
  a destination's advertised cost to 16 for the neighbor selected as next hop.
* Equal costs retain the currently valid next hop. A route from the current
  next hop may increase or become unreachable; a worse route from another
  neighbor cannot replace a valid route.
* Optional loss-aware mode estimates each outbound link's delivery quality
  from sequence-matched acknowledgments to periodic neighbor beacons. It
  converts an EWMA delivery estimate into a positive, scaled ETX link cost,
  adds that cost to advertised route costs, and uses 255 as infinity. This mode
  has independent bounded-cost and poison-reverse behavior; it is not enabled
  in the required hop-count tests.

The SimpleSend queue and pool each hold 20 messages per sender component.
Ordinary pings and replies use AM type 6 and unicast next-hop sends. The
Project 1 duplicate cache is used only by broadcast flooding. Forwarded packets
preserve their end-to-end header and lose one TTL at each intermediate node.

## Required scenario expectations

* `line.py`: node 1 reaches node 4 through 2 at cost 3; the reply follows
  routed unicast back through 3.
* `alternative.py`: node 1 reaches 4 through 2 at cost 2, changes to a
  cost-3 path through 3 after both 2-4 directions are removed, and returns
  to cost 2 after restoration.
* `partition.py`: node 1 drops the ping to 4 after the 2-3 cut converges,
  then routes it after restoration.
* `poison_reverse.py`: node 1 logs cost 16 for destination 4 to neighbor 2,
  and finite cost 3 to neighbor 3.
* `capacity.py`: the 20-node star has diameter 2 and requires multiple DV
  packets; node 2 learns and pings node 20 from a later page.
* `loss_and_ttl.py`: routes recover under the lossy noise model. A TTL-2 packet
  expires at an intermediate node on the three-link path without a reply; it
  also stops node 2 and checks the resulting route loss.
* `lossy_metric.py`: repeats identical traffic in hop-count and quality-aware
  modes on `p2_quality.topo` with `lossy_project2.txt`, then reports the
  delivered-packet and reply counts for comparison. The topology offers a
  two-hop weaker path and a three-hop stronger alternative.

The drivers print routing logs; compare those logs with the expectations above.
Run them in the course TinyOS/TOSSIM environment and save the observed logs
with the submission.
`TestSim.injectRoutedPing` compensates for its test packet being delivered to
the source as a received frame, so the source does not consume an extra TTL
relative to the requested value. Project 4's design and discussion source is
[`PROJECT4_DESIGN.md`](PROJECT4_DESIGN.md) and
[`PROJECT4_DISCUSSION.md`](PROJECT4_DISCUSSION.md).

# Project 3 mid-review: reliable transport

Build the isolated Project 3 application and run its three-node mid-review
demo from the repository root:

```sh
make micaz sim COMPONENT=Project3C
python2 tests/project3/mid_review.py
```

The test starts a listener on node 3, connects from node 1 over
`topo/p3_midreview.topo`, transfers 256 bytes with a fixed four-segment sender
window, then performs an orderly close. The transfer exceeds the 128-byte
local send buffer, exercising partial writes and resumption. It checks that
multiple data segments are outstanding, pauses the receiver until its window
closes, drops one reopening update, and verifies probe recovery without buffer
overflow. It also verifies the bytes and cleanup.
Detailed output is saved to `logs/project3-mid-review.log`.

# Project 4: stream sockets and concurrent connections

Project 4 runs as the separate [`Project4C`](Project4C.nc) and
[`Project4Node`](Project4Node.nc) application; Project 3 keeps its own
`Project3C`/`Project3Node` configuration. The echo application uses the
[`Transport` socket API](lib/interfaces/Transport.nc) for stream reads and
writes. `Project4Node` holds per-connection message and echo state, while
[`TransportP`](lib/modules/TransportP.nc) handles tuple lookup, buffers,
handshakes, retransmission, and close.

Build `Project4C` and run the two-client, 256-byte text-echo test:

```sh
make micaz sim COMPONENT=Project4C
python2 tests/project4/text_echo.py
```

The test uses `topo/p3_midreview.topo` and `noise/no_noise.txt`, starts the
listener on node 3 port 80, and checks clients 1:81 and 2:82 for exact echoed
bytes and successful connection cleanup. Its log is
`logs/project4-text-echo.log`.

Each concurrent scenario is an independently runnable test:

```sh
python2 tests/project4/scenario_a.py
python2 tests/project4/scenario_b.py
python2 tests/project4/scenario_c.py
python2 tests/project4/scenario_d.py
```

Run the socket API error and capacity checks with:

```sh
python2 tests/project4/api_validation.py
```

`concurrent_streams.py` remains as a convenience runner for a selected
concurrency scenario or all four concurrency scenarios:

```sh
python2 tests/project4/concurrent_streams.py --scenario all
```

The scenarios cover same-listener clients (A), two server listeners (B),
same-source-port clients on separate nodes (C), and close isolation with
listener descriptor reuse (D). Scenario A pauses one accepted consumer while
the other connection completes. The convenience runner starts every scenario
in a fresh Python process so TOSSIM state cannot interfere between runs.
Scenario A verifies an observed partial write, partial read, and a full
128-byte paused receive buffer. Scenario D keeps a stream open for a second
32-byte message after its peer connection closes. Logs are written separately:
`logs/project4-scenario-a.log`, `logs/project4-scenario-b.log`, and
`logs/project4-scenario-c.log`; Scenario D uses
`logs/project4-close-isolation.log`. `api_validation.py` checks would-block,
EOF, an invalid descriptor, occupied-port bind, and descriptor-table
exhaustion in `logs/project4-api-validation.log`. Each scenario pings its
required client/server routes before starting sockets and checks forwarding
evidence for the actual stream data. Use `--scenario A`, `B`, `C`, or `D` to
run one concurrency case through the convenience runner.

### Current interface and design

The application uses the `Transport` socket API rather than accessing TCP
buffers directly. The API provides `socket() -> socket_t`,
`bind(socket_t, socket_addr_t *) -> socket_result_t`,
`listen(socket_t) -> socket_result_t`,
`accept(socket_t, socket_t *) -> socket_result_t`,
`connect(socket_t, socket_addr_t *) -> socket_result_t`,
`write(socket_t, uint8_t *, uint16_t) -> int16_t`,
`read(socket_t, uint8_t *, uint16_t) -> int16_t`, and
`close(socket_t) -> socket_result_t`. The
[Transport interface](lib/interfaces/Transport.nc) and
[socket result definitions](includes/socket.h) are authoritative.

Results are `SOCKET_OK` (0), `SOCKET_ERR_INVALID_DESCRIPTOR` (-1),
`SOCKET_ERR_INVALID_STATE` (-2), `SOCKET_ERR_INVALID_ADDRESS` (-3),
`SOCKET_ERR_ADDRESS_IN_USE` (-4), `SOCKET_ERR_NO_RESOURCES` (-5),
`SOCKET_ERR_CONNECTION_FAILED` (-6), and `SOCKET_WOULD_BLOCK` (-7).
`SOCKET_EOF` is 0 for a positive-capacity read after peer close and receive
buffer drain. Positive `read()`/`write()` results are byte counts; zero-length
operations return 0 without implying EOF.

Resource limits are 10 socket/connection records per node, a backlog of 2
handshaking or completed-but-unaccepted connections per listener, and 128-byte
send and receive buffers per connection. A server needs at least three
records for one listener plus two accepted connections. The compact transport
header leaves 14 data bytes per packet.

Each first echo message is exactly 256 bytes: an 11-byte tag consisting of
`[N0001P0A]` followed by one ASCII space (node and port are zero-padded
uppercase hexadecimal), 244 printable body bytes generated as
`'!' + ((i * 7 + node % 94 + port % 94) % 94)` for offsets 11 through 254,
and one LF byte at offset 255. Scenario D sends an additional 32-byte message
on its still-open stream; its LF is at offset 31.

The three required concurrency arrangements are:

| Scenario | Client endpoints | Server endpoints |
|---|---|---|
| A | 1:10 and 1:11 | 3:41 for both |
| B | 1:10 and 1:11 | 3:41 and 4:41 |
| C | 1:10 and 4:10 | 3:41 for both |

Scenarios A–D use `topo/project4_branch.topo` and
`noise/no_noise.txt` by default: bidirectional links 1-2, 2-3, and 2-4, with
node 2 forwarding. The standalone text echo uses
`topo/p3_midreview.topo` with the same noise input. Run the build and scenario
commands above from the repository root in the TinyOS/TOSSIM environment.

The latest TOSSIM run passed `api_validation.py`, `text_echo.py`, and all four
concurrency scenarios. Their detailed logs are listed above.

Run the final-size sliding-window baseline with:

```sh
python2 tests/project3/long_transfer.py
```

This sends 1,024 bytes (the documented per-direction sequence limit), waits
until all bytes have been accepted locally, then requests close. It checks exact
consumed length, zero content mismatches, a short final segment, multiple
outstanding data segments, intermediate cumulative ACK progress, the 128-byte
receiver bound, and successful acknowledgment/close. Choose another supported non-multiple of 14 with
`--length`; `--topology` and `--noise` select the route and noise trace.
`--seed` selects the repeatable TOSSIM random seed (default `1`).
Detailed output is saved to `logs/project3-long-transfer.log`.
Run the same long transfer with a seeded noisy link trace to check recovery over
the routed path:

```sh
python2 tests/project3/long_transfer.py --noise some_noise.txt --seed 17
```

This uses the same byte, buffer, sliding-window, and orderly-close checks while
`TestSim` loads `noise/some_noise.txt`.

The extra-credit sender uses a per-connection Tahoe-style congestion window.
Check slow start, congestion avoidance, the 56-byte cap, and timeout backoff
with:

```sh
python2 tests/project3/congestion_control.py
```

One TOSSIM instance runs two sequential connections: the baseline grows without
loss, then the timeout case drops its first data segment. Both require exact
1,024-byte delivery and successful close; the timeout case checks that `cwnd`
falls to one segment before recovery. Use `--case baseline` or `--case timeout`
to run one scenario; `--seed`, `--topology`, and `--noise` select the simulation
inputs. Logs are saved to `logs/project3-congestion.log`.

`python2 run.py` runs the 300-byte Project 3 example. Its `Project3Run` wrapper
also exposes `cmdTestServer(serverAddress, listenPort)`,
`cmdTestClient(clientAddress, serverAddress, srcPort, destPort, transferBytes)`,
`cmdClientClose(clientAddress, serverAddress, srcPort, destPort)`,
`cmdTestConsumerPause(serverAddress, listenPort, clientAddress, sourcePort)`,
and the matching `cmdTestConsumerResume`. Server commands target the server;
client open/close commands target the client. Pause/resume identify the server
and client endpoints and are delivered to the server. The wrapper maps these
names to the starter `TestSim.testServer`, `testClient`, and `closeTestClient`
helpers, then the dispatcher signals `setTestServer`, `setTestClient`, and
`closeTestClient` in `CommandHandler`. The receiver keeps a separate
timer-driven consumer record per accepted connection and reports consumed
totals and byte mismatches on close. The runner enables `Project3TGen` for
timestamped connection, control, data, timeout, flow-control, and application
progress events; it prints one consumer summary per read chunk, never one line
per byte. The `routing` channel is enabled independently for network diagnosis.
Pass `--transport-debug` to add the more verbose legacy transport channel while
keeping the concise TGen event stream visible.

The producer uses only a bounded 128-byte scratch buffer, advances its offset
by locally accepted bytes, and regenerates byte `k` as `k % 256`; a 300-byte run
therefore repeats 0 through 43 after 0 through 255. Accepted, acknowledged,
and receiver-consumed counts are tracked separately. The harness stores each
expected transfer length and checks exact consumed and acknowledged totals in
addition to byte mismatches; a repeating pattern alone could miss a whole
256-byte block loss or duplication. `Transport.read` returns any available
in-order prefix, so segment boundaries do not define application messages;
Project 4 text readers will need delimiters or explicit lengths.
Transport packetization derives capacity from the encoded header, submits at
most two data segments per batch through `SimpleSend`, and advances its send
cursor only when that queue accepts a packet. The DV sender separately queues
complete destination-cost pairs in one timer-driven page at a time.

For deterministic loss experiments, `TestSim.dropTransportPacket(node,
source, destination, sourcePort, destinationPort, kind, field, value,
occurrence=1)` arms a one-shot drop at the selected forwarding node. Kind values
0 through 4 select SYN, ACK, SYN-ACK, FIN, or probe; 254 matches any data
segment. Field 0 matches the transport sequence number and field 1 the ACK
number. The hook validates the routed TCP packet and is disabled unless a test
explicitly configures it.

Run deterministic loss recovery checks with:

```sh
python2 tests/project3/loss_recovery.py
```

The default `--case all` run drops one SYN, SYN-ACK, final handshake ACK, data
segment, data ACK, FIN, and final close ACK in separate seeded TOSSIM runs. Each
case requires the expected retransmission event with the original transport
sequence range, a successful orderly close, exactly 14 consumed bytes, and zero
content mismatches. Use `--case data_ack`
to inspect one case; `--seed`, `--topology`, and `--noise` select reproducible
simulation inputs. Per-case logs are written under `logs/project3-loss-*.log`.

Verify simultaneous connections and listener persistence with:

```sh
python2 tests/project3/two_connections.py
```

The scenario pauses the consumer for node 1's 300-byte connection, then opens a
second 200-byte connection from node 2 through the same listener. The second
connection must deliver and close while the first remains paused; resuming the
first must finish its exact byte and close checks. `--seed`, `--topology`, and
`--noise` select the reproducible simulation inputs.

Check bounded retry failure and cleanup with:

```sh
python2 tests/project3/failure_cleanup.py
```

This starts a client before port 80 has a listener and checks the explicit
retry-limit failure, application failure event, and connection cleanup. It then
starts the listener and reconnects using the same endpoint tuple, proving the
failed record was released; the reopened transfer must pass its exact content
and graceful-close checks.

Project 3 uses the 29-byte course packet budget. The encoded course link-layer
header contributes 0 bytes inside this payload: `SimpleSend.send` receives the
next-hop address separately, and TinyOS AM framing is outside the 29-byte
budget. The encoded network header is 7 bytes (16-bit end-to-end destination,
16-bit source, 16-bit packet ID, and one byte with 4-bit TTL and 4-bit protocol);
its transport payload is 22 bytes. The encoded transport header is 8 bytes
(two 8-bit ports, one packed type/length byte,
16-bit sequence and acknowledgment numbers, and an 8-bit receive window), so
combined in-payload overhead is 15 bytes and each segment carries 14 data
bytes. The
`nx_struct` fields use network byte order, and compile-time size checks reject
padding that would break the 29-byte packet or 22-byte transport payload. The
packet ID remains distinct from transport byte positions, while forwarding
obtains the next hop from the routing interface. TinyOS AM fields are outside
the 29-byte course budget. The sender window is 56 bytes (four segments) and is
limited by the peer's advertised receive
window, which counts acknowledged data until the test application reads it.
Outstanding bytes consume part of that window; zero-window probes request
updates without sending application data. Each connection is capped at 1,024
data bytes so its 16-bit transport sequence numbers never wrap; SYN, data, and
FIN all fit in that range. See
`PROJECT3_DESIGN.md` for remaining validation work.
