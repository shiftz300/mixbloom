// Classic channel protocol based on Blue Bloom ClassicXPC.m (MIT).
// Only an already paired device selected through IOBluetooth is eligible.
#import <xpc/xpc.h>
#include <fcntl.h>

// One media SDU per bluetoothd read. With a STREAM socket, POLLOUT
// must mean the previous payload has been entirely consumed.
static BOOL configureMediaFD(int fd, int mtu) {
    int flags = fcntl(fd,F_GETFL), one = 1, type = 0, size = 0, low = 0;
    socklen_t n = sizeof(int);
    return mtu > 0 && mtu <= UINT16_MAX && flags >= 0 &&
        !getsockopt(fd,SOL_SOCKET,SO_TYPE,&type,&n) && type == SOCK_STREAM &&
        !fcntl(fd,F_SETFL,flags | O_NONBLOCK) &&
        !setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof one) &&
        !setsockopt(fd,SOL_SOCKET,SO_SNDBUF,&mtu,sizeof mtu) &&
        !getsockopt(fd,SOL_SOCKET,SO_SNDBUF,&size,&n) && size >= mtu &&
        !setsockopt(fd,SOL_SOCKET,SO_SNDLOWAT,&size,sizeof size) &&
        !getsockopt(fd,SOL_SOCKET,SO_SNDLOWAT,&low,&n) && low == size;
}

enum { CheckIn=1, StateChanged=6, AfterCheckIn=10, PairedDevices=12,
       ChannelOpened=27, ChannelClosed=28, OpenChannel=29, CloseChannel=30, LookupPeer=44 };
static xpc_object_t message(int64_t op, xpc_object_t args) {
    xpc_object_t m = xpc_dictionary_create_empty();
    xpc_dictionary_set_int64(m,"kCBMsgId",op);
    if (args) xpc_dictionary_set_value(m,"kCBMsgArgs",args);
    return m;
}
@interface MediaSession : NSObject
@property(strong) xpc_connection_t connection;
@property(strong) NSUUID *peer;
@property BOOL ready, failed, opening, rejected;
@property int fd;
@property unsigned mtu;
@end
@implementation MediaSession
- (instancetype)init {
    if ((self = [super init])) _fd = -1;
    return self;
}
- (void)event:(xpc_object_t)e {
    if (!_connection) return;
    if (xpc_get_type(e) == XPC_TYPE_ERROR) { _failed = YES; return; }
    if (xpc_get_type(e) != XPC_TYPE_DICTIONARY) return;
    xpc_object_t a = xpc_dictionary_get_value(e,"kCBMsgArgs");
    if (!a || xpc_get_type(a) != XPC_TYPE_DICTIONARY) return;
    int64_t op = xpc_dictionary_get_int64(e,"kCBMsgId");
    if (op == StateChanged) {
        _ready = xpc_dictionary_get_int64(a,"kCBMsgArgState")==5;
        if (!_ready && _peer) _failed = YES;
        return;
    }
    if (xpc_dictionary_get_int64(a,"kCBMsgArgPSM") != psm) return;
    const uint8_t *uuid = xpc_dictionary_get_uuid(a,"kCBMsgArgDeviceUUID");
    if (uuid && ![_peer isEqual:[[NSUUID alloc] initWithUUIDBytes:uuid]]) return;
    if (op == ChannelClosed) _failed = YES;
    if (op != ChannelOpened || !_opening || _failed) return;
    _opening = NO;
    int64_t result = xpc_dictionary_get_int64(a,"kCBMsgArgResult");
    if (result) {
        fprintf(stderr,"Classic media rejected: %lld\n",result);
        _rejected = YES;
        return;
    }
    int64_t mtu = xpc_dictionary_get_int64(a,"kCBMsgArgOutMTU");
    _fd = xpc_dictionary_dup_fd(a,"kCBMsgArgSocket");
    if (_fd < 0 || mtu <= 0 || mtu > UINT16_MAX || !configureMediaFD(_fd,(int)mtu)) _failed = YES;
    else _mtu = (unsigned)mtu;
}
- (BOOL)wait:(BOOL (^)(void))done {
    double until = NSProcessInfo.processInfo.systemUptime + 1.0;
    while (!_failed && !done() && NSProcessInfo.processInfo.systemUptime < until)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    return !_failed && done();
}
- (BOOL)lookup:(IOBluetoothDevice *)device {
    NSString *address = [device.addressString.lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@":"];
    if (!device.isPaired || !address.length) return NO;
    dispatch_queue_t main = dispatch_get_main_queue();
    _connection = xpc_connection_create_mach_service("com.apple.server.bluetooth.classic.xpc",main,0);
    if (!_connection) return NO;
    __weak MediaSession *session = self;
    xpc_connection_set_event_handler(_connection, ^(xpc_object_t event){ [session event:event]; });
    xpc_connection_activate(_connection);
    xpc_object_t args = xpc_dictionary_create_empty();
    xpc_dictionary_set_int64(args,"kCBMsgArgVersion",20161219);
    xpc_dictionary_set_int64(args,"kCBMsgArgType",3);
    xpc_dictionary_set_string(args,"kCBMsgArgName",NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "MixBloom");
    xpc_dictionary_set_value(args,"kCBMsgArgOptions",xpc_dictionary_create_empty());
    xpc_connection_send_message(_connection,message(CheckIn,args));
    xpc_connection_send_message(_connection,message(AfterCheckIn,xpc_dictionary_create_empty()));
    xpc_connection_send_message_with_reply(_connection,message(PairedDevices,nil),main,^(xpc_object_t unused){});
    if (![self wait:^BOOL{ return self.ready; }]) return NO;
    xpc_object_t query = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(query,"kCBMsgArgAddressString",address.UTF8String);
    xpc_connection_send_message_with_reply(_connection,message(LookupPeer,query),main,^(xpc_object_t reply) {
        if (!session.connection) return;
        xpc_object_t record = xpc_get_type(reply) == XPC_TYPE_DICTIONARY ? xpc_dictionary_get_value(reply,"kCBMsgArgDevices") : nil;
        const uint8_t *uuid = record && xpc_get_type(record) == XPC_TYPE_DICTIONARY ? xpc_dictionary_get_uuid(record,"kCBMsgArgDeviceUUID") : NULL;
        if (uuid) session.peer = [[NSUUID alloc] initWithUUIDBytes:uuid];
        else session.failed = YES;
    });
    return [self wait:^BOOL{ return self.peer != nil; }];
}
- (void)channelCommand:(int64_t)op {
    uuid_t bytes;
    [_peer getUUIDBytes:bytes];
    xpc_object_t args = xpc_dictionary_create_empty();
    xpc_dictionary_set_uuid(args,"kCBMsgArgDeviceUUID",bytes);
    xpc_dictionary_set_int64(args,"kCBMsgArgPSM",psm);
    if (op == OpenChannel) xpc_dictionary_set_value(args,"kCBMsgArgOptions",xpc_dictionary_create_empty());
    xpc_connection_send_message(_connection,message(op,args));
}
- (BOOL)open {
    if (!_connection || !_peer || _failed) return NO;
    _opening = YES;
    [self channelCommand:OpenChannel];
    return [self wait:^BOOL{ return !self.opening; }] && _fd >= 0;
}
- (void)invalidate {
    if (_fd >= 0) {
        if (_connection && !_failed) [self channelCommand:CloseChannel];
        close(_fd);
        _fd = -1;
    }
    if (_connection) xpc_connection_cancel(_connection);
    _connection = nil;
}
- (void)dealloc { [self invalidate]; }
@end
