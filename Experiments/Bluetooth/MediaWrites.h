// Private to the single-stream CodecProbe executable. The control channel
// never shares media buffers. All mutations run on its main run loop.
enum { MediaWindow = 4, PacketCapacity = 1000 };
static const double mediaDeadline = 0.5;

// Even a late IOBluetooth completion after cancellation must not touch
// reclaimed storage. A probe process serves exactly one media stream.
static uint8_t mediaStorage[MediaWindow][PacketCapacity];

@interface MediaWrites : NSObject {
    struct {
        uintptr_t ticket;
        double started;
        unsigned frames;
    } _slots[MediaWindow];
    uintptr_t _serial;
    unsigned _count, _frames, _peak, _completed;
    IOReturn _error;
    double _longestCall, _longestWait;
}
@property(weak, nonatomic) IOBluetoothL2CAPChannel *channel;
@property(readonly) unsigned frames;
@property(readonly) unsigned completed;
@property(readonly) unsigned peak;
@property(readonly) IOReturn error;
@property(readonly) double longestCall, longestWait;
- (BOOL)submit:(const uint8_t *)bytes length:(unsigned)length frames:(unsigned)samples;
- (BOOL)drain;
- (void)complete:(uintptr_t)ticket status:(IOReturn)status;
@end

@implementation MediaWrites
@synthesize longestCall = _longestCall, longestWait = _longestWait;
@synthesize frames = _frames, completed = _completed, peak = _peak, error = _error;

- (void)complete:(uintptr_t)ticket status:(IOReturn)status {
    if (!ticket) return;
    for (unsigned i=0; i<MediaWindow; ++i) {
        if (_slots[i].ticket != ticket) continue;
        double elapsed = NSProcessInfo.processInfo.systemUptime - _slots[i].started;
        _longestWait = MAX(_longestWait,elapsed);
        _slots[i].ticket = 0;
        _frames -= _slots[i].frames;
        --_count;
        if (!_error) {
            if (status) _error = status;
            else if (elapsed >= mediaDeadline) _error = kIOReturnTimeout;
            else ++_completed;
        }
        return;
    }
}

- (BOOL)waitBelow:(unsigned)limit {
    while (!_error && !disconnected) {
        double now = NSProcessInfo.processInfo.systemUptime;
        for (unsigned i=0; i<MediaWindow; ++i) {
            if (_slots[i].ticket && now - _slots[i].started >= mediaDeadline) {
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

- (BOOL)submit:(const uint8_t *)bytes length:(unsigned)length frames:(unsigned)samples {
    if (!length || length > PacketCapacity || !samples || ![self waitBelow:MediaWindow]) return NO;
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
        double before = NSProcessInfo.processInfo.systemUptime;
        IOReturn rc = [channel writeAsync:mediaStorage[i] length:(UInt16)length refcon:(void *)ticket];
        double elapsed = NSProcessInfo.processInfo.systemUptime - before;
        _longestCall = MAX(_longestCall,elapsed);
        if (!rc) return !_error && !disconnected;
        // Only retry a submission that never entered the Bluetooth queue.
        if (_slots[i].ticket != ticket) { _error = rc; return NO; }
        _slots[i].ticket = 0;
        --_count;
        _frames -= samples;
        if (rc != kIOReturnNoSpace && rc != kIOReturnBusy && rc != kIOReturnNoResources) {
            _error = rc;
            return NO;
        }
        if (NSProcessInfo.processInfo.systemUptime - start >= mediaDeadline) {
            _error = kIOReturnTimeout;
            return NO;
        }
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
        if (_error || disconnected) return NO;
    }
}

- (BOOL)drain { return [self waitBelow:1]; }
@end
