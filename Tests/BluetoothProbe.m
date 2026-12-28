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
@property uint32_t timestamp;
@end

@implementation FakeChannel
- (id)delegate { return self.receiver; }
- (BluetoothL2CAPMTU)outgoingMTU { return self.mode == SmallMTU ? 300 : (self.mode == GoldenAges || self.mode == GoldenLDAC) ? 672 : 679; }
- (IOReturn)closeChannel { self.closed = YES; return 0; }
- (void)receive:(uint8_t *)bytes size:(NSUInteger)size {
    [self.receiver l2capChannelData:(id)self data:bytes length:size];
}
- (IOReturn)writeSync:(void *)data length:(UInt16)length {
    const uint8_t *packet = data;
    assert(!self.closed);
    if (self.media) {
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
        return 0;
    }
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

int main(void) {
    @autoreleasepool {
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
