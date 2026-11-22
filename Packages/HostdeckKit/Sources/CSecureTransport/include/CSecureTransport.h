// Thin wrappers over the SecureTransport calls HostdeckFTP needs. SecureTransport is deprecated
// (still shipped, TLS 1.2 at most), but it is the only system TLS stack that can start TLS on an
// already open connection (FTP `AUTH TLS`) and resume one session on several connections
// (`SSLSetPeerID`), which FTPS data channels need. Swift cannot silence one deprecation, so the
// calls live here, with the warning switched off for this file only.
#ifndef HOSTDECK_CSECURETRANSPORT_H
#define HOSTDECK_CSECURETRANSPORT_H

#include <Security/Security.h>

CF_ASSUME_NONNULL_BEGIN

/// A client context limited to TLS 1.2 that stops after the server's certificate arrives
/// (`errSSLPeerAuthCompleted`) and leaves its verification to the caller. NULL on failure.
SSLContextRef _Nullable hostdeck_st_create_client(void) CF_RETURNS_RETAINED;

OSStatus hostdeck_st_set_io(SSLContextRef context, SSLReadFunc readFunc, SSLWriteFunc writeFunc,
                          SSLConnectionRef connection);

/// `serverName` (NULL: none) goes into SNI; contexts with equal `peerID` bytes resume one session.
OSStatus hostdeck_st_set_peer(SSLContextRef context, const char *_Nullable serverName,
                            const void *peerID, size_t peerIDLength);

OSStatus hostdeck_st_handshake(SSLContextRef context);

OSStatus hostdeck_st_copy_peer_trust(SSLContextRef context, SecTrustRef _Nullable *_Nonnull CF_RETURNS_RETAINED trust);

OSStatus hostdeck_st_read(SSLContextRef context, void *data, size_t length, size_t *processed);

OSStatus hostdeck_st_write(SSLContextRef context, const void *data, size_t length, size_t *processed);

/// Sends close_notify.
OSStatus hostdeck_st_close(SSLContextRef context);

CF_ASSUME_NONNULL_END

#endif
