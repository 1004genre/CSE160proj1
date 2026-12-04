#include <Timer.h>
#include <string.h>
#include "includes/command.h"
#include "includes/packet.h"
#include "includes/CommandMsg.h"
#include "includes/channels.h"
#include "includes/socket.h"

module Project4Node {
   uses interface Boot;
   uses interface SplitControl as AMControl;
   uses interface Receive;
   uses interface AMPacket;
   uses interface SimpleSend as Sender;
   uses interface CommandHandler;
   uses interface NeighborDiscovery;
   uses interface DistanceVector;
   uses interface Transport;
   uses interface Timer<TMilli> as ConsumerTimer;
   provides interface TransportNetwork;
}
implementation {
   enum {
      TCP_CONSUMER_PAUSE_MS = 8000,
      TCP_CONSUMER_INTERVAL_MS = 500,
      PROJECT4_ECHO_MESSAGE_LENGTH = 256,
      PROJECT4_ECHO_ISOLATION_MESSAGE_LENGTH = 32,
      PROJECT4_ECHO_CHUNK_SIZE = 32,
      PROJECT4_ECHO_WRITE_CHUNK_SIZE = 31,
      PROJECT4_ECHO_SERVER_READ_SIZE = 19,
      PROJECT4_ECHO_CLIENT_READ_SIZE = 7,
      TCP_TEST_DROP_ANY_DATA = 254,
      TCP_TEST_DROP_SEQ = 0,
      TCP_TEST_DROP_ACK = 1
   };

   // Per-socket test state keeps concurrent producers and consumers independent.
   typedef struct test_connection_t {
      bool active; // This record belongs to a live descriptor.
      bool isClient; // Clients write messages; servers echo them.
      bool established; // The transport handshake has completed.
      bool consumerPaused; // A paused server keeps data unread.
      bool autoPause; // The legacy flow-control demo resumes by timer.
      bool sawZeroWindow; // Record whether the peer saw a full receive buffer.
      bool dropNextWindowUpdate; // Test one lost window reopening ACK.
      bool closeRequested; // The legacy client asked to close.
      bool closeStarted; // Do not request FIN twice.
      bool echoMode; // Use the Project 4 text-stream service.
      bool streamStarted; // Stream clients wait for an explicit start command.
      bool streamMode; // Keep the socket open between test messages.
      bool messageComplete; // The current message was fully checked.
      bool echoNewlineSeen; // Track the message boundary per connection.
      bool echoFailed; // Keep any application error in the final result.
      uint16_t localAddress;
      uint16_t remoteAddress;
      uint16_t echoSourceAddress;
      uint8_t localPort;
      uint8_t remotePort;
      uint8_t echoSourcePort;
      uint8_t streamTag;
      uint8_t messageNumber;
      uint8_t echoMessageNumber;
      uint16_t requestedBytes;
      uint16_t acceptedBytes; // Bytes copied into local transport storage.
      uint16_t acknowledgedBytes; // Bytes the peer transport acknowledged.
      uint16_t consumedBytes; // Bytes returned by this socket's read call.
      uint16_t messageLength; // Length of the current application message.
      uint16_t messageStartAccepted; // Start offset for this message's writes.
      uint16_t messageStartConsumed; // Start offset for this message's echo.
      uint16_t echoMessageLength;
      uint16_t echoMessageOffset;
      uint16_t mismatches; // Count wrong, extra, or misplaced bytes.
      uint16_t echoSentBytes; // Bytes accepted for echo by this transport.
      uint8_t echoPendingLength; // Bytes read and waiting to be echoed.
      uint8_t echoPendingOffset; // First byte not yet accepted for echo.
      uint8_t echoPending[PROJECT4_ECHO_CHUNK_SIZE]; // Bounded echo storage.
      uint8_t pauseTicks;
   } test_connection_t;

   // One disabled-by-default test rule can discard a selected routed TCP packet.
   typedef struct test_drop_rule_t {
      bool active; // Only one deterministic drop rule is armed at a time.
      uint16_t sourceAddress;
      uint16_t destinationAddress;
      uint8_t sourcePort;
      uint8_t destinationPort;
      uint8_t kind;
      uint8_t field;
      uint16_t value;
      uint16_t occurrence;
      uint16_t matches;
   } test_drop_rule_t;

   uint16_t nextSequenceNumber = 0;
   socket_t serverSocket = SOCKET_NONE; // Listener used by this node.
   bool serverEchoMode = FALSE;
   bool socketApiValidationEnabled = FALSE;
   bool socketApiEmptyReadChecked = FALSE;
   bool socketApiEofChecked = FALSE;
   test_connection_t testConnections[MAX_NUM_OF_SOCKETS];
   test_drop_rule_t testDropRule;

#ifndef TOSSIM
   // Only the simulator has virtual time; keep hardware builds compilable.
#define sim_time_string() "hardware"
#endif

   void makePack(pack *p, uint16_t src, uint16_t dest, uint8_t ttl,
                 uint8_t protocol, uint16_t seq, const void *payload);
   bool sendRouted(pack *p);
   void processRouted(pack *p);

   uint8_t echoHexDigit(uint8_t value) {
      // Use uppercase hexadecimal in the connection tag.
      value &= 0x0f;
      return value < 10 ? '0' + value : 'A' + value - 10;
   }

   // Message format: [N<4 hex node digits>P<2 hex port digits>] <body> LF.
   uint8_t echoMessageByte(uint16_t sourceAddress, uint8_t sourcePort,
                           uint16_t offset, uint16_t messageLength) {
      // Build each byte on demand so the app does not store a full message.
      if (offset == 0) return '[';
      if (offset == 1) return 'N';
      if (offset >= 2 && offset <= 5) {
         return echoHexDigit(sourceAddress >> ((5 - offset) * 4));
      }
      if (offset == 6) return 'P';
      if (offset == 7) return echoHexDigit(sourcePort >> 4);
      if (offset == 8) return echoHexDigit(sourcePort);
      if (offset == 9) return ']';
      if (offset == 10) return ' ';
      if (offset == messageLength - 1) return 10;
      return '!' + ((offset * 7 + sourceAddress % 94 + sourcePort % 94) % 94);
   }

   test_connection_t *testConnection(socket_t fd) {
      // Check the descriptor before indexing the app table.
      if (fd >= MAX_NUM_OF_SOCKETS || !testConnections[fd].active) return NULL;
      return &testConnections[fd];
   }

   void logSocketApiCheck(const char *check, int16_t actual,
                          int16_t expected) {
      // Print both values so API failures show the exact result mismatch.
      dbg(PROJECT4_SOCKET_CHANNEL,
          "t=%s node=%d event=SOCKET_API_CHECK check=%s result=%s actual=%d expected=%d\n",
          sim_time_string(), TOS_NODE_ID, check,
          actual == expected ? "PASS" : "FAIL", actual, expected);
   }

   // Match a bounded, validated transport header before any test-only drop.
   bool shouldDropTestPacket(pack *p, uint8_t payloadLength) {
      tcp_segment_t *segment;
      uint16_t fieldValue;
      bool dataSegment;
      // Ignore packets that cannot match the armed complete endpoint tuple.
      if (!testDropRule.active || p == NULL || payloadLength != sizeof(pack) ||
          PACK_PROTOCOL(p) != PROTOCOL_TCP ||
          sizeof(tcp_segment_t) > PACKET_MAX_PAYLOAD_SIZE) return FALSE;
      segment = (tcp_segment_t *)p->payload;
      dataSegment = segment->kindLength > TCP_CODE_DATA_BASE &&
                    segment->kindLength <= TCP_CODE_DATA_BASE + TCP_DATA_SIZE;
      if (segment->window > SOCKET_BUFFER_SIZE ||
          (!dataSegment && segment->kindLength > TCP_CODE_PROBE)) return FALSE;
      if (p->src != testDropRule.sourceAddress ||
          p->dest != testDropRule.destinationAddress ||
          segment->srcPort != testDropRule.sourcePort ||
          segment->destPort != testDropRule.destinationPort ||
          (testDropRule.kind == TCP_TEST_DROP_ANY_DATA ? !dataSegment :
           segment->kindLength != testDropRule.kind)) return FALSE;
      fieldValue = testDropRule.field == TCP_TEST_DROP_ACK ?
                   segment->ack : segment->seq;
      if (fieldValue != testDropRule.value) return FALSE;
      // Drop only the requested matching occurrence.
      testDropRule.matches++;
      if (testDropRule.matches != testDropRule.occurrence) return FALSE;
      testDropRule.active = FALSE;
      dbg(PROJECT3_TGEN_CHANNEL,
          "t=%s node=%d conn=%d:%d->%d:%d event=TEST_DROP state=FORWARDING kind=%d field=%s value=%d occurrence=%d netId=%d\n",
          sim_time_string(), TOS_NODE_ID, p->src, segment->srcPort,
          p->dest, segment->destPort, segment->kindLength,
          testDropRule.field == TCP_TEST_DROP_ACK ? "ack" : "seq",
          fieldValue, testDropRule.matches, p->seq);
      return TRUE;
   }

   // Keep one compact progress line per producer offer or consumer read.
   void logTestProgress(socket_t fd, const char *logEvent) {
      // Keep progress counters attached to the descriptor being serviced.
      test_connection_t *record = testConnection(fd);
      const char *state;
      if (record == NULL) return;
      state = !record->isClient && record->consumerPaused ? "PAUSED" :
              record->closeStarted ? "CLOSING" :
              record->established ? "ESTABLISHED" : "CONNECTING";
      dbg(PROJECT3_TGEN_CHANNEL,
          "t=%s node=%d conn=%d %d:%d->%d:%d event=%s state=%s accepted=%d acknowledged=%d consumed=%d target=%d mismatches=%d\n",
          sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
          record->localPort, record->remoteAddress, record->remotePort,
          logEvent, state, record->acceptedBytes, record->acknowledgedBytes,
          record->consumedBytes, record->requestedBytes, record->mismatches);
   }

   void clearTestConnection(socket_t fd) {
      // Forget app state only after transport signals close or failure.
      if (fd < MAX_NUM_OF_SOCKETS) {
         memset(&testConnections[fd], 0, sizeof(test_connection_t));
      }
   }

   socket_t findTestEndpoint(uint16_t localAddress, uint8_t localPort,
                             uint16_t remoteAddress, uint8_t remotePort,
                             bool isClient) {
      socket_t fd;
      // Match both endpoints so shared server ports stay unambiguous.
      for (fd = 0; fd < MAX_NUM_OF_SOCKETS; fd++) {
         test_connection_t *record = testConnection(fd);
         if (record != NULL && record->isClient == isClient &&
             record->localAddress == localAddress &&
             record->localPort == localPort &&
             record->remoteAddress == remoteAddress &&
             record->remotePort == remotePort) return fd;
      }
      return SOCKET_NONE;
   }

   void maybeCloseClient(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      if (record == NULL || !record->isClient || !record->closeRequested ||
          !record->established || record->closeStarted ||
          record->acceptedBytes != record->requestedBytes) return;
      // Wait for the accepted bytes before starting graceful close.
      record->acknowledgedBytes = call Transport.sendAcknowledged(fd);
      if (record->acknowledgedBytes != record->acceptedBytes) return;
      if (call Transport.close(fd) == SOCKET_OK) {
         record->closeStarted = TRUE;
         logTestProgress(fd, "CLIENT_FIN_REQUEST");
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP client close started after %d/%d bytes acknowledged\n",
             TOS_NODE_ID, record->acknowledgedBytes, record->requestedBytes);
      } else {
         logTestProgress(fd, "CLIENT_FIN_FAILURE");
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP client close failed before FIN\n", TOS_NODE_ID);
      }
   }

   void queueClientData(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      uint8_t data[SOCKET_BUFFER_SIZE];
      uint16_t remaining;
      uint16_t offered;
      int16_t accepted;
      uint16_t i;

      if (record == NULL || !record->isClient || !record->established ||
          record->acceptedBytes >= record->requestedBytes) return;
      // Offer only the suffix not accepted by an earlier write call.
      remaining = record->requestedBytes - record->acceptedBytes;
      offered = remaining > SOCKET_BUFFER_SIZE ? SOCKET_BUFFER_SIZE : remaining;
      for (i = 0; i < offered; i++) {
         data[i] = (record->acceptedBytes + i) & 0xff;
      }
      // Transport copies this prefix before the stack buffer is reused.
      accepted = call Transport.write(fd, data, offered);
      if (accepted <= 0) return;
      // Producer offset advances only by bytes Transport.write accepted locally.
      record->acceptedBytes += accepted;
      record->acknowledgedBytes = call Transport.sendAcknowledged(fd);
      logTestProgress(fd, "APP_ACCEPT");
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP client accepted %d/%d, acknowledged %d\n",
          TOS_NODE_ID, record->acceptedBytes, record->requestedBytes,
          record->acknowledgedBytes);
      maybeCloseClient(fd);
   }

   void consumeServerData(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      uint8_t data[SOCKET_BUFFER_SIZE];
      int16_t amount;
      uint16_t i;

      if (record == NULL || record->isClient || record->consumerPaused) return;
      // Read consumes only the prefix returned by the socket operation.
      amount = call Transport.read(fd, data, sizeof(data));
      for (i = 0; amount > 0 && i < amount; i++) {
         if (data[i] != ((record->consumedBytes + i) & 0xff)) {
            record->mismatches++;
         }
      }
      if (amount > 0) record->consumedBytes += amount;
      if (amount > 0) {
         logTestProgress(fd, record->mismatches == 0 ?
                         "APP_CONTENT_OK" : "APP_CONTENT_MISMATCH");
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP consumer fd %d read chunk %d; consumed %d; pattern %s; mismatches %d\n",
             TOS_NODE_ID, fd, amount, record->consumedBytes,
             record->mismatches == 0 ? "valid" : "INVALID",
             record->mismatches);
      }
   }

   void logEchoInput(socket_t fd, const uint8_t *data, uint8_t length) {
      test_connection_t *record = testConnection(fd);
      uint8_t i;
      if (record == NULL) return;
      // Parse and print each byte without treating it as a C string.
      for (i = 0; i < length; i++) {
         if (data[i] == 10) {
            if (record->echoNewlineSeen ||
                record->echoMessageOffset != record->echoMessageLength - 1) {
               record->mismatches++;
            }
            record->echoNewlineSeen = TRUE;
            record->echoMessageOffset = 0;
            if (record->echoMessageNumber == 1) {
               record->echoMessageNumber = 2;
               record->echoMessageLength =
                  PROJECT4_ECHO_ISOLATION_MESSAGE_LENGTH;
            }
         } else {
            if (record->echoNewlineSeen) {
               if (record->echoMessageNumber == 2 &&
                   record->echoMessageOffset == 0) {
                  record->requestedBytes +=
                     PROJECT4_ECHO_ISOLATION_MESSAGE_LENGTH;
               }
               record->echoNewlineSeen = FALSE;
            }
            if (record->echoMessageOffset >= record->echoMessageLength - 1) {
               record->mismatches++;
            }
            record->echoMessageOffset++;
         }
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d RX byte=%c\n",
             sim_time_string(), TOS_NODE_ID, fd,
             record->localAddress, record->localPort,
             record->remoteAddress, record->remotePort, data[i]);
      }
   }

   void serviceEchoServer(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      int16_t result;
      int16_t amount;
      uint8_t offered;
      if (record == NULL || record->isClient || !record->echoMode ||
          !record->established) return;

      // Keep an unaccepted suffix before reading another input chunk.
      if (record->echoPendingOffset < record->echoPendingLength) {
         offered = record->echoPendingLength - record->echoPendingOffset;
         result = call Transport.write(
            fd, &record->echoPending[record->echoPendingOffset],
            offered);
         if (result > 0) {
            record->echoPendingOffset += result;
            record->echoSentBytes += result;
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_WRITE_IO requested=%d accepted=%d acceptedTotal=%d\n",
                sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
                record->localPort, record->remoteAddress, record->remotePort,
                offered, result, record->echoSentBytes);
            logTestProgress(fd, "ECHO_WRITE");
         }
         if (record->echoPendingOffset < record->echoPendingLength) return;
         record->echoPendingOffset = 0;
         record->echoPendingLength = 0;
      }

      // Do not read more while the demo has paused this connection.
      if (record->consumerPaused) return;
      // read() frees receive space; this chunk remains app-owned until written.
      amount = call Transport.read(fd, record->echoPending,
                                   PROJECT4_ECHO_SERVER_READ_SIZE);
      if (amount == SOCKET_EOF) {
         if (socketApiValidationEnabled && !socketApiEofChecked) {
            logSocketApiCheck("read-after-close-eof", amount, SOCKET_EOF);
            socketApiEofChecked = TRUE;
         }
         return;
      }
      if (amount <= 0) return;
      record->consumedBytes += amount;
      record->echoPendingLength = amount;
      record->echoPendingOffset = 0;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_READ_IO capacity=%d read=%d readTotal=%d\n",
          sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
          record->localPort, record->remoteAddress, record->remotePort,
          PROJECT4_ECHO_SERVER_READ_SIZE, amount, record->consumedBytes);
      logEchoInput(fd, record->echoPending, amount);
      logTestProgress(fd, "ECHO_READ");
   }

   void maybeCompleteEchoMessage(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      bool validMessage;
      uint16_t messageSent;
      uint16_t messageEchoed;
      if (record == NULL || !record->isClient || !record->echoMode ||
          record->closeStarted || record->messageComplete) return;
      // Compare offsets for this message, not total stream counters.
      messageSent = record->acceptedBytes - record->messageStartAccepted;
      messageEchoed = record->consumedBytes - record->messageStartConsumed;
      if (messageSent != record->messageLength ||
          messageEchoed < record->messageLength) return;
      // A message is complete only after every echo byte and its final LF.
      validMessage = !record->echoFailed && record->mismatches == 0 &&
                     messageEchoed == record->messageLength &&
                     record->echoNewlineSeen;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_MESSAGE_CHECK message=%d sent=%d echoed=%d totalSent=%d totalEchoed=%d mismatches=%d result=%s\n",
          sim_time_string(), TOS_NODE_ID, fd,
          record->localAddress, record->localPort,
          record->remoteAddress, record->remotePort,
          record->messageNumber, messageSent, messageEchoed,
          record->acceptedBytes, record->consumedBytes, record->mismatches,
          validMessage ? "OK" : "FAIL");
      if (!validMessage) record->echoFailed = TRUE;
      record->messageComplete = TRUE;
      if (record->streamMode) return;
      if (call Transport.close(fd) == SOCKET_OK) {
         record->closeStarted = TRUE;
         logTestProgress(fd, "ECHO_CLOSE_REQUEST");
      } else {
         record->echoFailed = TRUE;
      }
   }

   void serviceEchoClient(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      uint8_t data[PROJECT4_ECHO_WRITE_CHUNK_SIZE];
      uint8_t echoed[PROJECT4_ECHO_CLIENT_READ_SIZE];
      uint16_t remaining;
      uint16_t offered;
      uint16_t messageOffset;
      uint16_t startOffset;
      uint16_t offset;
      uint16_t i;
      int16_t result;
      int16_t amount;
      if (record == NULL || !record->isClient || !record->echoMode ||
          !record->established || !record->streamStarted ||
          record->closeStarted || record->messageComplete) return;

      // Write and read in the same pass so neither direction stalls the other.
      messageOffset = record->acceptedBytes - record->messageStartAccepted;
      if (messageOffset < record->messageLength) {
         remaining = record->messageLength - messageOffset;
         offered = remaining < PROJECT4_ECHO_WRITE_CHUNK_SIZE ?
                   remaining : PROJECT4_ECHO_WRITE_CHUNK_SIZE;
         // Generate the next chunk from this socket's source tag and offset.
         for (i = 0; i < offered; i++) {
            data[i] = echoMessageByte(record->echoSourceAddress,
                                      record->echoSourcePort,
                                      messageOffset + i,
                                      record->messageLength);
         }
         // Advance only by the prefix that transport copied.
         result = call Transport.write(fd, data, offered);
         if (result > 0) {
            record->acceptedBytes += result;
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_WRITE_IO requested=%d accepted=%d acceptedTotal=%d\n",
                sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
                record->localPort, record->remoteAddress, record->remotePort,
                offered, result, record->acceptedBytes);
            logTestProgress(fd, "ECHO_WRITE");
         } else if (result != SOCKET_WOULD_BLOCK) {
            record->echoFailed = TRUE;
         }
      }

      // Read the echo even if the write above accepted only part of its chunk.
      amount = call Transport.read(fd, echoed, sizeof(echoed));
      if (amount > 0) {
         startOffset = record->consumedBytes - record->messageStartConsumed;
         // Check byte order and require one LF at the message end.
         for (i = 0; i < amount; i++) {
            offset = startOffset + i;
            if (offset >= record->messageLength ||
                echoed[i] != echoMessageByte(record->echoSourceAddress,
                                             record->echoSourcePort, offset,
                                             record->messageLength)) {
               record->mismatches++;
            }
            if (echoed[i] == 10) {
               if (record->echoNewlineSeen ||
                   offset != record->messageLength - 1) {
                  record->mismatches++;
               }
               record->echoNewlineSeen = TRUE;
            } else if (record->echoNewlineSeen) {
               record->mismatches++;
            }
         }
         record->consumedBytes += amount;
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_READ_IO capacity=%d read=%d readTotal=%d\n",
             sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
             record->localPort, record->remoteAddress, record->remotePort,
             PROJECT4_ECHO_CLIENT_READ_SIZE, amount, record->consumedBytes);
         logTestProgress(fd, "ECHO_READ");
      } else if (amount != SOCKET_WOULD_BLOCK && amount != SOCKET_EOF) {
         record->echoFailed = TRUE;
      }
      maybeCompleteEchoMessage(fd);
   }

   event void Boot.booted() {
      call AMControl.start();
      call NeighborDiscovery.start();
      call DistanceVector.start();
      // One bounded timer services each test consumer independently.
      call ConsumerTimer.startPeriodic(TCP_CONSUMER_INTERVAL_MS);
   }

   event void AMControl.startDone(error_t err) {
      if (err != SUCCESS) call AMControl.start();
   }

   event void AMControl.stopDone(error_t err) {}

   event void ConsumerTimer.fired() {
      socket_t fd;
      // Visit every socket once so one blocked connection cannot starve another.
      for (fd = 0; fd < MAX_NUM_OF_SOCKETS; fd++) {
         test_connection_t *record = testConnection(fd);
         if (record == NULL) continue;
         if (record->echoMode) {
            if (record->isClient) serviceEchoClient(fd);
            else serviceEchoServer(fd);
            continue;
         }
         if (record->isClient) continue;
         if (record->consumerPaused && record->autoPause &&
             record->pauseTicks > 0) {
            record->pauseTicks--;
            if (record->pauseTicks == 0) {
               record->consumerPaused = FALSE;
               record->autoPause = FALSE;
               if (record->sawZeroWindow) record->dropNextWindowUpdate = TRUE;
               logTestProgress(fd, "CONSUMER_RESUME");
               dbg(TRANSPORT_CHANNEL,
                   "Node %d TCP test consumer resumed fd %d%s\n", TOS_NODE_ID, fd,
                   record->dropNextWindowUpdate ?
                   "; dropping first reopening update" : "");
            }
         }
         consumeServerData(fd);
      }
   }

   event message_t* Receive.receive(message_t* msg, void* payload, uint8_t len) {
      pack *received;
      // Only route complete course packets.
      if (len != sizeof(pack)) return msg;

      received = (pack *)payload;
      // Pass only protocols owned by this node application.
      if (PACK_PROTOCOL(received) == PROTOCOL_PING ||
          PACK_PROTOCOL(received) == PROTOCOL_PINGREPLY ||
          PACK_PROTOCOL(received) == PROTOCOL_TCP) {
         if (call AMPacket.destination(msg) != AM_BROADCAST_ADDR) {
            processRouted(received);
         }
      }
      return msg;
   }

   event void CommandHandler.ping(uint16_t destination, uint8_t *payload) {
      pack p;
      makePack(&p, TOS_NODE_ID, destination, MAX_TTL, PROTOCOL_PING,
               nextSequenceNumber++, payload);
      if (destination == TOS_NODE_ID) processRouted(&p);
      else sendRouted(&p);
   }

   event void CommandHandler.floodPing(uint16_t destination,
                                       uint8_t *payload) {}

   event void CommandHandler.setRoutingMetric(uint8_t enabled) {
      call DistanceVector.setQualityMetric(enabled != 0);
   }

   event void CommandHandler.setTransportDropRule(
      uint16_t sourceAddress, uint16_t destinationAddress,
      uint8_t sourcePort, uint8_t destinationPort,
      uint8_t kind, uint8_t field, uint16_t value, uint16_t occurrence) {
      bool dataKind = kind == TCP_TEST_DROP_ANY_DATA;
      // Reject invalid rules before storing them for packet delivery.
      if (sourcePort == 0 || destinationPort == 0 || occurrence == 0 ||
          field > TCP_TEST_DROP_ACK ||
          (!dataKind && kind > TCP_CODE_PROBE)) {
         testDropRule.active = FALSE;
         dbg(PROJECT3_TGEN_CHANNEL,
             "t=%s node=%d conn=unknown event=TEST_DROP_RULE_REJECT state=DISABLED reason=invalid-arguments\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      memset(&testDropRule, 0, sizeof(testDropRule));
      testDropRule.active = TRUE;
      testDropRule.sourceAddress = sourceAddress;
      testDropRule.destinationAddress = destinationAddress;
      testDropRule.sourcePort = sourcePort;
      testDropRule.destinationPort = destinationPort;
      testDropRule.kind = kind;
      testDropRule.field = field;
      testDropRule.value = value;
      testDropRule.occurrence = occurrence;
      dbg(PROJECT3_TGEN_CHANNEL,
          "t=%s node=%d conn=%d:%d->%d:%d event=TEST_DROP_RULE_ARM state=ARMED kind=%d field=%s value=%d occurrence=%d\n",
          sim_time_string(), TOS_NODE_ID, sourceAddress, sourcePort,
          destinationAddress, destinationPort, kind,
          field == TCP_TEST_DROP_ACK ? "ack" : "seq", value, occurrence);
   }

   event void CommandHandler.printNeighbors() {
      call NeighborDiscovery.print();
   }

   event void CommandHandler.printRouteTable() {
      call DistanceVector.print();
   }

   event void CommandHandler.printLinkState() {}

   event void CommandHandler.printDistanceVector() {
      call DistanceVector.print();
   }

   event void CommandHandler.setAppServer() {}
   event void CommandHandler.setAppClient() {}

   event void CommandHandler.setTestServer(uint16_t address,
                                           uint8_t listenPort) {
      socket_addr_t local;
      socket_t fd;

      if (address != TOS_NODE_ID || listenPort == 0) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d rejected invalid TCP server command\n", TOS_NODE_ID);
         return;
      }
      if (serverSocket != SOCKET_NONE) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d already has a TCP test listener\n", TOS_NODE_ID);
         return;
      }

      fd = call Transport.socket();
      if (fd == SOCKET_NONE) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d cannot allocate TCP listener\n", TOS_NODE_ID);
         return;
      }
      local.addr = address;
      local.port = listenPort;
      if (call Transport.bind(fd, &local) != SOCKET_OK ||
          call Transport.listen(fd) != SOCKET_OK) {
         call Transport.release(fd);
         dbg(TRANSPORT_CHANNEL,
             "Node %d failed to bind TCP listener port %d\n",
             TOS_NODE_ID, listenPort);
         return;
      }
      serverSocket = fd;
      serverEchoMode = FALSE;
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP test server listening on port %d\n",
          TOS_NODE_ID, listenPort);
   }

   event void CommandHandler.setEchoServer(uint16_t address,
                                            uint8_t listenPort) {
      socket_addr_t local;
      socket_t fd;
      // A listener binds only this node's address and an unused port.
      if (address != TOS_NODE_ID || listenPort == 0 ||
          serverSocket != SOCKET_NONE) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=ECHO_SERVER_ERROR reason=invalid-address-or-in-use\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      // Allocate, bind, then listen before publishing the listener descriptor.
      fd = call Transport.socket();
      if (fd == SOCKET_NO_RESOURCES) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=ECHO_SERVER_ERROR reason=no-resources\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      local.addr = address;
      local.port = listenPort;
      if (call Transport.bind(fd, &local) != SOCKET_OK ||
          call Transport.listen(fd) != SOCKET_OK) {
         call Transport.release(fd);
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=ECHO_SERVER_ERROR reason=bind-or-listen-failed\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      serverSocket = fd;
      serverEchoMode = TRUE;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d event=ECHO_LISTEN local=%d:%d\n",
          sim_time_string(), TOS_NODE_ID, fd, address, listenPort);
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d event=STREAM_SERVER_LISTEN local=%d:%d\n",
          sim_time_string(), TOS_NODE_ID, fd, address, listenPort);
   }

   event void CommandHandler.runSocketApiValidation() {
      socket_t allocated[MAX_NUM_OF_SOCKETS];
      socket_t accepted = SOCKET_NONE;
      socket_t fd;
      socket_addr_t local;
      socket_addr_t remote;
      uint8_t probe = 0;
      uint8_t count = 0;
      uint8_t i;
      int16_t readResult;
      int16_t releaseResult = SOCKET_OK;
      socket_result_t result;

      if (serverSocket == SOCKET_NONE || !serverEchoMode) {
         logSocketApiCheck("listener-ready", SOCKET_ERR_INVALID_STATE,
                           SOCKET_OK);
         return;
      }
      result = call Transport.endpoints(serverSocket, &local, &remote);
      if (result != SOCKET_OK) {
         logSocketApiCheck("listener-endpoints", result, SOCKET_OK);
         return;
      }

      socketApiValidationEnabled = TRUE;
      socketApiEmptyReadChecked = FALSE;
      socketApiEofChecked = FALSE;

      // Empty accept must return at once while the listener stays active.
      result = call Transport.accept(serverSocket, &accepted);
      logSocketApiCheck("accept-would-block", result, SOCKET_WOULD_BLOCK);

      // An invalid descriptor must fail before touching a receive buffer.
      readResult = call Transport.read(SOCKET_NONE, &probe, 1);
      logSocketApiCheck("read-invalid-descriptor", readResult,
                        SOCKET_ERR_INVALID_DESCRIPTOR);

      fd = call Transport.socket();
      if (fd == SOCKET_NO_RESOURCES) {
         logSocketApiCheck("bind-occupied-port", SOCKET_NO_RESOURCES,
                           SOCKET_ERR_ADDRESS_IN_USE);
      } else {
         result = call Transport.bind(fd, &local);
         logSocketApiCheck("bind-occupied-port", result,
                           SOCKET_ERR_ADDRESS_IN_USE);
         result = call Transport.release(fd);
         logSocketApiCheck("release-bind-probe", result, SOCKET_OK);
      }

      // Fill the table to prove exhaustion does not overwrite live entries.
      while (count < MAX_NUM_OF_SOCKETS) {
         fd = call Transport.socket();
         if (fd == SOCKET_NO_RESOURCES) break;
         allocated[count++] = fd;
      }
      fd = call Transport.socket();
      logSocketApiCheck("socket-table-full", fd, SOCKET_NO_RESOURCES);
      logSocketApiCheck("socket-table-capacity", count,
                        MAX_NUM_OF_SOCKETS - 1);
      for (i = 0; i < count; i++) {
         result = call Transport.release(allocated[i]);
         if (result != SOCKET_OK) releaseResult = result;
      }
      logSocketApiCheck("release-after-exhaustion", releaseResult,
                        SOCKET_OK);
   }

   void configureEchoClient(uint16_t clientAddress, uint16_t serverAddress,
                             uint8_t sourcePort, uint8_t destinationPort,
                             uint8_t tag, bool startImmediately,
                             bool streamMode) {
      socket_addr_t local;
      socket_addr_t remote;
      socket_t fd;
      // Bind each client to its explicit local port before connecting.
      if (clientAddress != TOS_NODE_ID || serverAddress == 0 ||
          serverAddress == TOS_NODE_ID ||
          sourcePort == 0 || destinationPort == 0) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=ECHO_CLIENT_ERROR reason=invalid-address\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      fd = call Transport.socket();
      if (fd == SOCKET_NO_RESOURCES) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=ECHO_CLIENT_ERROR reason=no-resources\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      local.addr = clientAddress;
      local.port = sourcePort;
      remote.addr = serverAddress;
      remote.port = destinationPort;
      if (call Transport.bind(fd, &local) != SOCKET_OK) {
         call Transport.release(fd);
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d event=ECHO_CLIENT_ERROR reason=bind-failed\n",
             sim_time_string(), TOS_NODE_ID, fd);
         return;
      }
      // Keep app offsets and the transport descriptor aligned by fd.
      memset(&testConnections[fd], 0, sizeof(test_connection_t));
      testConnections[fd].active = TRUE;
      testConnections[fd].isClient = TRUE;
      testConnections[fd].echoMode = TRUE;
      testConnections[fd].streamStarted = startImmediately;
      testConnections[fd].streamMode = streamMode;
      testConnections[fd].localAddress = clientAddress;
      testConnections[fd].remoteAddress = serverAddress;
      testConnections[fd].localPort = sourcePort;
      testConnections[fd].remotePort = destinationPort;
      testConnections[fd].echoSourceAddress = clientAddress;
      testConnections[fd].echoSourcePort = sourcePort;
      testConnections[fd].streamTag = tag;
      testConnections[fd].requestedBytes = PROJECT4_ECHO_MESSAGE_LENGTH;
      testConnections[fd].messageLength = PROJECT4_ECHO_MESSAGE_LENGTH;
      testConnections[fd].messageNumber = 1;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_CONNECT\n",
          sim_time_string(), TOS_NODE_ID, fd, clientAddress, sourcePort,
          serverAddress, destinationPort);
      // Stream tests wait for their separate start command.
      if (!startImmediately) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_CLIENT_PREPARED tag=%d\n",
             sim_time_string(), TOS_NODE_ID, fd, clientAddress, sourcePort,
             serverAddress, destinationPort, tag);
      }
      if (call Transport.connect(fd, &remote) != SOCKET_OK) {
         clearTestConnection(fd);
         call Transport.release(fd);
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d event=ECHO_CLIENT_ERROR reason=connect-failed\n",
             sim_time_string(), TOS_NODE_ID, fd);
      }
   }

   event void CommandHandler.setEchoClient(uint16_t clientAddress,
                                            uint16_t serverAddress,
                                            uint8_t sourcePort,
                                            uint8_t destinationPort) {
      configureEchoClient(clientAddress, serverAddress, sourcePort,
                          destinationPort, 0, TRUE, FALSE);
   }

   event void CommandHandler.setStreamClient(uint16_t clientAddress,
                                              uint16_t serverAddress,
                                              uint8_t sourcePort,
                                              uint8_t destinationPort,
                                              uint8_t tag) {
      configureEchoClient(clientAddress, serverAddress, sourcePort,
                          destinationPort, tag, FALSE, TRUE);
   }

   event void CommandHandler.startStreamClient(uint16_t clientAddress,
                                                uint8_t sourcePort) {
      socket_t fd;
      test_connection_t *record = NULL;
      if (clientAddress != TOS_NODE_ID || sourcePort == 0) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=STREAM_START_ERROR reason=invalid-endpoint\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      // Locate only this node's client record by its explicitly bound port.
      for (fd = 0; fd < MAX_NUM_OF_SOCKETS; fd++) {
         test_connection_t *candidate = testConnection(fd);
         if (candidate != NULL && candidate->isClient &&
             candidate->echoMode && candidate->localPort == sourcePort) {
            record = candidate;
            break;
         }
      }
      if (record == NULL) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=STREAM_START_ERROR local=%d:%d reason=unknown-client\n",
             sim_time_string(), TOS_NODE_ID, clientAddress, sourcePort);
         return;
      }
      // Starting the stream releases the producer for this connection only.
      record->streamStarted = TRUE;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_START tag=%d established=%d\n",
          sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
          record->localPort, record->remoteAddress, record->remotePort,
          record->streamTag, record->established);
      if (record->established) serviceEchoClient(fd);
   }

   event void CommandHandler.startNextStreamMessage(
       uint16_t clientAddress, uint8_t sourcePort, uint16_t messageLength) {
      socket_t fd;
      test_connection_t *record = NULL;
      if (clientAddress != TOS_NODE_ID || sourcePort == 0 ||
          messageLength != PROJECT4_ECHO_ISOLATION_MESSAGE_LENGTH) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=STREAM_NEXT_ERROR reason=invalid-arguments\n",
             sim_time_string(), TOS_NODE_ID);
         return;
      }
      // Find this client's state without changing other active connections.
      for (fd = 0; fd < MAX_NUM_OF_SOCKETS; fd++) {
         test_connection_t *candidate = testConnection(fd);
         if (candidate != NULL && candidate->isClient &&
             candidate->echoMode && candidate->localPort == sourcePort) {
            record = candidate;
            break;
         }
      }
      if (record == NULL || !record->streamMode ||
          !record->messageComplete || record->closeStarted ||
          record->echoFailed || record->mismatches != 0 ||
          record->requestedBytes + messageLength > TCP_MAX_TRANSFER_BYTES) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d event=STREAM_NEXT_ERROR local=%d:%d reason=not-ready\n",
             sim_time_string(), TOS_NODE_ID, clientAddress, sourcePort);
         return;
      }
      // Save per-message offsets while keeping stream totals cumulative.
      record->messageStartAccepted = record->acceptedBytes;
      record->messageStartConsumed = record->consumedBytes;
      record->messageLength = messageLength;
      record->messageNumber++;
      record->requestedBytes += messageLength;
      record->messageComplete = FALSE;
      record->echoNewlineSeen = FALSE;
      dbg(PROJECT4_APP_CHANNEL,
          "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_NEXT_MESSAGE message=%d length=%d\n",
          sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
          record->localPort, record->remoteAddress, record->remotePort,
          record->messageNumber, record->messageLength);
      if (record->established) serviceEchoClient(fd);
   }

   event void CommandHandler.setTestClient(uint16_t clientAddress,
                                           uint16_t serverAddress,
                                           uint8_t sourcePort,
                                           uint8_t destinationPort,
                                           uint16_t transferBytes) {
      socket_addr_t local;
      socket_addr_t remote;
      socket_t fd;

      if (clientAddress != TOS_NODE_ID || serverAddress == TOS_NODE_ID ||
          sourcePort == 0 || destinationPort == 0 ||
          transferBytes == 0 || transferBytes > TCP_MAX_TRANSFER_BYTES) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d rejected invalid TCP client command\n", TOS_NODE_ID);
         return;
      }

      fd = call Transport.socket();
      if (fd == SOCKET_NONE) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d cannot allocate TCP client\n", TOS_NODE_ID);
         return;
      }
      local.addr = TOS_NODE_ID;
      local.port = sourcePort;
      remote.addr = serverAddress;
      remote.port = destinationPort;
      if (call Transport.bind(fd, &local) != SOCKET_OK) {
         call Transport.release(fd);
         dbg(TRANSPORT_CHANNEL,
             "Node %d failed to bind TCP client port %d\n",
             TOS_NODE_ID, sourcePort);
         return;
      }

      memset(&testConnections[fd], 0, sizeof(test_connection_t));
      testConnections[fd].active = TRUE;
      testConnections[fd].isClient = TRUE;
      testConnections[fd].localAddress = clientAddress;
      testConnections[fd].remoteAddress = serverAddress;
      testConnections[fd].localPort = sourcePort;
      testConnections[fd].remotePort = destinationPort;
      testConnections[fd].requestedBytes = transferBytes;
      logTestProgress(fd, "CONN_ALLOC");
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP test client connecting to %d:%d for %d bytes\n",
          TOS_NODE_ID, serverAddress, destinationPort, transferBytes);
      if (call Transport.connect(fd, &remote) != SOCKET_OK) {
         clearTestConnection(fd);
         call Transport.release(fd);
         dbg(TRANSPORT_CHANNEL,
             "Node %d failed to start TCP connection\n", TOS_NODE_ID);
      }
   }

   event void CommandHandler.closeTestClient(uint16_t clientAddress,
                                             uint16_t serverAddress,
                                             uint8_t sourcePort,
                                             uint8_t destinationPort) {
      socket_t fd;
      test_connection_t *record;
      if (clientAddress != TOS_NODE_ID) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d rejected TCP close command: wrong target client\n",
             TOS_NODE_ID);
         return;
      }
      fd = findTestEndpoint(clientAddress, sourcePort, serverAddress,
                            destinationPort, TRUE);
      record = testConnection(fd);
      if (record == NULL) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d rejected TCP close command: no matching client\n",
             TOS_NODE_ID);
         return;
      }
      if (record->echoMode && record->streamMode) {
         if (!record->messageComplete || record->closeStarted) {
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d event=STREAM_CLOSE_ERROR reason=message-in-progress\n",
                sim_time_string(), TOS_NODE_ID, fd);
            return;
         }
         if (call Transport.close(fd) != SOCKET_OK) {
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d event=STREAM_CLOSE_ERROR reason=transport-rejected\n",
                sim_time_string(), TOS_NODE_ID, fd);
            return;
         }
         record->closeStarted = TRUE;
         logTestProgress(fd, "STREAM_CLOSE_REQUEST");
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_CLOSE_REQUEST\n",
             sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
             record->localPort, record->remoteAddress, record->remotePort);
         return;
      }
      record->closeRequested = TRUE;
      logTestProgress(fd, "CLIENT_CLOSE_REQUEST");
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP client close requested for %d:%d -> %d:%d\n",
          TOS_NODE_ID, clientAddress, sourcePort,
          serverAddress, destinationPort);
      maybeCloseClient(fd);
   }

   event void CommandHandler.pauseTestConsumer(uint16_t serverAddress,
                                                uint8_t listenPort,
                                                uint16_t clientAddress,
                                                uint8_t sourcePort) {
      socket_t fd;
      test_connection_t *record;
      if (serverAddress != TOS_NODE_ID) return;
      fd = findTestEndpoint(serverAddress, listenPort, clientAddress,
                            sourcePort, FALSE);
      record = testConnection(fd);
      if (record == NULL) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d cannot pause unknown TCP consumer %d:%d -> %d:%d\n",
             TOS_NODE_ID, clientAddress, sourcePort, serverAddress, listenPort);
         return;
      }
      record->consumerPaused = TRUE;
      record->autoPause = FALSE;
      record->pauseTicks = 0;
      logTestProgress(fd, "CONSUMER_PAUSE");
      if (record->echoMode) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=CONSUMER_PAUSE\n",
             sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
             record->localPort, record->remoteAddress, record->remotePort);
      }
      dbg(TRANSPORT_CHANNEL,
          "Node %d paused TCP consumer fd %d for %d:%d -> %d:%d\n",
          TOS_NODE_ID, fd, clientAddress, sourcePort, serverAddress, listenPort);
   }

   event void CommandHandler.resumeTestConsumer(uint16_t serverAddress,
                                                 uint8_t listenPort,
                                                 uint16_t clientAddress,
                                                 uint8_t sourcePort) {
      socket_t fd;
      test_connection_t *record;
      if (serverAddress != TOS_NODE_ID) return;
      fd = findTestEndpoint(serverAddress, listenPort, clientAddress,
                            sourcePort, FALSE);
      record = testConnection(fd);
      if (record == NULL) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d cannot resume unknown TCP consumer %d:%d -> %d:%d\n",
             TOS_NODE_ID, clientAddress, sourcePort, serverAddress, listenPort);
         return;
      }
      record->consumerPaused = FALSE;
      record->autoPause = FALSE;
      record->pauseTicks = 0;
      logTestProgress(fd, "CONSUMER_RESUME");
      if (record->echoMode) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=CONSUMER_RESUME\n",
             sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
             record->localPort, record->remoteAddress, record->remotePort);
      }
      dbg(TRANSPORT_CHANNEL,
          "Node %d resumed TCP consumer fd %d for %d:%d -> %d:%d\n",
          TOS_NODE_ID, fd, clientAddress, sourcePort, serverAddress, listenPort);
      if (record->echoMode) serviceEchoServer(fd);
      else consumeServerData(fd);
   }

   event void Transport.connectionEstablished(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      if (record != NULL && record->isClient) {
         // Connect completes here; the earlier request only started the handshake.
         record->established = TRUE;
         if (record->echoMode) {
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_ESTABLISHED tag=%d\n",
                sim_time_string(), TOS_NODE_ID, fd, record->localAddress,
                record->localPort, record->remoteAddress, record->remotePort,
                record->streamTag);
         }
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP client fd %d established\n", TOS_NODE_ID, fd);
         if (record->echoMode) {
            if (record->streamStarted) serviceEchoClient(fd);
         } else {
            queueClientData(fd);
         }
      } else {
         socket_t accepted = SOCKET_NONE;
         socket_result_t acceptResult;
         socket_addr_t local;
         socket_addr_t remote;
         if (serverSocket == SOCKET_NONE) return;
         // Accept one completed child; never wait for another handshake here.
         acceptResult = call Transport.accept(serverSocket, &accepted);
         if (acceptResult == SOCKET_WOULD_BLOCK) return;
         if (acceptResult != SOCKET_OK) {
            dbg(TRANSPORT_CHANNEL,
                "Node %d TCP listener could not accept a connection: result %d\n",
                TOS_NODE_ID, acceptResult);
            return;
         }
         if (call Transport.endpoints(accepted, &local, &remote) != SOCKET_OK) {
            call Transport.release(accepted);
            return;
         }
         // Give the returned descriptor its own application state.
         memset(&testConnections[accepted], 0, sizeof(test_connection_t));
         testConnections[accepted].active = TRUE;
         testConnections[accepted].established = TRUE;
         testConnections[accepted].localAddress = local.addr;
         testConnections[accepted].remoteAddress = remote.addr;
         testConnections[accepted].localPort = local.port;
         testConnections[accepted].remotePort = remote.port;
         testConnections[accepted].echoMode = serverEchoMode;
         // The first accepted socket checks that an open empty read blocks.
         if (serverEchoMode && socketApiValidationEnabled &&
             !socketApiEmptyReadChecked) {
            uint8_t probe = 0;
            int16_t readResult = call Transport.read(accepted, &probe, 1);
            logSocketApiCheck("read-open-empty-would-block", readResult,
                              SOCKET_WOULD_BLOCK);
            socketApiEmptyReadChecked = TRUE;
         }
         if (serverEchoMode) {
            testConnections[accepted].requestedBytes =
               PROJECT4_ECHO_MESSAGE_LENGTH;
            testConnections[accepted].echoMessageLength =
               PROJECT4_ECHO_MESSAGE_LENGTH;
            testConnections[accepted].echoMessageNumber = 1;
            testConnections[accepted].echoSourceAddress = remote.addr;
            testConnections[accepted].echoSourcePort = remote.port;
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=STREAM_ACCEPTED\n",
                sim_time_string(), TOS_NODE_ID, accepted,
                local.addr, local.port, remote.addr, remote.port);
         } else {
            testConnections[accepted].consumerPaused = TRUE;
            // The built-in pause keeps the flow-control demo deterministic.
            testConnections[accepted].autoPause = TRUE;
            testConnections[accepted].pauseTicks =
               TCP_CONSUMER_PAUSE_MS / TCP_CONSUMER_INTERVAL_MS;
         }
         logTestProgress(accepted, "CONN_ACCEPT");
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP server accepted connection fd %d\n",
             TOS_NODE_ID, fd);
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP test consumer paused for %d ms\n",
             TOS_NODE_ID, TCP_CONSUMER_PAUSE_MS);
      }
   }

   event void Transport.sendReady(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      // A send-ready event means retry pending socket work for this fd.
      if (record != NULL && record->echoMode && !record->isClient) {
         serviceEchoServer(fd);
         return;
      }
      if (record != NULL && record->echoMode && record->isClient) {
         serviceEchoClient(fd);
         return;
      }
      if (record != NULL && record->isClient) {
         record->acknowledgedBytes = call Transport.sendAcknowledged(fd);
         queueClientData(fd);
         maybeCloseClient(fd);
      }
   }

   event void Transport.dataReceived(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      if (record == NULL) return;
      // Use the notification to try a read; it does not promise a full chunk.
      if (record->echoMode && record->isClient) {
         serviceEchoClient(fd);
         return;
      }
      if (record->isClient) return;
      if (record->echoMode) {
         serviceEchoServer(fd);
         return;
      }
      // Packet reception only notifies; the independent timer drives application reads.
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP data buffered on fd %d; timer-driven consumer will read it\n",
          TOS_NODE_ID, fd);
   }

   event void Transport.connectionClosed(socket_t fd) {
      test_connection_t *record = testConnection(fd);
      if (record == NULL) return;
      // Report success only after transport finishes the graceful close.
      if (!record->isClient) {
         if (record->echoMode) {
            bool success = record->consumedBytes > 0 &&
                           record->consumedBytes == record->echoSentBytes &&
                           record->echoNewlineSeen && record->mismatches == 0;
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_SERVER_SUMMARY received=%d echoed=%d result=%s\n",
                sim_time_string(), TOS_NODE_ID, fd,
                record->localAddress, record->localPort,
                record->remoteAddress, record->remotePort,
                record->consumedBytes, record->echoSentBytes,
                success ? "OK" : "FAIL");
         }
         logTestProgress(fd, "APP_CONTENT_RESULT");
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP server connection %d:%d -> %d:%d closed after %d bytes; mismatches %d\n",
             TOS_NODE_ID, record->remoteAddress, record->remotePort,
             record->localAddress, record->localPort,
             record->consumedBytes, record->mismatches);
      } else {
         record->acknowledgedBytes = call Transport.sendAcknowledged(fd);
         if (record->echoMode) {
            bool success = record->acceptedBytes == record->requestedBytes &&
                           record->acknowledgedBytes == record->requestedBytes &&
                           record->consumedBytes == record->requestedBytes &&
                           record->echoNewlineSeen &&
                           record->mismatches == 0 && !record->echoFailed;
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_CLIENT_SUMMARY sent=%d acked=%d echoed=%d mismatches=%d result=%s\n",
                sim_time_string(), TOS_NODE_ID, fd,
                record->localAddress, record->localPort,
                record->remoteAddress, record->remotePort,
                record->acceptedBytes, record->acknowledgedBytes,
                record->consumedBytes, record->mismatches,
                success ? "OK" : "FAIL");
         } else {
            logTestProgress(fd,
                record->acceptedBytes == record->requestedBytes &&
                record->acknowledgedBytes == record->requestedBytes ?
                   "APP_CLOSE_SUCCESS" : "APP_CLOSE_FAILURE");
            dbg(TRANSPORT_CHANNEL,
                "Node %d TCP client %d:%d -> %d:%d close %s: accepted %d acknowledged %d of %d\n",
                TOS_NODE_ID, record->localAddress, record->localPort,
                record->remoteAddress, record->remotePort,
                record->acceptedBytes == record->requestedBytes &&
                record->acknowledgedBytes == record->requestedBytes ?
                   "succeeded" : "failed",
                record->acceptedBytes, record->acknowledgedBytes,
                record->requestedBytes);
         }
      }
      clearTestConnection(fd);
   }

   event void Transport.connectionFailed(socket_t fd,
                                         socket_result_t result) {
      test_connection_t *record = testConnection(fd);
      // Capture final counters before clearing the app record.
      if (record != NULL && record->isClient)
         record->acknowledgedBytes = call Transport.sendAcknowledged(fd);
      logTestProgress(fd, "APP_TRANSFER_FAILURE");
      dbg(TRANSPORT_CHANNEL,
          "Node %d TCP connection fd %d failed, reason %d\n",
          TOS_NODE_ID, fd, result);
      if (record != NULL && record->isClient && record->echoMode) {
         dbg(PROJECT4_APP_CHANNEL,
             "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_CLIENT_SUMMARY sent=%d echoed=%d mismatches=%d result=FAIL reason=%d\n",
             sim_time_string(), TOS_NODE_ID, fd,
             record->localAddress, record->localPort,
             record->remoteAddress, record->remotePort,
             record->acceptedBytes, record->consumedBytes,
             record->mismatches, result);
      } else if (record != NULL && record->isClient) {
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP client transfer failed: accepted %d acknowledged %d of %d\n",
             TOS_NODE_ID, record->acceptedBytes, record->acknowledgedBytes,
             record->requestedBytes);
      } else if (record != NULL) {
         if (record->echoMode) {
            dbg(PROJECT4_APP_CHANNEL,
                "t=%s node=%d fd=%d conn=%d:%d->%d:%d event=ECHO_SERVER_SUMMARY received=%d echoed=%d result=FAIL\n",
                sim_time_string(), TOS_NODE_ID, fd,
                record->localAddress, record->localPort,
                record->remoteAddress, record->remotePort,
                record->consumedBytes, record->echoSentBytes);
         } else {
            dbg(TRANSPORT_CHANNEL,
                "Node %d TCP server consumer ended after %d bytes; mismatches %d\n",
                TOS_NODE_ID, record->consumedBytes, record->mismatches);
         }
      }
      clearTestConnection(fd);
   }

   command error_t TransportNetwork.send(uint16_t destination,
                                         const uint8_t *payload) {
      pack p;
      const tcp_segment_t *segment = (const tcp_segment_t *)payload;
      socket_t fd;
      test_connection_t *record;
      // Each transport transmission, including a retry, gets a fresh network packet ID.
      // Wrap each transport segment in the existing routed packet format.
      makePack(&p, TOS_NODE_ID, destination, MAX_TTL, PROTOCOL_TCP,
               nextSequenceNumber++, payload);
      fd = findTestEndpoint(TOS_NODE_ID, segment->srcPort, destination,
                            segment->destPort, FALSE);
      record = testConnection(fd);
      if (record != NULL && segment->kindLength == TCP_CODE_ACK &&
          segment->window == 0) {
         record->sawZeroWindow = TRUE;
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP test receiver advertised zero window on fd %d\n",
             TOS_NODE_ID, fd);
      }
      if (record != NULL && record->dropNextWindowUpdate &&
          segment->kindLength == TCP_CODE_ACK &&
          segment->window > 0) {
         record->dropNextWindowUpdate = FALSE;
         dbg(TRANSPORT_CHANNEL,
             "Node %d TCP test dropped reopening window update packet %d\n",
             TOS_NODE_ID, p.seq);
         return SUCCESS;
      }
      if (destination == TOS_NODE_ID) {
         processRouted(&p);
         return SUCCESS;
      }
      return sendRouted(&p) ? SUCCESS : FAIL;
   }

   void processRouted(pack *p) {
      uint16_t next;
      uint8_t cost;

      // Drop expired packets before delivery or forwarding.
      if (PACK_TTL(p) == 0) return;
      // Drop hooks run before normal delivery or routing and remain off by default.
      if (shouldDropTestPacket(p, sizeof(pack))) return;
      // Deliver local packets to transport and forward the other protocols.
      if (p->dest == TOS_NODE_ID) {
         if (PACK_PROTOCOL(p) == PROTOCOL_TCP) {
            call Transport.receive(p);
         } else if (PACK_PROTOCOL(p) == PROTOCOL_PING) {
            pack reply;
            makePack(&reply, TOS_NODE_ID, p->src, MAX_TTL,
                     PROTOCOL_PINGREPLY, nextSequenceNumber++, p->payload);
            sendRouted(&reply);
         } else if (PACK_PROTOCOL(p) == PROTOCOL_PINGREPLY) {
            dbg(ROUTING_CHANNEL,
                "Node %d received ping reply from %d seq %d\n",
                TOS_NODE_ID, p->src, p->seq);
         }
         return;
      }

      if (PACK_TTL(p) <= 1 ||
          !call DistanceVector.nextHop(p->dest, &next, &cost)) {
         dbg(ROUTING_CHANNEL,
             "Node %d dropped routed packet src %d dest %d seq %d\n",
             TOS_NODE_ID, p->src, p->dest, p->seq);
         return;
      }

      // Lower the TTL once before sending to the next hop.
      PACK_SET_TTL(p, PACK_TTL(p) - 1);
      // Each forwarding event handles one packet, so routing work stays bounded.
      if (call Sender.send(*p, next) == SUCCESS) {
         dbg(ROUTING_CHANNEL,
             "Node %d Routing Packet - src: %d, dest: %d, seq: %d, next hop: %d, cost: %d\n",
             TOS_NODE_ID, p->src, p->dest, p->seq, next, cost);
      } else {
         dbg(ROUTING_CHANNEL,
             "Node %d dropped routed packet seq %d: send queue full\n",
             TOS_NODE_ID, p->seq);
      }
   }

   bool sendRouted(pack *p) {
      uint16_t next;
      uint8_t cost;
      if (p->dest == TOS_NODE_ID) return FALSE;
      // Resolve the next hop on every send so retries use repaired or changed routes.
      // Resolve the current route for each packet and retry.
      if (!call DistanceVector.nextHop(p->dest, &next, &cost)) {
         dbg(ROUTING_CHANNEL,
             "Node %d dropped packet src %d dest %d seq %d: no route\n",
             TOS_NODE_ID, p->src, p->dest, p->seq);
         return FALSE;
      }
      if (call Sender.send(*p, next) == SUCCESS) {
         dbg(ROUTING_CHANNEL,
             "Node %d Routing Packet - src: %d, dest: %d, seq: %d, next hop: %d, cost: %d\n",
             TOS_NODE_ID, p->src, p->dest, p->seq, next, cost);
         return TRUE;
      }
      return FALSE;
   }

   void makePack(pack *p, uint16_t src, uint16_t dest, uint8_t ttl,
                 uint8_t protocol, uint16_t seq, const void *payload) {
      // Preserve the course header and copy only its fixed payload size.
      p->src = src;
      p->dest = dest;
      p->seq = seq;
      p->ttlProtocol = ((ttl & 0x0f) << 4) | (protocol & 0x0f);
      memcpy(p->payload, payload, PACKET_MAX_PAYLOAD_SIZE);
   }
}
