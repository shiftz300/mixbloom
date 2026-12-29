// Exercise the actual probe without pairing, scanning or changing system audio.
#define main probeMain
#import "../Experiments/Bluetooth/Probe.m"
#undef main
#include <assert.h>

typedef NS_ENUM(unsigned, Mode) { Accept, InUse, Incompatible, Reject, SmallMTU, LinkFailure, MediaFailure, ReusedChannel, RejectOpen, RejectStart, NoReply, GoldenAges, GoldenLDAC };

@interface FakeChannel : NSObject
@property(weak) Signaling *receiver;
@property Mode mode;
@property BOOL media, closed, aborted, finished;
@property Codec codec;
@property unsigned packets;
@property int ackReader;
@property uint32_t timestamp;
@end

@implementation FakeChannel
- (id)delegate { return self.receiver; }
- (BluetoothL2CAPMTU)outgoingMTU { return self.mode == SmallMTU ? 300 : (self.mode == GoldenAges || self.mode == GoldenLDAC) ? 672 : 679; }
- (IOReturn)closeChannel { self.closed = YES; return 0; }
- (void)receive:(uint8_t *)bytes size:(NSUInteger)size {
    [self.receiver l2capChannelData:(id)self data:bytes length:size];
}
- (IOReturn)writeAsync:(void *)data length:(UInt16)length refcon:(void *)token {
    assert(self.media && !self.closed);
    const uint8_t *packet = data;
    assert(length > 12 && length <= self.outgoingMTU && packet[0] == 0x80 && packet[1] == 96);
    unsigned sequence = (packet[2] << 8) | packet[3];
    uint32_t stamp;
    memcpy(&stamp, packet+4, 4);
    assert(sequence == self.packets && ntohl(stamp) == self.timestamp);
    unsigned frames;
    if (self.codec == LDAC) {
        assert(packet[13] == kLdacSyncWord && (packet[12] & 0xf0) == 0);
        frames = (packet[12] & 15) * (rate > 48000 ? 256 : 128);
        unsigned pos = 13;
        for (int i = 0; i < packet[12]; ++i) {
            assert(pos + 3 <= length && packet[pos] == kLdacSyncWord);
            pos += 4 + ((((unsigned)packet[pos+1] << 8) | packet[pos+2]) >> 2 & 511);
        }
        assert(pos == length);
    } else {
        assert(packet[13] == (uint8_t)sequence);
        frames = (packet[12] >> 2) * 240;
    }
    assert(frames > 0);
    self.timestamp += frames;
    self.packets++;
    // A real transport may consume the caller's bytes after writeAsync returns.
    if (self.mode == NoReply) return noErr;
    NSData *expected = [NSData dataWithBytes:data length:length];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        assert(!self.closed && !memcmp(data, expected.bytes, length));
        if (self.ackReader > 0) {
            uint8_t signals[9];
            ssize_t n = recv(self.ackReader, signals, sizeof signals, MSG_PEEK|MSG_DONTWAIT);
            // R is immediate, S and Q must follow the corresponding completions.
            const uint8_t expectedSignals[] = {'R',0,0,'S',1,144};
            assert(n == 3*self.packets && n <= sizeof expectedSignals && !memcmp(signals,expectedSignals,n));
        }
        [self.receiver l2capChannelWriteComplete:(id)self refcon:token status:noErr];
    });
    return noErr;
}
- (IOReturn)writeSync:(void *)data length:(UInt16)length {
    const uint8_t *packet = data;
    assert(!self.closed && !self.media);
    uint8_t header = (packet[0] & 0xf0) | 2;
    uint8_t reply[] = {header, packet[1]};
    switch (packet[1]) {
        case Discover: {
            // Ignore a remote source and select the sink with SEID 3.
            uint8_t endpoints[] = {header, Discover, 4, 0, self.mode == InUse ? 14 : 12, 8};
            [self receive:endpoints size:sizeof endpoints];
            return 0;
        }
        case Capabilities: {
            assert(packet[2] == 12);
            if (self.mode == GoldenLDAC) {
                uint8_t caps[] = {header, Capabilities, 1,0,7,10,0,255,0x2d,1,0,0,0xaa,0,0x35,7,4,2,2,0};
                [self receive:caps size:sizeof caps];
                return 0;
            }
            if (self.mode == GoldenAges) {
                uint8_t caps[] = {header, Capabilities, 1,0,7,13,0,255,0x3a,5,0,0,0x35,0x4c,0x35,6,0x11,0x41,0,4,2,2,0};
                [self receive:caps size:sizeof caps];
                return 0;
            }
            // Deliver an unrelated transaction, then a three-part response.
            uint8_t unrelated[] = {header ^ 0x10, Capabilities};
            uint8_t start[] = {header | 4, 3, Capabilities, 1, 0, 7, 10, 0, 255};
            uint8_t middle[] = {header | 8, 45, 1, 0, 0, 170, 0, 48, 3};
            uint8_t last[] = {header | 12, 7, 13, 0, 255, 58, 5, 0, 0, 53, 76, 48, 6, 17, 0, 0};
            if (self.mode == Incompatible) { middle[7] = 4; last[11] = 4; }
            [self receive:unrelated size:sizeof unrelated];
            [self receive:start size:sizeof start];
            [self receive:middle size:sizeof middle];
            [self receive:last size:sizeof last];
            return 0;
        }
        case Configure:
            assert(packet[2] == 12 && packet[6] == 7 && length == packet[7] + 8);
            self.codec = packet[7] == 13 ? LHDC : LDAC;
            if (self.mode == Reject) reply[0] |= 1;
            break;
        case Open:
            if (self.mode == RejectOpen) reply[0] |= 1;
            break;
        case Start:
            if (self.mode == NoReply) return 0;
            if (self.mode == RejectStart) reply[0] |= 1;
            break;
        case Close: self.finished = YES; break;
        case Abort: self.aborted = YES; break;
        default: assert(0);
    }
    [self receive:reply size:sizeof reply];
    return 0;
}
@end

@interface FakeDevice : NSObject
@property(copy) NSString *addressString;
@property(copy) NSString *name;
@property BOOL isConnected;
@property Mode mode;
@property(strong) FakeChannel *control, *media;
@end
@implementation FakeDevice
- (IOReturn)openL2CAPChannelAsync:(IOBluetoothL2CAPChannel * __autoreleasing *)result
                         withPSM:(BluetoothL2CAPPSM)value delegate:(id)delegate {
    assert(value == 25);
    if (self.mode == LinkFailure || (self.control && self.mode == MediaFailure)) return kIOReturnError;
    FakeChannel *channel = [FakeChannel new];
    channel.receiver = delegate;
    channel.mode = self.mode;
    channel.media = self.control != nil;
    if (channel.media) { self.media = channel; channel.codec = self.control.codec; }
    else self.control = channel;
    if (channel.media && self.mode == ReusedChannel) {
        channel = self.control;
        self.media = nil;
    }
    *result = (id)channel;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate l2capChannelOpenComplete:(id)channel status:noErr];
    });
    return 0;
}
@end

static void test(Mode mode, Codec codec, int expected) {
    FakeDevice *device = [FakeDevice new];
    device.mode = mode;
    disconnected = NO;
    int outcome = [[Signaling new] test:(id)device codec:codec];
    assert(outcome == expected);
    assert(!device.control || device.control.closed);
    assert(!device.media || device.media.closed);
    if (mode == SmallMTU || mode == MediaFailure || mode == RejectOpen || mode == RejectStart ||
        mode == ReusedChannel || mode == NoReply) assert(device.control.aborted && !device.control.finished);
    if (mode == GoldenAges && codec == LHDC) {
        assert(device.control.finished && !device.control.aborted);
        assert(device.media.timestamp == 43680 && device.media.packets == 91);
    }
    if (mode == GoldenLDAC && codec == LDAC) {
        assert(device.control.finished && !device.control.aborted);
        assert(device.media.timestamp == 43776 && device.media.packets == 228);
    }
    if (mode == Accept) {
        assert(device.media.codec == codec);
        assert(device.control.finished && !device.control.aborted && device.media.packets > 0);
        assert(device.media.timestamp == 48000);
    }
}

@interface ControlledChannel : NSObject
@property(weak) Signaling *receiver;
@property unsigned attempts;
@property IOReturn immediate;
@property BOOL inlineCompletion;
@property BOOL onceBusy;
@property(strong) NSMutableArray<NSNumber *> *tickets;
@end

@implementation ControlledChannel
- (IOReturn)writeAsync:(void *)data length:(UInt16)length refcon:(void *)token {
    self.attempts++;
    if (self.onceBusy && self.attempts == 1) return kIOReturnNoSpace;
    if (self.immediate) return self.immediate;
    [self.tickets addObject:@((uintptr_t)token)];
    if (self.inlineCompletion) [self.receiver l2capChannelWriteComplete:(id)self refcon:token status:noErr];
    return noErr;
}
- (void)finish:(NSUInteger)i error:(IOReturn)error {
    [self.receiver l2capChannelWriteComplete:(id)self refcon:(void *)self.tickets[i].unsignedLongLongValue status:error];
}
@end

static void checkAsync(void) {
    disconnected = NO;
    Signaling *session = [Signaling new];
    ControlledChannel *c = [ControlledChannel new];
    c.receiver = session;
    c.tickets = [NSMutableArray array];
    session.media = (id)c;
    MediaWrites *(^reset)(void) = ^{
        [c.tickets removeAllObjects];
        c.attempts = 0;
        c.immediate = 0;
        c.onceBusy = c.inlineCompletion = NO;
        session.writer = [MediaWrites new];
        session.writer.channel = (id)c;
        return session.writer;
    };
    uint8_t data[10] = {0};
    MediaWrites *w = reset();
    for (unsigned i=0; i<MediaWindow; i++) assert([w submit:data length:sizeof data frames:100+i]);
    assert(w.frames == 406 && w.completed == 0);
    dispatch_async(dispatch_get_main_queue(), ^{
        assert(c.attempts == MediaWindow);
        [c finish:2 error:0];
    });
    assert([w submit:data length:sizeof data frames:50]);
    assert(w.peak == MediaWindow && w.frames == 354 && w.completed == 1);
    [c finish:2 error:kIOReturnError]; // duplicate after slot reuse
    [session l2capChannelWriteComplete:(id)[NSObject new] refcon:(void *)1 status:kIOReturnError];
    assert(!w.error && w.frames == 354);
    [c finish:4 error:0];
    [c finish:3 error:0];
    [c finish:0 error:0];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0), ^{
        [c finish:1 error:0];
    });
    assert([w drain] && w.completed == 5 && !w.frames);
    w = reset();
    c.onceBusy = c.inlineCompletion = YES;
    assert([w submit:data length:sizeof data frames:50]);
    assert(c.attempts == 2 && w.completed == 1 && [w drain]);
    w = reset();
    c.immediate = kIOReturnNotOpen;
    assert(![w submit:data length:sizeof data frames:50] && !w.frames && w.error == kIOReturnNotOpen);
    w = reset();
    assert([w submit:data length:sizeof data frames:50]);
    [c finish:0 error:kIOReturnError];
    assert(![w drain] && !w.completed && w.error == kIOReturnError && c.attempts == 1);
    w = reset();
    assert([w submit:data length:sizeof data frames:50]);
    assert(![w drain] && w.error == kIOReturnTimeout && c.attempts == 1);
    [c finish:0 error:0];
    assert(![w drain] && !w.completed);
    w = reset();
    assert([w submit:data length:sizeof data frames:50]);
    [session l2capChannelClosed:(id)c];
    assert(![w drain] && ![w submit:data length:sizeof data frames:50]);
    disconnected = NO;
    puts("PASS bounded writes, reordered, duplicate and inline completions, pressure, failure, timeout and disconnect");
}

static void checkStreamAcknowledgments(BOOL timeout) {
    int pair[2];
    int original = dup(STDIN_FILENO);
    assert(original >= 0 && socketpair(AF_UNIX,SOCK_STREAM,0,pair) == 0);
    assert(dup2(pair[0],STDIN_FILENO) == STDIN_FILENO);
    close(pair[0]);
    FakeChannel *channel = [FakeChannel new];
    Signaling *session = [Signaling new];
    session.media = (id)channel;
    session.writer = [MediaWrites new];
    channel.receiver = session;
    channel.codec = LHDC;
    channel.media = YES;
    channel.mode = timeout ? NoReply : Accept;
    channel.ackReader = pair[1];
    framed = streaming = YES;
    disconnected = NO;
    assert(parseProfile(LHDC,48000,400));
    for (int i=0; i<(timeout ? 1 : 2); ++i) {
        uint16_t input[2 + 480*3] = {480, i ? 320 : UINT16_MAX};
        assert(write(pair[1], input, sizeof input) == sizeof input);
    }
    shutdown(pair[1],SHUT_WR);
    BOOL success = packets(LHDC, (id)channel, session.writer);
    assert(success == !timeout);
    uint8_t response[10];
    ssize_t n = recv(pair[1],response,sizeof response,MSG_DONTWAIT);
    const uint8_t failed[] = {'R',0,0,'T',0,0};
    const uint8_t ok[] = {'R',0,0,'S',1,144,'Q',1,64}; // 400 -> 320 kbps
    if (timeout) assert(n == sizeof failed && !memcmp(response,failed,n) && mediaError == ProbeWriteTimeout);
    else assert(n == sizeof ok && !memcmp(response,ok,n) && session.writer.completed == 2);
    assert(dup2(original,STDIN_FILENO) == STDIN_FILENO);
    close(original);
    close(pair[1]);
    framed = streaming = NO;
}

int main(void) {
    @autoreleasepool {
        checkAsync();
        checkStreamAcknowledgments(NO);
        checkStreamAcknowledgments(YES);
        puts("PASS first packet and bitrate ACK wait for writes, no success ACK on timeout");
        LinkTrend trend = {0};
        assert(parseProfile(LHDC, 96000, 0) && adaptiveV5 && kbps == 400);
        assert(v5Target(&trend,400,70,1.0,0,658) == 400);
        assert(v5Target(&trend,400,0,1.05,0,658) == 400);
        assert(v5Target(&trend,400,55,2.0,0,658) == 400);
        assert(v5Target(&trend,400,55,2.15,0,658) == 320);
        assert(v5Target(&trend,320,55,2.2,0,658) == 320);
        assert(v5Target(&trend,320,55,2.4,0,658) == 320);
        assert(v5Target(&trend,320,0,3.0,0,658) == 320);
        assert(v5Target(&trend,320,0,11.1,0,658) == 400);
        assert(v5Target(&trend,400,0,11.2,0x10,658) == 400);
        assert(v5Target(&trend,400,0,20.0,0x10,658) == 400);
        assert(v5Target(&trend,400,70,20.1,0xc0,658) == 400);
        assert(v5Target(&trend,400,70,20.3,0xc0,658) == 400);
        assert(staleBlocks(28800,96000,480) == 0);
        assert(staleBlocks(33600,96000,480) == 50);
        assert(parseProfile(LHDC, 48000, 400) && !adaptiveV5);
        puts("PASS V5 adaptive rate, burst rejection, recovery, device limits and bounded PCM backlog");
        FakeDevice *a = [FakeDevice new], *b = [FakeDevice new];
        a.isConnected = b.isConnected = YES;
        a.name = b.name = @"Test";
        a.addressString = @"01-23-45-67-89-AB";
        b.addressString = @"01-23-45-67-89-CD";
        NSArray *pair = @[a,b];
        IOBluetoothDevice *found = nil;
        assert(findHeadset(pair, nil, @"Test", &found) == ProbeAmbiguous && !found);
        NSString *uid = @"01:23:45:67:89:ab:output";
        assert(!findHeadset(pair, uid, @"Renamed", &found) && found == (id)a);
        a.isConnected = NO;
        assert(findHeadset(pair, uid, @"Test", &found) == ProbeMissing && !found);
        assert(!findHeadset(pair, @"opaque", @"Test", &found) && found == (id)b);
        puts("PASS headset identity, duplicate names, rename and disconnect");
        Signaling *signal = [Signaling new];
        FakeChannel *mock = [FakeChannel new];
        mock.receiver = signal;
        signal.channel = (id)mock;
        signal.command = Capabilities;
        uint8_t start[] = {6, 3, Capabilities, 1};
        uint8_t premature[] = {14, 0};
        [mock receive:start size:sizeof start];
        [mock receive:premature size:sizeof premature];
        assert(!signal.reply && !signal.partial);
        uint8_t unrelated[] = {2, Discover, 0};
        [mock receive:unrelated size:sizeof unrelated];
        assert(!signal.reply);
        puts("PASS rejects premature end and mismatched signal");
        test(InUse, LDAC, ProbeBusy);
        test(Incompatible, LDAC, ProbeFormat);
        test(Incompatible, LHDC, ProbeFormat);
        test(Reject, LHDC, ProbeRejected);
        test(SmallMTU, LDAC, ProbeMTU);
        test(LinkFailure, LDAC, ProbeSignaling);
        test(MediaFailure, LDAC, ProbeMedia);
        test(ReusedChannel, LHDC, ProbeMedia);
        test(RejectOpen, LHDC, ProbeOpenRejected);
        test(RejectStart, LHDC, ProbeStartRejected);
        test(NoReply, LHDC, ProbeTimeout);
        puts("PASS busy, unsupported, rejected, MTU and link failures");
        test(Accept, LDAC, ProbeSuccess);
        test(Accept, LHDC, ProbeSuccess);
        assert(parseProfile(LHDC, 44100, 400));
        test(GoldenAges, LDAC, ProbeFormat);
        test(GoldenAges, LHDC, ProbeSuccess);
        assert(parseProfile(LDAC, 44100, 0));
        test(GoldenLDAC, LHDC, ProbeFormat);
        test(GoldenLDAC, LDAC, ProbeSuccess);
        puts("PASS Golden Ages 2 capabilities and 672-byte MTU");
        puts("PASS fragmented AVDTP, packet sizes, sequence, timestamps and teardown");
    }
}
