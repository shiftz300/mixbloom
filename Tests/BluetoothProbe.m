// Exercise the actual probe without pairing, scanning or changing system audio.
#import "../Sources/CodecProbe/Probe.m"
#define main codecProbeMain
#import "../Sources/CodecProbe/Direct.m"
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
        if (tier == kLdacQualityABR) {
            // Two HQ frames exceed the 672-byte MTU. Each packet carries one.
            assert(device.media.timestamp == 44032 && device.media.packets == 344);
        } else {
            assert(device.media.timestamp == 43776 && device.media.packets == 228);
        }
    }
    if (mode == Accept) {
        assert(device.media.codec == codec);
        assert(device.control.finished && !device.control.aborted && device.media.packets > 0);
        // HQ emits pairs of 128-sample frames. The final odd frame is held.
        assert(device.media.timestamp == (codec == LDAC ? 47872 : 48000));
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

// Reproduce an API call which needs the media run loop to make progress
// before it returns. A callback can arrive before the call unwinds.
@interface BlockingChannel : NSObject
@property(weak) Signaling *receiver;
@property unsigned attempts;
@property BOOL withheld;
@property(strong) dispatch_semaphore_t gate;
@end
@implementation BlockingChannel
- (IOReturn)writeAsync:(void *)data length:(UInt16)length refcon:(void *)token {
    ++_attempts;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.receiver l2capChannelWriteComplete:(id)self refcon:token status:noErr];
        assert(self.receiver.writer.frames == 240 && !self.receiver.writer.completed);
        if (!self.withheld) dispatch_semaphore_signal(self.gate);
    });
    if (dispatch_semaphore_wait(_gate, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return kIOReturnTimeout;
    assert(length == 16 && ((uint8_t *)data)[0] == 42);
    return noErr;
}
@end

static void checkBlockedCall(BOOL withhold) {
    Signaling *session = [Signaling new];
    BlockingChannel *c = [BlockingChannel new];
    c.gate = dispatch_semaphore_create(0);
    c.receiver = session;
    c.withheld = withhold;
    session.media = (id)c;
    MediaWrites *w = session.writer = [MediaWrites new];
    w.channel = (id)c;
    uint8_t data[16] = {42};
    streaming = YES;
    double start = NSProcessInfo.processInfo.systemUptime;
    BOOL accepted = [w submit:data length:sizeof data frames:240];
    BOOL success = accepted && [w drain];
    assert(success == !withhold && w.completed == !withhold && w.peak == 1);
    if (withhold) {
        assert(w.error == kIOReturnTimeout && NSProcessInfo.processInfo.systemUptime - start < 0.9);
        assert(![w submit:data length:sizeof data frames:240]);
        dispatch_semaphore_signal(c.gate);
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        assert(!w.completed && w.error == kIOReturnTimeout);
    }
    assert(c.attempts == 1);
    streaming = NO;
}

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
    assert(c.attempts == 2 && w.retries == 1 && w.completed == 1 && [w drain]);
    w = reset();
    assert([w submit:data length:sizeof data frames:50]);
    [session l2capChannelQueueSpaceAvailable:(id)[NSObject new]];
    assert(w.spaceEvents == 0);
    [session l2capChannelQueueSpaceAvailable:(id)c];
    assert(w.spaceEvents == 1 && w.frames == 50 && !w.completed);
    [c finish:0 error:0];
    assert([w drain] && w.completed == 1);
    puts("PASS queue-space hints never release media buffers or acknowledge writes");
    assert([w submit:data length:sizeof data frames:50]);
    [c finish:1 error:0];
    dispatch_async(dispatch_get_main_queue(), ^{ [session l2capChannelQueueSpaceAvailable:(id)c]; });
    assert([w prepareNextBatchUntil:NSProcessInfo.processInfo.systemUptime+0.1] && w.spaceEvents == 2);
    assert([w submit:data length:sizeof data frames:50]);
    [c finish:2 error:0];
    assert([w prepareNextBatchUntil:NSProcessInfo.processInfo.systemUptime+0.002]);
    assert(w.completed == 3 && c.attempts == 3);
    puts("PASS pre-encode gate handles both present and missing queue notifications");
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
    streaming = YES;
    assert([w submit:data length:sizeof data frames:50]);
    [c finish:0 error:0];
    assert([w submit:data length:sizeof data frames:50]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4160*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [c finish:1 error:0];
    });
    assert([w drain] && w.completed == 2 && c.attempts == 2);
    streaming = NO;
    puts("PASS 4.16s delayed completion on confirmed link without duplicate submission");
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
        // At 48 kHz / MTU 679, 400 fits two frames and 320 fits three.
        unsigned frames = i ? 720 : 480;
        struct { PCMHeader header; uint8_t pcm[720*6]; } input = {
            .header = {frames, i ? 320 : UINT16_MAX, uptimeMS()}
        };
        size_t size = sizeof(PCMHeader) + frames*6;
        assert(write(pair[1], &input, size) == (ssize_t)size);
    }
    shutdown(pair[1],SHUT_WR);
    session.writer.channel = (id)channel;
    BOOL success = packets(LHDC, session.writer);
    assert(success == !timeout);
    assert(session.writer.peak == 1);
    uint8_t response[10];
    ssize_t n = recv(pair[1],response,sizeof response,MSG_DONTWAIT);
    const uint8_t failed[] = {'R',0,0,'T',0,0};
    const uint8_t ok[] = {'R',0,0,'S',1,144,'Q',1,64}; // 400 -> 320 kbps
    if (timeout) assert(n == sizeof failed && !memcmp(response,failed,n) && mediaError == ProbeWriteTimeout);
    else assert(n == sizeof ok && !memcmp(response,ok,n) && session.writer.completed == 2 && channel.timestamp == 1200);
    assert(dup2(original,STDIN_FILENO) == STDIN_FILENO);
    close(original);
    close(pair[1]);
    framed = streaming = NO;
}

// A small tail left in the socket can be seconds old even below the
// byte-count threshold. Include a partly consumed chunk and a quality change.
static void checkBlockedMediaTail(void) {
    int pair[2], original = dup(STDIN_FILENO);
    assert(original >= 0 && socketpair(AF_UNIX,SOCK_STREAM,0,pair) == 0);
    assert(dup2(pair[0],STDIN_FILENO) == STDIN_FILENO);
    close(pair[0]);
    framed = streaming = YES;
    disconnected = NO;
    PCMHeader header = {480,UINT16_MAX,uptimeMS()};
    uint8_t old[480*6], fresh[480*6], readback[480*6];
    memset(old,0x19,sizeof old);
    memset(fresh,0x47,sizeof fresh);
    header.stamp = uptimeMS() - 145;
    assert(write(pair[1],&header,sizeof header) == sizeof header);
    assert(write(pair[1],fresh,sizeof fresh) == sizeof fresh);
    assert(readPCM(readback,sizeof readback) == 1 && !memcmp(readback,fresh,sizeof fresh));
    assert(trimmed == 0 && pcmAgeMS >= 145);
    header.stamp = uptimeMS();
    assert(write(pair[1],&header,sizeof header) == sizeof header);
    assert(write(pair[1],old,sizeof old) == sizeof old);
    assert(readPCM(readback,sizeof readback/2) == 1);
    header.quality = 500;
    assert(write(pair[1],&header,sizeof header) == sizeof header);
    assert(write(pair[1],old,sizeof old) == sizeof old);
    assert(queuedPCM() < 48000/50);
    usleep(5006000);
    header.quality = UINT16_MAX;
    header.stamp = uptimeMS();
    assert(write(pair[1],&header,sizeof header) == sizeof header);
    assert(write(pair[1],fresh,sizeof fresh) == sizeof fresh);
    shutdown(pair[1],SHUT_WR);
    assert(readPCM(readback,sizeof readback) == 1);
    assert(!memcmp(readback,fresh,sizeof fresh) && nextQuality == 500 && trimmed == 720 && pcmAgeMS < 145);
    nextQuality = -1;
    assert(dup2(original,STDIN_FILENO) == STDIN_FILENO);
    close(original);
    close(pair[1]);
    framed = streaming = NO;
    puts("PASS 5.006s stall skips partial and queued stale PCM, preserves bitrate command");
}

// Simulated 5 ms ticks on a link which can carry paired frames but
// repeatedly stalls as soon as packet frequency rises. Include RTP wrap.
static void checkLongLink(void) {
    assert(rate == 44100);
    uint8_t savedLimits = v5Limits;
    v5Limits = 0;
    assert(v5DepthMS(70,5,NO)==0 && v5DepthMS(12,65,NO)==59);
    assert(v5DepthMS(70,5,YES)==70 && v5DepthMS(0,120,YES)==114);
    LinkTrend t = {0};
    assert(v5LiveTarget(&t,480,0,1,0,665)==480);
    assert(v5LiveTarget(&t,480,60,1.03,1100,665)==480);
    assert(v5LiveTarget(&t,480,93,1.08,1800,665)==320);
    assert(v5LiveTarget(&t,320,93,1.08,1800,665)==240);
    assert(v5LiveTarget(&t,480,120,1.08,1800,665)==240);
    v5Limits = 0xc0;
    assert(v5LiveTarget(&t,480,94,1.09,2400,665)==480);
    v5Limits = 0;
    assert(v5LiveTarget(&t,480,46,1.10,3600,665)==480);
    assert(v5LiveTarget(&t,480,0,1.16,6900,665)==480);
    puts("PASS PCM age, fast response before expiry, draining backlog and sink limits");

    t = (LinkTrend){0};
    for (unsigned i=0; i<6000; i++) {
        unsigned depth = (i%200==180) ? 30 : 0;
        assert(v5LiveTarget(&t,480,depth,1+i*.01,i*441,665)==480);
    }
    puts("PASS recurring moderate pressure suppresses unsafe upward probes");

    t = (LinkTrend){0};
    unsigned current=480, attempts=0;
    uint32_t clock=UINT32_MAX-20000;
    for (unsigned i=0;i<120000;i++) {
        BOOL blocked=current>480;
        clock+=blocked ? 100 : 220+(i%2);
        double now=1+i*.005;
        unsigned next=v5LiveTarget(&t,current,blocked?35:0,now,clock,665);
        if (next==current) continue;
        if (next>current) ++attempts;
        t=afterV5Change(t,current,next,now);
        current=next;
        assert(current==480 || current==500);
    }
    assert(attempts>5 && attempts<=13);
    unsigned seconds=0;
    for (unsigned i=0;i<24000 && current<900;i++) {
        clock+=220+(i%2);
        double now=601+i*.005;
        unsigned next=v5LiveTarget(&t,current,0,now,clock,665);
        if (next!=current) t=afterV5Change(t,current,next,now);
        current=next;
        seconds=i/200;
    }
    assert(current==900);
    printf("PASS ten-minute marginal link: %u probes, clear link recovered to 900 in %u s\n",attempts,seconds);

    // A new lower failure cannot erase a higher tier's retry history.
    t=afterV5Change((LinkTrend){.paired=480},550,525,1);
    t=afterV5Change(t,525,500,2);
    t=afterV5Change(t,500,525,6);
    assert(v5Target(&t,525,0,7,0,665)==525);
    assert(v5Target(&t,525,0,12,0,665)==525);
    assert(v5Target(&t,525,0,16,0,665)==550);
    t=afterV5Change((LinkTrend){.paired=480},320,400,1);
    t.paired=480;
    t=afterV5Change(t,400,320,2);
    t.paired=480;
    assert(v5Target(&t,320,0,3,0,665)==320);
    assert(v5Target(&t,320,0,5,0,665)==320);
    assert(v5Target(&t,320,0,8,0,665)==400);
    v5Limits = savedLimits;
    puts("PASS failed probes remembered independently above and below the paired tier");
}

static void checkAdaptivePackets(void) {
    for (unsigned hz=44100; hz<=192000; hz=hz==44100 ? 48000 : hz*2) {
        for (unsigned mtu=672; mtu<=679; mtu+=7) {
            unsigned pair=pairedV5(hz,0,mtu-14), peak=bestV5(hz,0,mtu-14);
            lhdcv5_enc_t *enc=lhdcv5_enc_new(LHDC_VERSION_1);
            assert(enc && !lhdcv5_enc_init_encoder(enc,hz,24,LHDC_QUALITY_LOW0,mtu-14,LHDC_ENC_INTERVAL_20MS));
            uint32_t block=0;
            assert(!lhdcv5_enc_get_block_size(enc,&block) && block<=960);
            uint8_t input[960*6]={0}, bytes[679];
            unsigned lowest = hz == 44100 ? 240 : 256;
            for (unsigned i=0;i<V5LevelCount;i++) {
                unsigned target=v5Level(i,hz), credit=0,total=0,frames=0;
                if (target>peak) continue;
                for (int j=0;j<48;++j) {
                    unsigned next=v5PacketRate(target,pair,peak,YES,&credit);
                    assert(next==pair || next==peak || next==320 || next==lowest);
                    assert(!lhdcv5_enc_set_bitrate_kbps(enc,next));
                    uint32_t size=0,n=0, count=0;
                    assert(!lhdcv5_enc_frame_bytes(hz,next,&size));
                    for (int k=0;k<4 && !n;++k) {
                        assert(!lhdcv5_enc_encode(enc,input,block*6,bytes,mtu-14,&n,&count));
                    }
                    assert(count==(next==peak?1:next==pair?2:next==320?3:4) && n==count*size && n+14<=mtu);
                    frames+=count;
                    total+=next*count;
                    assert(total+credit==frames*target && credit<=2*(peak-pair));
                }
            }
            unsigned empty=0;
            assert(v5PacketRate(400,pair,peak,NO,&empty)==400 && empty==0);
            lhdcv5_enc_free(enc);
        }
    }
    puts("PASS V5 adaptive rate budgets, real encoder boundaries, MTU 672/679 at 44.1–192 kHz");
}

static void checkSocketSignaling(void) {
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    assert(configureMediaFD(pair[0],679));
    Signaling *s = [Signaling new];
    s.signalSocket = [MediaSession new];
    s.signalSocket.fd = pair[0];
    int peer = pair[1];
    dispatch_async(dispatch_get_main_queue(), ^{
        uint8_t command[4];
        assert(recv(peer,command,sizeof command,MSG_DONTWAIT) == 2);
        assert(command[0] == 0x10 && command[1] == Discover);
        uint8_t reply[] = {0x12,Discover,12,8};
        assert(send(peer,reply,sizeof reply,0) == sizeof reply);
    });
    NSData *reply = [s request:Discover bytes:NULL length:0];
    assert(reply.length == 2 && !memcmp(reply.bytes,(uint8_t[]){12,8},2));
    close(peer);
    assert(![s request:Discover bytes:NULL length:0] && s.requestError == ProbeLink);
    [s.signalSocket invalidate];
    puts("PASS Classic signaling transactions and closed peer");
}

static void checkSocketWrites(void) {
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    assert(configureMediaFD(pair[0],672));
    assert(fcntl(pair[0],F_GETFL) & O_NONBLOCK);
    MediaSession *s = [MediaSession new];
    s.fd = pair[0];
    s.mtu = 672;
    MediaWrites *writer = [MediaWrites new];
    writer.socket = s;
    uint8_t data[673] = {0}, received[673];
    assert(![writer submit:data length:673 frames:240]);
    struct pollfd p = {pair[0],POLLOUT,0};
    for (unsigned i=1; i<=672; ++i) {
        memset(data,(int)i,i);
        assert([writer submit:data length:i frames:240]);
        assert(!poll(&p,1,0) && writer.frames == 240 && writer.completed == i-1);
        assert(recv(pair[1],received,sizeof received,MSG_DONTWAIT)==i && !memcmp(data,received,i));
        assert([writer drain] && writer.completed == i);
    }
    assert(writer.lastPressure == 0);
    assert([writer submit:data length:26 frames:240]);
    int peer = pair[1];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,60*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        char packet[672];
        assert(recv(peer,packet,sizeof packet,MSG_DONTWAIT)==26);
    });
    assert([writer submit:data length:610 frames:240] && writer.longestWait >= 0.05);
    assert(recv(pair[1],received,sizeof received,MSG_DONTWAIT)==610 && [writer drain]);
    assert(writer.peak == 1 && writer.completed == 674 && writer.lastPressure > 0);
    close(pair[1]);
    assert(![writer submit:data length:610 frames:240] && writer.error && writer.completed == 674);
    [s invalidate];
    assert(s.fd == -1);
    puts("PASS one SDU per read at 1..672 bytes, stalled peer, MTU and disconnect");
}

static void checkEndpointReuse(void) {
    int pcm[2], media[2], original = dup(STDIN_FILENO);
    assert(original >= 0 && !socketpair(AF_UNIX,SOCK_STREAM,0,pcm));
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,media) && dup2(pcm[0],STDIN_FILENO)==STDIN_FILENO);
    close(pcm[0]);
    control = media[0];
    disconnected = NO;
    streaming = YES;
    FakeChannel *channel = [FakeChannel new];
    Signaling *session = [Signaling new];
    session.channel = (id)channel;
    channel.receiver = session;
    assert(parseProfile(LHDC,44100,0));
    for (int i=0; i<3; ++i) {
        Codec codec = i==1 ? LDAC : LHDC;
        channel.mode = i==2 ? GoldenAges : Accept;
        channel.finished = NO;
        uint16_t command[] = {CodecChangeFlag | 441, 0};
        uint8_t response[] = {'R', i==2 ? 'D' : SwitchCodec, 0,0,0,0};
        memcpy(response+2,command,sizeof command);
        int n = i==2 ? 2 : sizeof response;
        assert(write(media[1],response,n)==n);
        assert(startEndpoint(session,codec,now(),NO)==(i==2 ? ProbeSuccess : SwitchCodec));
        assert(channel.codec==codec && channel.finished && !channel.aborted && !channel.closed);
        uint8_t out[3];
        assert(read(pcm[1],out,3)==3 && out[0]=='C' && out[1]==0 && out[2]==(i==2 ? 0 : 0x30));
        assert(read(media[1],out,3)==3 && out[0]=='O' && out[2]=='S');
    }
    streaming = NO;
    rateCommand[0] = 0;
    close(control);
    control = -1;
    close(media[1]);
    close(pcm[1]);
    assert(dup2(original,STDIN_FILENO)==STDIN_FILENO);
    close(original);
    puts("PASS LHDC / LDAC / LHDC over one signaling channel and single-codec capability mask");
}

int main(void) {
    @autoreleasepool {
        checkEndpointReuse();
        checkAdaptivePackets();
        checkSocketSignaling();
        checkSocketWrites();
        checkBlockedCall(NO);
        checkBlockedCall(YES);
        puts("PASS blocked write call, early completion, timeout and late return without replay");
        checkBlockedMediaTail();
        checkAsync();
        checkStreamAcknowledgments(NO);
        checkStreamAcknowledgments(YES);
        puts("PASS first packet and bitrate ACK wait for writes, no success ACK on timeout");
        LinkTrend trend = {0};
        assert(parseProfile(LHDC, 96000, 0) && adaptiveV5 && kbps == 1000);
        assert(bestV5(96000,0,658) == 1000);
        assert(bestV5(44100,0,658) == 900);
        assert(bestV5(96000,0x10,658) == 400);
        assert(bestV5(96000,0x20,658) == 500);
        assert(bestV5(96000,0x30,658) == 900);
        puts("PASS V5 starts at the highest tier allowed by rate, MTU and headset");
        double normal = nextMediaTime(1,1,480,96000,NO);
        double catchUp = nextMediaTime(1,1,480,96000,YES);
        assert(normal > catchUp && catchUp > 1.004);
        double jitter = nextMediaTime(1,1.009,480,96000,YES);
        assert(jitter <= 1.009 && nextMediaTime(jitter,1.009,480,96000,YES) > 1.012);
        double late = nextMediaTime(1,2,480,96000,YES);
        assert(late > 2.003 && late < 2.005);
        assert(nextMediaTime(late,late,480,96000,NO) > late+0.004);
        puts("PASS bounded pacing after a blocked write and controlled recovery");
        assert(pairedV5(44100,0,658) == 480);
        assert(pairedV5(96000,0,658) == 500 && pairedV5(96000,0,660) == 525);
        assert(pairedV5(96000,0x10,658) == 400);
        assert(pairedV5(44100,0xc0,300) == 0);
        LinkTrend stalled = {0};
        assert(v5LiveTarget(&stalled,1000,0,1,0,658) == 1000);
        assert(v5LiveTarget(&stalled,1000,80,1.125,3840,658) == 500);
        LinkTrend capacity = {0};
        assert(v5LiveTarget(&capacity,1000,0,1,0,658) == 1000);
        assert(v5LiveTarget(&capacity,1000,35,1.25,11520,658) == 500);
        assert(v5Target(&capacity,500,140,2,0,658) == 500);
        assert(v5Target(&capacity,500,115,2.2,0,658) == 500);
        LinkTrend stable = {.probeAfter = 10};
        assert(v5Target(&stable,500,0,1,0,658) == 500);
        assert(v5Target(&stable,500,0,5,0,658) == 500);
        assert(v5Target(&stable,500,0,10,0,658) == 525);
        puts("PASS throughput cap, shrinking backlog, recovery delay and intermediate tiers");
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
        assert(parseProfile(LHDC, 44100, 480));
        test(GoldenAges, LHDC, ProbeSuccess);
        assert(parseProfile(LHDC, 44100, 900));
        LinkTrend drop = {0};
        assert(v5LiveTarget(&drop,900,0,1,0,658) == 900);
        assert(v5LiveTarget(&drop,900,60,1.15,3000,658) == 480);
        LinkTrend narrow = {0}, full = {0}, idle = {0};
        for (unsigned i=0; i<=15; ++i) {
            double t = 1 + i * 0.01;
            assert(v5LiveTarget(&full,900,15,t,441*i,665) == 900);
            assert(v5LiveTarget(&idle,900,0,t,240*i,665) == 900);
            unsigned target = v5LiveTarget(&narrow,900,15,t,240*i,665);
            if (i < 14) assert(target == 900);
            if (i == 15) assert(target == 480);
        }
        puts("PASS 900 kbps retained on healthy links, paired frames for shallow blocked queues");
        LinkTrend hold = afterV5Change((LinkTrend){.paired=480},500,480,1);
        hold = afterV5Change(hold,480,500,16);
        hold = afterV5Change(hold,500,480,17);
        for (unsigned tick=0;tick<300;++tick) {
            assert(v5LiveTarget(&hold,480,0,17+tick/10.0,4410*tick,658) == 480);
        }
        assert(v5LiveTarget(&hold,480,0,47,4410*300,658) == 500);
        LinkTrend startup = afterV5Change((LinkTrend){.paired=480},400,320,1);
        assert(startup.probeAfter==4);
        for (int tick=0;tick<=30;++tick) {
            unsigned next=v5LiveTarget(&startup,320,0,1+tick/10.0,4410*tick,665);
            assert(next==(tick<30 ? 320 : 400));
        }
        LinkTrend recovery = afterV5Change((LinkTrend){.paired=480},900,480,1);
        assert(v5Target(&recovery,480,0,2,0,665)==480);
        assert(v5Target(&recovery,480,0,7,0,665)==500);
        LinkTrend retry = afterV5Change(recovery,500,525,8);
        assert(v5Target(&retry,850,0,9,0,665)==850);
        assert(v5Target(&retry,850,0,13,0,665)==850);
        assert(v5Target(&retry,850,0,16,0,665)==900);
        puts("PASS startup backoff and tier-specific retries after transient and repeated congestion");
        checkLongLink();
        LinkTrend pause = {0};
        assert(v5LiveTarget(&pause,480,1,1,0,658) == 480);
        assert(v5LiveTarget(&pause,480,2,1.1,4410,658) == 480);
        assert(v5LiveTarget(&pause,480,31,4.159,4890,658) == 480);
        assert(v5LiveTarget(&pause,480,3,4.259,9300,658) == 480);
        assert(v5LiveTarget(&pause,480,35,4.45,10000,658) == 480);
        assert(v5LiveTarget(&pause,480,35,4.60,11500,658) == 480);
        assert(v5LiveTarget(&pause,480,35,4.71,12000,658) == 400);
        puts("PASS 3.059s radio pause leaves 480 intact, persistent pressure steps down once");
        puts("PASS 44.1 kHz on 672-byte MTU: try paired frames before dropping to lower tiers");
        assert(parseProfile(LHDC, 44100, 400));
        test(GoldenAges, LDAC, ProbeFormat);
        test(GoldenAges, LHDC, ProbeSuccess);
        assert(parseProfile(LDAC, 44100, 0));
        test(GoldenLDAC, LHDC, ProbeFormat);
        test(GoldenLDAC, LDAC, ProbeSuccess);
        assert(parseProfile(LDAC,44100,606));
        test(GoldenLDAC, LDAC, ProbeSuccess);
        puts("PASS Golden Ages 2 capabilities and 672-byte MTU");
        puts("PASS fragmented AVDTP, packet sizes, sequence, timestamps and teardown");
    }
}
