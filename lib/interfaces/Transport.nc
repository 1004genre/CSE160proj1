#include "../../includes/packet.h"
#include "../../includes/socket.h"

/**
 * The Transport interface handles sockets and is a layer of abstraction
 * above TCP. This will be used by the application layer to set up TCP
 * packets. Internally the system will be handling syn/ack/data/fin
 * Transport packets.
 *
 * @project
 *   Transmission Control Protocol
 * @author
 *      Alex Beltran - abeltran2@ucmerced.edu
 * @date
 *   2013/11/12
 */

interface Transport{
   // A successful connect request completes later through this event.
   event void connectionEstablished(socket_t fd);
   event void sendReady(socket_t fd);
   event void dataReceived(socket_t fd);
   event void connectionClosed(socket_t fd);
   // A failed handshake reports SOCKET_ERR_CONNECTION_FAILED here.
   event void connectionFailed(socket_t fd, socket_result_t result);

   /**
    * Get a socket if there is one available.
    * @Side Client/Server
    * @return
    *    socket_t - a file descriptor, or SOCKET_NO_RESOURCES if the table is full.
    */
   command socket_t socket();

   /**
    * Bind a socket with an address.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       you are binding.
    * @param
    *    socket_addr_t *addr: the source port and source address that
    *       you are biding to the socket, fd.
    * @Side Client/Server
    * @return SOCKET_OK or a named socket error.
    */
   command socket_result_t bind(socket_t fd, socket_addr_t *addr);

   /**
    * Return one completed connection without waiting.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that is attempting an accept. remember, only do on listen. 
    * @side Server
    * @return SOCKET_OK and acceptedFd set when a connection is ready,
    *    SOCKET_WOULD_BLOCK when none is ready, or a named error.
    *    This is local; the listener stays active.
    */
   command socket_result_t accept(socket_t fd, socket_t *acceptedFd);

   /**
    * Write to the socket from a buffer. This data will eventually be
    * transmitted through your TCP implimentation.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that is attempting a write.
    * @param
    *    uint8_t *buff: the buffer data that you are going to wrte from.
    * @param
    *    uint16_t bufflen: The amount of data that you are trying to
    *       submit.
    * @Side For your project, only client side. This could be both though.
    * Copies an accepted prefix into transport storage. Acceptance is not
    * acknowledgment or delivery. Retry only the unaccepted suffix.
    * @return a positive byte count, zero for a zero-length write,
    *    SOCKET_WOULD_BLOCK when no bytes fit, or a named error.
    * Each connection accepts at most TCP_MAX_TRANSFER_BYTES total to avoid seq wrap.
    */
   command int16_t write(socket_t fd, uint8_t *buff, uint16_t bufflen);

   // Return cumulative application data bytes acknowledged on this connection.
   command uint16_t sendAcknowledged(socket_t fd);

   // Copy the connection's local/remote addresses and ports for app-side matching.
   command socket_result_t endpoints(socket_t fd, socket_addr_t *local,
                                     socket_addr_t *remote);

   /**
    * This will pass the packet so you can handle it internally. 
    * @param
    *    pack *package: the TCP packet that you are handling.
    * @Side Client/Server 
    * @return uint16_t - return SUCCESS if you are able to handle this
    *    packet or FAIL if there are errors.
    */
   command error_t receive(pack* package);

   /**
    * Read from the socket and write this data to the buffer. This data
    * is obtained from your TCP implimentation.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that is attempting a read.
    * @param
    *    uint8_t *buff: the buffer that is being written.
    * @param
    *    uint16_t bufflen: the amount of data that can be written to the
    *       buffer.
    * @Side For your project, only server side. This could be both though.
    * Returns and consumes any available in-order prefix. Segment boundaries
    * are not messages. A positive capacity returns SOCKET_EOF only after peer
    * close and all buffered bytes have been read.
    * @return a positive byte count, zero for zero capacity or EOF,
    *    SOCKET_WOULD_BLOCK when the connection is open and empty, or an error.
    */
   command int16_t read(socket_t fd, uint8_t *buff, uint16_t bufflen);

   /**
    * Attempts a connection to an address.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that you are attempting a connection with. 
    * @param
    *    socket_addr_t *addr: the destination address and port where
    *       you will atempt a connection.
    * @side Client
    * @return SOCKET_OK when setup starts, followed by an established or
    *    failed event, or a named error.
    */
   command socket_result_t connect(socket_t fd, socket_addr_t * addr);

   /**
    * Closes the socket.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that you are closing. 
    * @side Client/Server
    * @return SOCKET_OK or a named socket error.
    */
   command socket_result_t close(socket_t fd);

   /**
    * A hard close, which is not graceful. This portion is optional.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that you are hard closing. 
    * @side Client/Server
    * @return SOCKET_OK or a named socket error.
    */
   command socket_result_t release(socket_t fd);

   /**
    * Listen to the socket and wait for a connection.
    * @param
    *    socket_t fd: file descriptor that is associated with the socket
    *       that you are hard closing. 
    * @side Server
    * @return SOCKET_OK or a named socket error.
    */
   command socket_result_t listen(socket_t fd);
}
