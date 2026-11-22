#include "CSecureTransport.h"
#include <string.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

SSLContextRef hostdeck_st_create_client(void) {
    SSLContextRef context = SSLCreateContext(kCFAllocatorDefault, kSSLClientSide, kSSLStreamType);
    if (context == NULL) return NULL;
    if (SSLSetProtocolVersionMin(context, kTLSProtocol12) != errSecSuccess
        || SSLSetProtocolVersionMax(context, kTLSProtocol12) != errSecSuccess
        || SSLSetSessionOption(context, kSSLSessionOptionBreakOnServerAuth, true) != errSecSuccess) {
        CFRelease(context);
        return NULL;
    }
    return context;
}

OSStatus hostdeck_st_set_io(SSLContextRef context, SSLReadFunc readFunc, SSLWriteFunc writeFunc,
                          SSLConnectionRef connection) {
    OSStatus status = SSLSetIOFuncs(context, readFunc, writeFunc);
    if (status != errSecSuccess) return status;
    return SSLSetConnection(context, connection);
}

OSStatus hostdeck_st_set_peer(SSLContextRef context, const char *serverName,
                            const void *peerID, size_t peerIDLength) {
    if (serverName != NULL) {
        OSStatus status = SSLSetPeerDomainName(context, serverName, strlen(serverName));
        if (status != errSecSuccess) return status;
    }
    return SSLSetPeerID(context, peerID, peerIDLength);
}

OSStatus hostdeck_st_handshake(SSLContextRef context) {
    return SSLHandshake(context);
}

OSStatus hostdeck_st_copy_peer_trust(SSLContextRef context, SecTrustRef *trust) {
    return SSLCopyPeerTrust(context, trust);
}

OSStatus hostdeck_st_read(SSLContextRef context, void *data, size_t length, size_t *processed) {
    return SSLRead(context, data, length, processed);
}

OSStatus hostdeck_st_write(SSLContextRef context, const void *data, size_t length, size_t *processed) {
    return SSLWrite(context, data, length, processed);
}

OSStatus hostdeck_st_close(SSLContextRef context) {
    return SSLClose(context);
}

#pragma clang diagnostic pop
