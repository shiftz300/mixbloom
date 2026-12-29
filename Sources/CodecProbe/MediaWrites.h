#import "MediaSession.h"

// Private to the single-stream CodecProbe executable. The control channel
// never shares media buffers. All mutations run on its main run loop.
enum { MediaWindow = 4, PacketCapacity = 1000 };
// Keep a short handshake timeout. A confirmed link can temporarily stop
// delivering completions while the controller is busy. Never resubmit a ticket.
static const double mediaDeadline = 0.5, liveDeadline = 5.5;

// Even a late IOBluetooth completion after cancellation must not touch
// reclaimed storage. A probe process serves exactly one media stream.
static uint8_t mediaStorage[MediaWindow][PacketCapacity];

@interface MediaWrites : NSObject {
    struct {
        uintptr_t ticket;
        double started;
        unsigned frames;
    } _slots[MediaWindow];
    uintptr_t _serial, _inCall;
    dispatch_queue_t _writes;
    BOOL _early;
    IOReturn _earlyStatus, _returnStatus;
    unsigned _count, _frames, _peak, _completed, _spaceEvents, _retries, _spaceAtSubmit;
    IOReturn _error;
    double _longestCall, _longestWait;
}
@property(strong, nonatomic) MediaSession *socket;
@property(weak, nonatomic) IOBluetoothL2CAPChannel *channel;
@property(readonly) unsigned frames;
@property(readonly) double lastPressure;
@property(readonly) unsigned completed;
@property(readonly) unsigned spaceEvents, retries;
- (void)spaceAvailable;
- (void)closeMedia;
- (BOOL)prepareNextBatchUntil:(double)deadline;
@property(readonly) unsigned peak;
@property(readonly) IOReturn error;
@property(readonly) double longestCall, longestWait;
- (BOOL)submit:(const uint8_t *)bytes length:(unsigned)length frames:(unsigned)samples;
- (BOOL)drain;
- (void)complete:(uintptr_t)ticket status:(IOReturn)status;
@end

@implementation MediaWrites
@synthesize spaceEvents = _spaceEvents, retries = _retries;
- (void)spaceAvailable { ++_spaceEvents; }

@synthesize longestCall = _longestCall, longestWait = _longestWait;
@synthesize frames = _frames, completed = _completed, peak = _peak, error = _error;

- (void)complete:(uintptr_t)ticket status:(IOReturn)status {
    if (!ticket) return;
    if (ticket == _inCall) {
        if (!_early) _earlyStatus = status;
        _early = YES;
        return;
    }
    for (unsigned i=0; i<MediaWindow; ++i) {
        if (_slots[i].ticket != ticket) continue;
        double elapsed = NSProcessInfo.processInfo.systemUptime - _slots[i].started;
        _longestWait = MAX(_longestWait,elapsed);
        _slots[i].ticket = 0;
        _frames -= _slots[i].frames;
        --_count;
        if (!_error) {
            if (status) _error = status;
            else if (elapsed >= (streaming && _completed ? liveDeadline : mediaDeadline)) _error = kIOReturnTimeout;
            else ++_completed;
        }
        return;
    }
}

// writeAsync can block inside the framework for seconds. Keep dispatching
// channel events and enforcing the same deadline during that call. Only the
// actual API invocation runs off the main loop, never a backlog of packets.
- (IOReturn)send:(IOBluetoothL2CAPChannel *)channel index:(unsigned)i length:(UInt16)length {
    uintptr_t ticket = _slots[i].ticket;
    if (!streaming) return [channel writeAsync:mediaStorage[i] length:length refcon:(void *)ticket];
    if (!_writes) _writes = dispatch_queue_create("org.mixbloom.media.write",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0));
    _inCall = ticket;
    _early = NO;
    dispatch_async(_writes, ^{
        IOReturn rc = [channel writeAsync:mediaStorage[i] length:length refcon:(void *)ticket];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_returnStatus = rc;
            self->_inCall = 0;
        });
    });
    double deadline = _slots[i].started + (_completed ? liveDeadline : mediaDeadline);
    while (_inCall && !disconnected) {
        double remaining = deadline - NSProcessInfo.processInfo.systemUptime;
        if (remaining <= 0) return kIOReturnTimeout;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:MIN(remaining,0.01)]];
    }
    if (disconnected) return kIOReturnOffline;
    // If the framework both acknowledged and rejected this ticket its
    // disposition is ambiguous. Fail it once and never replay its payload.
    if (_early) [self complete:ticket status:_returnStatus ?: _earlyStatus];
    return _returnStatus;
}

- (void)closeMedia {
    // A timed-out call may still own the channel. In that case the one-shot
    // helper releases it on exit instead of racing it with closeChannel.
    if (!_inCall) [self.channel closeChannel];
}

// One outstanding SDU. Wait for the entire send buffer to empty before
// completing its ticket or writing the next packet. Pump session events
// on backpressure, and fail closed if the peer goes away.
- (BOOL)waitForBuffer {
    while (!_error && !disconnected) {
        if (_socket.failed || _socket.fd < 0) { _error = kIOReturnOffline; break; }
        double elapsed = NSProcessInfo.processInfo.systemUptime - _slots[0].started;
        if (elapsed >= (streaming && _completed ? liveDeadline : mediaDeadline)) {
            _error = kIOReturnTimeout;
            break;
        }
        struct pollfd p = {_socket.fd,POLLOUT,0};
        // Wake on actual space instead of sampling an empty queue every
        // 0.8 ms. Bound the wait so disconnects and deadlines still run.
        int rc = poll(&p,1,4);
        if ((rc < 0 && errno != EINTR) || (p.revents & (POLLERR|POLLHUP|POLLNVAL))) {
            _error = kIOReturnOffline;
            break;
        }
        if (rc > 0 && (p.revents & POLLOUT)) return YES;
        if (rc == 0) _lastPressure = NSProcessInfo.processInfo.systemUptime;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
    }
    return NO;
}

- (BOOL)writePacket:(const uint8_t *)bytes length:(unsigned)length frames:(unsigned)samples {
    BOOL drained = _count != 0;
    if (length > _socket.mtu || ![self drain]) return NO;
    _slots[0].ticket = ++_serial;
    _slots[0].started = NSProcessInfo.processInfo.systemUptime;
    _slots[0].frames = _frames = samples;
    _peak = _count = 1;
    unsigned offset = 0;
    while (offset < length) {
        // The descriptor has one producer. Draining the last ticket
        // already waited for POLLOUT. Only a retry needs another wait.
        if (!drained && ![self waitForBuffer]) return NO;
        drained = NO;
        double start = NSProcessInfo.processInfo.systemUptime;
        ssize_t sent = send(_socket.fd,bytes+offset,length-offset,MSG_DONTWAIT);
        int error = errno;
        double elapsed = NSProcessInfo.processInfo.systemUptime - start;
        _longestCall = MAX(_longestCall,elapsed);
        if (sent > 0) offset += (unsigned)sent;
        else if (sent < 0 && (error == EINTR || error == EAGAIN)) ++_retries;
        else { _error = kIOReturnIOError; return NO; }
    }
    return YES;
}

- (BOOL)waitBelow:(unsigned)limit {
    while (!_error && !disconnected) {
        double now = NSProcessInfo.processInfo.systemUptime;
        for (unsigned i=0; i<MediaWindow; ++i) {
            if (_slots[i].ticket && now - _slots[i].started >= (streaming && _completed ? liveDeadline : mediaDeadline)) {
                _error = kIOReturnTimeout;
                return NO;
            }
        }
        if (_count < limit) return YES;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    }
    return NO;
}

// Pump only within the existing pacing budget. Space notifications are
// optional and can be coalesced. A completion still owns the buffer lifetime.
- (void)waitForSpaceAfter:(unsigned)observed seconds:(double)seconds {
    if (seconds <= 0 || _spaceEvents != observed) return;
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!_error && !disconnected && _spaceEvents == observed && end.timeIntervalSinceNow > 0) {
        if (![NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:end]) break;
    }
}

- (BOOL)prepareNextBatchUntil:(double)deadline {
    // With a nonblocking descriptor we can prepare one batch while the
    // previous SDU drains. writePacket still gates the actual send.
    if (_socket) return !_error && !_socket.failed && !disconnected;
    if (_count && ![self drain]) return NO;
    if (_spaceEvents && deadline > 0) {
        [self waitForSpaceAfter:_spaceAtSubmit seconds:deadline - NSProcessInfo.processInfo.systemUptime];
    }
    return !_error && !disconnected;
}

- (BOOL)submit:(const uint8_t *)bytes length:(unsigned)length frames:(unsigned)samples {
    // Live audio uses a single outstanding packet. Completion means the
    // framework has accepted the bytes, not that a headset has played them.
    unsigned limit = streaming ? 1 : MediaWindow;
    if (!length || length > PacketCapacity || !samples) return NO;
    if (_socket) return [self writePacket:bytes length:length frames:samples];
    if (![self waitBelow:limit]) return NO;
    IOBluetoothL2CAPChannel *channel = self.channel;
    if (!channel) return NO;
    unsigned i = 0;
    while (i < MediaWindow && _slots[i].ticket) ++i;
    if (i == MediaWindow) return NO;
    memcpy(mediaStorage[i],bytes,length);
    double start = NSProcessInfo.processInfo.systemUptime;
    for (;;) {
        // Reserve before calling into the framework: completion may be inline.
        uintptr_t ticket = ++_serial;
        _slots[i].ticket = ticket;
        _slots[i].started = start;
        _slots[i].frames = samples;
        _frames += samples;
        ++_count;
        _peak = MAX(_peak,_count);
        unsigned observed = _spaceEvents;
        double before = NSProcessInfo.processInfo.systemUptime;
        IOReturn rc = [self send:channel index:i length:(UInt16)length];
        double elapsed = NSProcessInfo.processInfo.systemUptime - before;
        _longestCall = MAX(_longestCall,elapsed);
        if (!rc) {
            _spaceAtSubmit = observed;
            return !_error && !disconnected;
        }
        // Only retry a submission that never entered the Bluetooth queue.
        if (_slots[i].ticket != ticket) { _error = rc; return NO; }
        _slots[i].ticket = 0;
        --_count;
        _frames -= samples;
        if (rc != kIOReturnNoSpace && rc != kIOReturnBusy && rc != kIOReturnNoResources) {
            _error = rc;
            return NO;
        }
        if (NSProcessInfo.processInfo.systemUptime - start >= (streaming && _completed ? liveDeadline : mediaDeadline)) {
            _error = kIOReturnTimeout;
            return NO;
        }
        // A space event can wake a rejected write early. It is neither
        // guaranteed nor an acknowledgement of a previously accepted write.
        ++_retries;
        [self waitForSpaceAfter:observed seconds:0.002];
        if (_error || disconnected) return NO;
    }
}

- (BOOL)drain {
    if (_socket && _count) {
        if (![self waitForBuffer]) return NO;
        [self complete:_slots[0].ticket status:noErr];
    }
    return [self waitBelow:1];
}
@end
