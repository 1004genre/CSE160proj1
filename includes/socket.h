#ifndef __SOCKET_H__
#define __SOCKET_H__

#include "tcp.h"

enum{
    // Each record owns its connection state; multiple records may coexist per node.
    MAX_NUM_OF_SOCKETS = 10,
    // A listener may track two handshakes or completed accepts at a time.
    LISTEN_BACKLOG = 2,
    ROOT_SOCKET_ADDR = 255,
    ROOT_SOCKET_PORT = 255,
    SOCKET_BUFFER_SIZE = 128,
    SOCKET_NONE = 255,
    SOCKET_NO_RESOURCES = SOCKET_NONE,
};

enum socket_state{
    CLOSED,
    LISTEN,
    ESTABLISHED,
    SYN_SENT,
    SYN_RCVD,
    FIN_WAIT_1,
    FIN_WAIT_2,
    LAST_ACK,
    TIME_WAIT,
};


typedef nx_uint8_t nx_socket_port_t;
typedef uint8_t socket_port_t;

// socket_addr_t is a simplified version of an IP connection.
typedef nx_struct socket_addr_t{
    nx_socket_port_t port;
    nx_uint16_t addr;
}socket_addr_t;


// File descripter id. Each id is associated with a socket_store_t
typedef uint8_t socket_t;
typedef int16_t socket_result_t;

enum socket_result_code {
    SOCKET_OK = 0,
    SOCKET_ERR_INVALID_DESCRIPTOR = -1,
    SOCKET_ERR_INVALID_STATE = -2,
    SOCKET_ERR_INVALID_ADDRESS = -3,
    SOCKET_ERR_ADDRESS_IN_USE = -4,
    SOCKET_ERR_NO_RESOURCES = -5,
    SOCKET_ERR_CONNECTION_FAILED = -6,
    SOCKET_WOULD_BLOCK = -7,
    // For read, zero means EOF only when capacity is positive.
    SOCKET_EOF = 0,
};

// State for a bounded transport connection or listener.
typedef struct socket_store_t{
    bool allocated;
    bool accepted; // accept() returns this connection only once.
    enum socket_state state;
    socket_t listenerFd; // Incoming connection's listener, or SOCKET_NONE.
    uint16_t localAddr;
    socket_port_t localPort;
    uint16_t remoteAddr;
    socket_port_t remotePort;
    uint16_t remoteInitialSequence;
    uint8_t sendBuff[SOCKET_BUFFER_SIZE];
    // Buffer holds outstanding prefix plus unsent suffix; totals track accepted/ACKed.
    uint16_t sendLength;
    uint16_t sendTotal;
    uint16_t sendAcked;
    // sendUna is oldest unacked; sendNext is next unsent sequence position.
    uint16_t sendNext;
    uint16_t sendUna;
    uint8_t senderWindow; // Local fixed upper bound for outstanding data.
    uint8_t peerWindow;   // Latest window from a valid peer ACK or handshake.
    // Each connection owns its congestion window and slow-start threshold.
    uint8_t congestionWindow;
    uint8_t slowStartThreshold;
    uint16_t congestionCredit;
    uint8_t duplicateAcks;
    bool fastRecoveryActive;
    uint8_t rcvdBuff[SOCKET_BUFFER_SIZE];
    // rcvLength is received data not yet consumed by the local test application.
    uint16_t rcvLength;
    uint16_t rcvTotal;
    uint16_t rcvNext;
    tcp_segment_t lastSegment;
    tcp_segment_t handshakeReply;
    bool hasOutstanding;
    bool controlOutstanding;
    bool sendPending; // App-accepted data awaits a later bounded send batch.
    bool retransmitPending;
    uint16_t retransmitCursor;
    uint16_t retransmitEnd;
    bool persistProbing; // A queued sender waits for a response while peer window is zero.
    bool closeRequested;
    bool peerFinReceived;
    bool localFinAcknowledged;
    bool timeWaitExpired;
    // A shared timer ticks these per-connection retry and TIME_WAIT counters.
    uint8_t retries;
    uint8_t elapsedSeconds;
    uint8_t timeWaitSeconds;
}socket_store_t;

#endif
